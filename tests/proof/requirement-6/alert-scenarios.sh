# Sourced after the R6-01 baseline in this run's owned disposable Compose deployment.
step 'R6-08 start Prometheus, Alertmanager, the durable test receiver and isolated stub'
source "$ROOT/tests/proof/requirement-6/alert-helpers.sh"
start_alert_services true false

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
