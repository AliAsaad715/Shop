# Sourced after the R6-01 baseline in this run's owned disposable Compose deployment.
step 'R6-08 start Prometheus, Alertmanager, the durable test receiver and isolated stub'
export COMPOSE_PROFILES=observability-demo
sed 's/email-backlog.yml/email-queue-full-demo.yml/' deploy/observability/prometheus.yml >"$WORK/alert-prometheus.yml"
# baseline's umask 077 protects credentials, but this non-secret bind mount is read by Prometheus's nobody user.
chmod a+r "$WORK/alert-prometheus.yml"
cat >"$WORK/alert-override.yaml" <<EOF
services:
  prometheus:
    volumes:
      - "$(native_path "$WORK/alert-prometheus.yml"):/etc/prometheus/prometheus.yml:ro"
  inventory-stub:
    ports: ["127.0.0.1::8080"]
EOF
ALERT_OVERRIDE_NATIVE=$(native_path "$WORK/alert-override.yaml")
dc up -d --no-build --wait --wait-timeout 120 prometheus alertmanager alert-receiver inventory-stub \
  >"$RESULTS/alert-startup.txt" 2>&1 || fail 'Alert services did not become ready'
PROM=$(published_url prometheus 9090)
RECEIVER=$(published_url alert-receiver 8080)
STUB=$(published_url inventory-stub 8080)
dc config --format json | jq '{services:(.services | with_entries(select(.key == "prometheus" or .key == "alertmanager" or .key == "alert-receiver" or .key == "inventory-stub")) |
  with_entries(.value |= {image,profiles,ports,command,volumes}))}' >"$RESULTS/alert-compose-shape.json"

prom_query() {
  http -G --data-urlencode "query=$1" "$PROM/api/v1/query" >"$RESULTS/$2" || return 1
  jq -e '.status == "success"' "$RESULTS/$2" >/dev/null
}
all_targets_up() {
  prom_query 'up{job="shop-api"}' alerts-up.json || return 1
  jq -e '(.data.result | length) == 3 and ([.data.result[].metric.replica] | sort) == ["api1","api2","api3"] and
    all(.data.result[]; .value[1] == "1")' "$RESULTS/alerts-up.json" >/dev/null
}
wait_for 90 'three healthy named alert targets' all_targets_up
http "$PROM/api/v1/rules" >"$RESULTS/loaded-alert-rules.json"
jq -e '([.data.groups[].rules[] | select(.type == "alerting") | .name] | sort) ==
  ["ApiHighErrorRate","ApiReplicaDown","EmailQueueFull"]' "$RESULTS/loaded-alert-rules.json" >/dev/null || fail 'Isolated demo must load exactly the required three alerts'
http "$PROM/api/v1/alertmanagers" >"$RESULTS/alertmanager-discovery.json"
jq -e '.data.activeAlertmanagers | length == 1' "$RESULTS/alertmanager-discovery.json" >/dev/null || fail 'Prometheus has no Alertmanager destination'
receiver_has() {
  local name=$1 status=$2
  http "$RECEIVER/events" >"$RESULTS/receiver-events.json" || return 1
  jq -e --arg name "$name" --arg status "$status" \
    'any(.[]; any(.alerts[]; .labels.alertname == $name and .status == $status and
      (.annotations.threshold | length > 0) and (.annotations.first_check | length > 0)))' "$RESULTS/receiver-events.json" >/dev/null || return 1
  jq --arg name "$name" --arg status "$status" \
    '[.[] | select(any(.alerts[]; .labels.alertname == $name and .status == $status))]' \
    "$RESULTS/receiver-events.json" >"$RESULTS/notification-$name-$status.json"
}
queue_state() {
  local ready=$1 consumers=$2
  queue_snapshot "$EMAIL_QUEUE" >"$RESULTS/alert-queue.json" || return 1
  jq -e --argjson ready "$ready" --argjson consumers "$consumers" \
    '.messages_ready == $ready and .messages_unacknowledged == 0 and .consumers == $consumers' "$RESULTS/alert-queue.json" >/dev/null
}
post_order() {
  local status
  status=$(http -o "$(native_path "$WORK/order.json")" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' -d "{\"lines\":[{\"productId\":\"$PRODUCT\",\"quantity\":1}]}" "$API/api/v1/orders")
  [[ $status == 201 ]] || fail "Alert demo order returned HTTP $status"
}
refresh_token() {
  local credentials
  credentials=$(jq -nc --arg email "$CUSTOMER" --arg password "$TEST_PASSWORD" '{email:$email,password:$password}')
  TOKEN=$(http -H 'Content-Type: application/json' -d "$credentials" "$API/api/v1/auth/login" | jq -er .accessToken)
  printf '%s' "$TOKEN" >"$WORK/alert-token.txt"
}
start_k6() {
  local phase=$1 mode=$2 duration=$3 iterations=$4 fail_every=$5
  local network
  network=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.NetworkID}}{{end}}' "$(dc ps -q nginx)")
  printf '%s' "$TOKEN" >"$WORK/alert-token.txt"
  docker run --rm --name "$PROJECT-k6-$phase" --user "$(id -u):$(id -g)" --network "$network" \
    --mount "type=bind,source=$(native_path "$ROOT/tests/proof/requirement-6/alerts-load.js"),target=/scripts/alerts.js,readonly" \
    --mount "type=bind,source=$(native_path "$WORK/alert-token.txt"),target=/run/proof-token,readonly" \
    --mount "type=bind,source=$(native_path "$RESULTS"),target=/results" \
    -e "PHASE=$phase" -e "MODE=$mode" -e "DURATION=$duration" -e "ITERATIONS=$iterations" -e "FAIL_EVERY=$fail_every" \
    grafana/k6:2.3.0 run --quiet /scripts/alerts.js >"$RESULTS/k6-$phase.txt" 2>&1 &
  K6_PROCESS=$!
}

step 'R6-08 fill the isolated 30-message queue, observe firing, drain and resolve'
dc stop worker >"$RESULTS/queue-workers-stop.txt" 2>&1
wait_for 60 'zero consumers and an initially empty email queue' queue_state 0 0
http -u "$RABBITMQ_USER:$RABBITMQ_PASSWORD" -X PUT -H 'Content-Type: application/json' \
  -d '{"pattern":"^email\\.order-confirmation$","definition":{"max-length":30},"priority":100,"apply-to":"queues"}' \
  "$RABBIT/api/policies/$ENCODED_VHOST/r6-08-capacity" -o /dev/null
for ((index=1; index<=30; index++)); do post_order; done
wait_for 90 'exactly 30 ready messages and no in-flight deliveries' queue_state 30 0
jq -e '.effective_policy_definition."max-length" == 30' "$RESULTS/alert-queue.json" >/dev/null || fail 'No real 30-message queue capacity'
cp "$RESULTS/alert-queue.json" "$RESULTS/queue-full.json"
wait_for 180 'EmailQueueFull firing webhook after the one-minute hold' receiver_has EmailQueueFull firing
passed 'EmailQueueFull firing reached the receiver at the actual 30-message limit'
drain_started=$(date +%s%3N)
mapfile -t worker_ids < <(dc ps -a -q worker)
docker start "${worker_ids[@]}" >"$RESULTS/queue-workers-start.txt"
wait_for 60 'all 30 ready messages and in-flight deliveries to drain' queue_state 0 3
drain_ms=$(( $(date +%s%3N) - drain_started ))
((drain_ms > 0)) || drain_ms=1
jq -n --argjson ms "$drain_ms" '{messages:30,elapsed_ms:$ms,observed_messages_per_second:(30000/$ms),
  conservative_budget_messages_per_second:1,tolerated_wait_seconds:30,operational_backlog_threshold:30}' >"$RESULTS/queue-drain-rate.json"
jq -e '.observed_messages_per_second >= .conservative_budget_messages_per_second' "$RESULTS/queue-drain-rate.json" >/dev/null || fail 'Measured drain rate is below the documented operational budget'
wait_for 120 'EmailQueueFull resolved webhook' receiver_has EmailQueueFull resolved
cp "$RESULTS/alert-queue.json" "$RESULTS/queue-drained.json"
passed 'workers drained the queue and EmailQueueFull recovery reached the receiver'

step 'R6-08 verify receiver records survive container recreation'
records_before=$(jq length "$RESULTS/receiver-events.json")
dc up -d --no-deps --force-recreate --wait --wait-timeout 60 alert-receiver >"$RESULTS/receiver-recreate.txt" 2>&1
RECEIVER=$(published_url alert-receiver 8080)
wait_for 30 'persisted firing record after recreation' receiver_has EmailQueueFull firing
wait_for 30 'persisted recovery record after recreation' receiver_has EmailQueueFull resolved
jq -n --argjson before "$records_before" --argjson after "$(jq length "$RESULTS/receiver-events.json")" \
  '{before:$before,after:$after}' >"$RESULTS/receiver-persistence.json"
passed 'webhook evidence survived receiver recreation'

step 'R6-08 stop api2 under successful k6 ingress traffic, then recover it'
refresh_token
start_k6 replica read 3m 0 0
sleep 10
api2_id=$(dc ps -q api2)
dc stop api2 >"$RESULTS/alert-api2-stop.txt" 2>&1
wait_for 150 'ApiReplicaDown firing notification for api2' receiver_has ApiReplicaDown firing
jq -e 'any(.[]; any(.alerts[]; .labels.replica == "api2"))' "$RESULTS/notification-ApiReplicaDown-firing.json" >/dev/null || fail 'Down alert did not identify api2'
prom_query 'up{job="shop-api"}' replica-down.json
jq -e '(.data.result | length) == 3 and
  all(.data.result[]; .value[1] == (if .metric.replica == "api2" then "0" else "1" end))' "$RESULTS/replica-down.json" >/dev/null || fail 'Down target was removed or another replica is unavailable'
[[ $(docker inspect -f '{{.State.Running}}' "$PROJECT-k6-replica") == true ]] || fail 'No load was running while api2 was down'
http "$API/api/v1/products" -o /dev/null
docker start "$api2_id" >"$RESULTS/alert-api2-start.txt"
wait_for 90 'api2 scrape recovery' all_targets_up
wait_for 120 'ApiReplicaDown resolved webhook' receiver_has ApiReplicaDown resolved
wait "$K6_PROCESS" || fail 'Replica load failed; inspect k6-replica.txt'
jq -e '.metrics.expected_status.values.rate == 1' "$RESULTS/k6-replica.json" >/dev/null || fail 'Ingress requests failed during replica loss'
for replica in api1 api2 api3; do
  jq -e --arg name "replica_$replica" '.metrics[$name].values.count > 0' "$RESULTS/k6-replica.json" >/dev/null || fail "No independent k6 requests reached $replica"
done
prom_query 'shop_api_requests_total{job="shop-api",replica="api2",status_class="2xx"}' replica-returned-traffic.json
jq -e '.data.result | length == 1 and (.[0].value[1] | tonumber) > 0' "$RESULTS/replica-returned-traffic.json" >/dev/null || fail 'No business traffic returned to api2 after restart'
passed 'api2 fired and recovered while k6 ingress remained successful and traffic returned'

step 'R6-08 sustain a measured 25 percent API error share with the isolated inventory stub'
dc logs --no-color --timestamps api1 api2 api3 | redact >"$RESULTS/apis-before-alerts.log"
cat >"$WORK/alert-api-override.yaml" <<'EOF'
services:
  api1: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
  api2: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
  api3: { environment: { Inventory__Address: 'http://inventory-stub:50051' } }
EOF
ALERT_API_OVERRIDE_NATIVE=$(native_path "$WORK/alert-api-override.yaml")
dc up -d --no-build --no-deps --force-recreate --wait --wait-timeout 90 api1 api2 api3 >"$RESULTS/stub-api-startup.txt" 2>&1
wait_for 90 'all static API scrape targets after the isolated stub switch' all_targets_up
refresh_token
for ((index=1;index<=3;index++)); do post_order; done
http -X POST -H 'Content-Type: application/json' -d '{"failEvery":4}' "$STUB/control" >"$RESULTS/stub-fault-mode.json"
start_k6 errors orders 0s 160 4
wait "$K6_PROCESS" || fail 'Measured error traffic failed its expected-status checks; see k6-errors.txt'
jq -e '.metrics.orders_201.values.count == 120 and .metrics.orders_503.values.count == 40 and
  .metrics.expected_status.values.rate == 1' "$RESULTS/k6-errors.json" >/dev/null || fail 'k6 did not observe the controlled 25 percent HTTP 503 share'
http "$STUB/state" >"$RESULTS/stub-error-counts.json"
jq -e '.unique_orders == 160 and .logical_failures == 40 and .rpc_attempts > .unique_orders' \
  "$RESULTS/stub-error-counts.json" >/dev/null || fail 'Stub outcomes were not stable across actual RPC retries'
wait_for 180 'ApiHighErrorRate firing webhook with the original five-minute window and one-minute hold' receiver_has ApiHighErrorRate firing
prom_query 'sum(rate(shop_api_requests_total{job="shop-api",status_class="5xx"}[5m])) / sum(rate(shop_api_requests_total{job="shop-api"}[5m]))' error-share-firing.json
prom_query 'sum(increase(shop_api_requests_total{job="shop-api"}[5m]))' error-volume-firing.json
jq -e '.data.result[0].value[1] | tonumber > 0.05' "$RESULTS/error-share-firing.json" >/dev/null || fail 'Live error ratio did not exceed five percent'
jq -e '.data.result[0].value[1] | tonumber >= 100' "$RESULTS/error-volume-firing.json" >/dev/null || fail 'Live error alert lacked minimum request volume'
passed 'controlled HTTP failures produced the real ApiHighErrorRate firing notification'

step 'R6-08 restore healthy orders and wait for the real five-minute error window to clear'
http -X POST -H 'Content-Type: application/json' -d '{"failEvery":0}' "$STUB/control" >"$RESULTS/stub-healthy-mode.json"
refresh_token
start_k6 recovery orders 6m 0 0
wait_for 420 'ApiHighErrorRate recovery notification under continuing healthy traffic' receiver_has ApiHighErrorRate resolved
wait "$K6_PROCESS" || fail 'Healthy recovery traffic failed; see k6-recovery.txt'
jq -e '.metrics.expected_status.values.rate == 1 and .metrics.orders_201.values.count >= 100 and
  (.metrics.orders_503.values.count // 0) == 0' "$RESULTS/k6-recovery.json" >/dev/null || fail 'Recovery lacked continuing successful orders'
prom_query 'sum(rate(shop_api_requests_total{job="shop-api",status_class="5xx"}[5m])) / sum(rate(shop_api_requests_total{job="shop-api"}[5m]))' error-share-recovered.json
jq -e '.data.result[0].value[1] | tonumber == 0' "$RESULTS/error-share-recovered.json" >/dev/null || fail 'Five-minute errors did not clear to zero'
http "$RECEIVER/events" >"$RESULTS/receiver-final.json"
for name in EmailQueueFull ApiReplicaDown ApiHighErrorRate; do
  for status in firing resolved; do receiver_has "$name" "$status" || fail "Missing $name $status webhook"; done
done
jq -n --slurpfile events "$RESULTS/receiver-final.json" --slurpfile drain "$RESULTS/queue-drain-rate.json" \
  --slurpfile errors "$RESULTS/stub-error-counts.json" '{status:"passed",notifications:$events[0],queue_drain:$drain[0],controlled_errors:$errors[0]}' \
  >"$RESULTS/alerts.json"
passed 'all three alerts delivered firing and resolved notifications with thresholds and first checks'
