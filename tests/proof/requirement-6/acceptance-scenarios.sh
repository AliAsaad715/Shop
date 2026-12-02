# Sourced by the baseline runner; its existing trap owns only this phase's disposable project.
source "$ROOT/tests/proof/requirement-6/alert-helpers.sh"
record_event() {
  EVENT_MS=$(date +%s%3N)
  jq -nc --arg name "$1" --arg at "$(date -u +%FT%TZ)" --argjson epoch "$EVENT_MS" \
    '{name:$name,at:$at,epoch_ms:$epoch}' >>"$RESULTS/phase-events.jsonl"
}
load_running() { [[ $(docker inspect -f '{{.State.Running}}' "$PROJECT-k6-$1" 2>/dev/null) == true ]]; }
start_acceptance_load() {
  local mode=$1 network
  network=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.NetworkID}}{{end}}' "$(dc ps -q nginx)")
  mkdir -p "$WORK/traffic"
  printf '%s' "$TOKEN" >"$WORK/alert-token.txt"
  docker run --rm --name "$PROJECT-k6-$mode" --user "$(id -u):$(id -g)" --network "$network" \
    --mount "type=bind,source=$(native_path "$ROOT/tests/proof/requirement-6/acceptance-load.js"),target=/scripts/acceptance.js,readonly" \
    --mount "type=bind,source=$(native_path "$WORK/alert-token.txt"),target=/run/proof-token,readonly" \
    --mount "type=bind,source=$(native_path "$WORK/traffic"),target=/results" -e "MODE=$mode" \
    grafana/k6:2.3.0 run --quiet --out "json=/results/k6-$mode-samples.jsonl" /scripts/acceptance.js \
    >"$WORK/traffic/k6-$mode.txt" 2>&1 &
  K6_PROCESS=$!
  wait_for 30 'the owned k6 load generator to start' load_running "$mode"
}
capture_dashboard() {
  local name=$1 from=$2 high=${3:-false} ready=${4:--1} captured_to attempt
  for attempt in 1 2 3 4; do
    captured_to=$(date +%s%3N)
    jq -n --arg url "$GRAFANA" --arg user "$GRAFANA_ADMIN_USER" --arg password "$GRAFANA_ADMIN_PASSWORD" \
    --arg output "$(native_path "$RESULTS/screenshots/$name.png")" --argjson from "$from" --argjson to "$captured_to" \
    --argjson high "$high" --argjson ready "$ready" \
    '{url:$url,user:$user,password:$password,output:$output,from_ms:$from,to_ms:$to,errors_high:$high,queue_ready:$ready}' \
    >"$WORK/capture-config.json"
    if node "$(native_path "$ROOT/tests/proof/requirement-6/browser/capture.cjs")" "$(native_path "$WORK/capture-config.json")" \
      >"$WORK/browser-capture.txt" 2>&1; then
      passed "real Grafana screenshot, rendered legend and five query results: $name"
      return 0
    fi
    sleep 15
  done
  fail 'The live Grafana screenshot, rendered legend or query validation failed'
}
api2_down() {
  prom_query 'up{job="shop-api"}' replica-down.json || return 1
  jq -e '(.data.result | length) == 3 and all(.data.result[];
    .value[1] == (if .metric.replica == "api2" then "0" else "1" end))' "$RESULTS/replica-down.json" >/dev/null
}
capture_timeline() {
  dc logs --no-log-prefix --no-color api1 api2 api3 inventory worker |
    jq -Rc --arg cid "$TIMELINE_CID" 'fromjson? | select(.correlation_id == $cid)' |
    jq -s 'sort_by(.timestamp)' >"$WORK/order-timeline.json"
  jq -e '([.[].event] | contains(["OrderReceived","HttpRequestCompleted","InventoryReserved","OutboxPublished","EmailCompleted"]))' \
    "$WORK/order-timeline.json" >/dev/null
}

step "R6-10 start the $R6_ACCEPTANCE_PHASE monitoring deployment"
: >"$RESULTS/phase-events.jsonl"
if [[ $R6_ACCEPTANCE_PHASE == main ]]; then start_alert_services true true; else start_alert_services false true; fi
wait_for 60 'all four Grafana panels to be provisioned' \
  bash -c 'curl --silent --fail -u "$1:$2" "$3/api/dashboards/uid/shop-r6-monitoring" | jq -e ".meta.provisioned == true and (.dashboard.panels | length) == 4" >/dev/null' \
  sh "$GRAFANA_ADMIN_USER" "$GRAFANA_ADMIN_PASSWORD" "$GRAFANA"
refresh_token

if [[ $R6_ACCEPTANCE_PHASE == main ]]; then
  step 'R6-10 seven-minute mixed product/order load with named replica loss and recovery'
  # 42 load orders + 30 fill orders + baseline/timeline/privacy orders fit inside the real 100-unit demo seed.
  ((STOCK_AFTER >= 80)) || fail 'Insufficient isolated demo stock for the complete acceptance sequence'
  http -u "$RABBITMQ_USER:$RABBITMQ_PASSWORD" -X PUT -H 'Content-Type: application/json' \
    -d '{"pattern":"^email\\.order-confirmation$","definition":{"max-length":30},"priority":100,"apply-to":"queues"}' \
    "$RABBIT/api/policies/$ENCODED_VHOST/r6-10-capacity" -o /dev/null
  record_event load_started
  LOAD_START_MS=$EVENT_MS
  start_acceptance_load mixed
  sleep 60
  load_running mixed || fail 'Mixed traffic ended before the replica fault'
  api2_id=$(dc ps -q api2)
  record_event api2_stop_requested
  dc stop api2 >"$RESULTS/api2-stop.txt" 2>&1
  wait_for 60 'the original api2 target to report zero' api2_down
  record_event api2_down_observed
  wait_for 150 'ApiReplicaDown firing during mixed traffic' receiver_has ApiReplicaDown firing
  load_running mixed || fail 'Mixed load ended before the down notification'
  capture_dashboard replica-down "$LOAD_START_MS"
  record_event api2_restart_requested
  docker start "$api2_id" >"$RESULTS/api2-start.txt"
  wait_for 60 'all API scrape targets after replica restart' all_targets_up
  record_event api2_recovered
  wait_for 90 'ApiReplicaDown recovery notification' receiver_has ApiReplicaDown resolved
  # Capture after six real minutes, while the seven-minute load is still active.
  while (( $(date +%s%3N) - LOAD_START_MS < 365000 )); do
    load_running mixed || fail 'Mixed load ended before the screenshot window'
    sleep 1
  done
  capture_dashboard dashboard-load "$LOAD_START_MS"
  load_running mixed || fail 'Screenshot was not taken during active mixed load'
  wait "$K6_PROCESS" || fail 'Mixed k6 workload failed its outcome/drop thresholds'
  record_event load_finished
  passed 'mixed load completed while api2 stopped, alerted, recovered and returned to service'

  step 'R6-10 exactly thirty queued real orders and queue recovery'
  wait_for 90 'the load emails to finish before the isolated fill' queue_state 0 3
  dc stop worker >"$RESULTS/queue-workers-stop.txt" 2>&1
  wait_for 60 'zero consumers and an empty email queue' queue_state 0 0
  record_event queue_fill_started
  QUEUE_START_MS=$EVENT_MS
  for ((index=1;index<=30;index++)); do post_order; done
  wait_for 90 'the actual thirty-message queue capacity' queue_state 30 0
  cp "$RESULTS/alert-queue.json" "$RESULTS/queue-full.json"
  wait_for 180 'EmailQueueFull firing at its original one-minute hold' receiver_has EmailQueueFull firing
  capture_dashboard queue-full "$QUEUE_START_MS" false 30
  mapfile -t worker_ids < <(dc ps -a -q worker)
  docker start "${worker_ids[@]}" >"$RESULTS/queue-workers-start.txt"
  wait_for 90 'three consumers and no remaining ready/in-flight emails' queue_state 0 3
  cp "$RESULTS/alert-queue.json" "$RESULTS/queue-drained.json"
  wait_for 120 'EmailQueueFull recovery notification' receiver_has EmailQueueFull resolved
  # Range queries plot on a sampling grid; let two fresh scrapes make the drained state visible on that grid.
  sleep 30
  capture_dashboard queue-recovered "$QUEUE_START_MS" false 0
  record_event queue_recovered
  passed 'actual queue capacity, firing, successful drain and resolved notification'

  step 'R6-10 reconstruct a newly generated HTTP correlation through the real Go warehouse and email worker'
  status=$(http -D "$(native_path "$WORK/order.headers")" -o "$(native_path "$WORK/order.json")" -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "{\"lines\":[{\"productId\":\"$PRODUCT\",\"quantity\":1}]}" "$API/api/v1/orders")
  [[ $status == 201 ]] || fail 'Timeline order was not created'
  TIMELINE_CID=$(tr -d '\r' <"$WORK/order.headers" | awk 'tolower($1) == "x-correlation-id:" {print $2}')
  [[ $TIMELINE_CID =~ ^[0-9a-f]{32}$ ]] || fail 'No valid generated correlation ID in the order response'
  wait_for 90 'all four real order boundaries' capture_timeline
  mapfile -t worker_ids < <(dc ps -q worker)
  docker inspect "${worker_ids[@]}" | jq '[.[].Config.Hostname]' >"$WORK/worker-instances.json"
  jq -n --arg cid "$TIMELINE_CID" --arg order "$(jq -er .id "$WORK/order.json")" \
    --arg message "$(jq -er '[.[] | select(.event == "OutboxPublished")][0].message_id' "$WORK/order-timeline.json")" \
    --slurpfile workers "$WORK/worker-instances.json" \
    '{correlation_id:$cid,order_id:$order,message_id:$message,worker_instances:$workers[0]}' >"$WORK/timeline-identity.json"
  record_event timeline_completed
  passed 'the response ID joins API, actual Go, confirmed outbox and successful worker events'
else
  step 'R6-10 separate controlled warehouse-failure run on the identical image build'
  # Keep the pre-recreation output RAW and private until R6-09 validates the combined snapshot.
  dc logs --no-color --timestamps api1 api2 api3 >"$WORK/apis-before-recreate.log"
  cat >"$WORK/alert-api-override.yaml" <<'EOF'
services:
  api1: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
  api2: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
  api3: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
EOF
  ALERT_API_OVERRIDE_NATIVE=$(native_path "$WORK/alert-api-override.yaml")
  dc up -d --no-build --no-deps --force-recreate --wait --wait-timeout 90 api1 api2 api3 >"$RESULTS/stub-api-startup.txt" 2>&1
  wait_for 90 'three healthy static targets after the isolated stub switch' all_targets_up
  refresh_token
  for ((index=1;index<=3;index++)); do post_order; done
  http -X POST -H 'Content-Type: application/json' -d '{"failEvery":4}' "$STUB/control" >"$RESULTS/stub-fault-mode.json"
  record_event fault_started
  FAULT_START_MS=$EVENT_MS
  start_acceptance_load fault
  wait_for 180 'ApiHighErrorRate firing under continuing measured failures' receiver_has ApiHighErrorRate firing
  load_running fault || fail 'Controlled error traffic ended before the alert fired'
  capture_dashboard api-errors "$FAULT_START_MS" true
  wait "$K6_PROCESS" || fail 'Controlled failures did not match their expected HTTP outcomes'
  record_event fault_finished
  FAULT_END_MS=$EVENT_MS
  http "$STUB/state" >"$RESULTS/stub-error-counts.json"
  predicate='(sum(rate(shop_api_requests_total{job="shop-api",status_class="5xx"}[5m])) / sum(rate(shop_api_requests_total{job="shop-api"}[5m])) > 0.05) and (sum(increase(shop_api_requests_total{job="shop-api"}[5m])) >= 100)'
  http -G --data-urlencode "query=$predicate" --data-urlencode "start=$((FAULT_START_MS/1000))" \
    --data-urlencode "end=$((FAULT_END_MS/1000))" --data-urlencode 'step=15' "$PROM/api/v1/query_range" >"$RESULTS/error-predicate-range.json"
  passed 'measured HTTP errors held the original rolling error condition while traffic continued'

  step 'R6-10 six healthy minutes clear the real rolling error window'
  http -X POST -H 'Content-Type: application/json' -d '{"failEvery":0}' "$STUB/control" >"$RESULTS/stub-healthy-mode.json"
  refresh_token
  record_event healthy_started
  HEALTHY_START_MS=$EVENT_MS
  start_acceptance_load healthy
  wait_for 420 'ApiHighErrorRate recovery during continuing healthy requests' receiver_has ApiHighErrorRate resolved
  wait "$K6_PROCESS" || fail 'Healthy recovery requests failed'
  record_event healthy_finished
  prom_query 'sum(rate(shop_api_requests_total{job="shop-api",status_class="5xx"}[5m])) / sum(rate(shop_api_requests_total{job="shop-api"}[5m]))' error-share-recovered.json
  capture_dashboard api-errors-recovered "$HEALTHY_START_MS"
  passed 'the rolling error window cleared to zero and the recovery notification was delivered'
fi
http "$RECEIVER/events" >"$RESULTS/receiver-final.json"
# baseline-checks.sh now runs all six R6-09 paths on this same project/build, then validates raw logs before publishing.
