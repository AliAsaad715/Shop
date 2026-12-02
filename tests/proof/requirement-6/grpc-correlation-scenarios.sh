# Sourced only by baseline-checks.sh in R6-05 mode, inside its owned disposable project.
step 'Correlate success, stock refusal and a controlled gRPC deadline'

collect_timeline() {
  dc logs --no-log-prefix --no-color api1 api2 api3 inventory | jq -Rc \
    'fromjson? | select(.correlation_id != null)' >"$RESULTS/grpc-events.jsonl"
}
correlation_case() {
  local name=$1 id=$2 status=$3 event=$4
  collect_timeline || return 1
  jq -se --arg id "$id" --arg event "$event" --argjson status "$status" \
    '[.[] | select(.correlation_id == $id)] as $events |
     ([$events[] | select(.service == "api" and .event == "OrderReceived")] | length) == 1 and
     ([$events[] | select(.service == "api" and .event == "HttpRequestCompleted" and .status_code == $status)] | length) == 1 and
     ([$events[] | select(.service == "inventory" and .event == $event and .method == "/inventory.v1.InventoryService/Reserve")] | length) == 1' \
    "$RESULTS/grpc-events.jsonl" >/dev/null || return 1
  jq -sc --arg id "$id" --arg name "$name" --argjson status "$status" --arg event "$event" \
    '[.[] | select(.correlation_id == $id)] as $events |
     {scenario:$name,correlation_id:$id,http_status:$status,warehouse_event:$event,
      order_id:([$events[] | select(.service == "inventory" and .event == $event and .method == "/inventory.v1.InventoryService/Reserve")][0].order_id),
      events:$events}' "$RESULTS/grpc-events.jsonl" >"$RESULTS/correlation-$name.json"
}

wait_for 15 'successful reservation and HTTP events carrying the caller ID' \
  correlation_case success "$ORDER_CORRELATION" 201 InventoryReserved
jq -e --arg order "$ORDER" '.order_id == $order and any(.events[]; .event == "InventoryReserved" and .outcome == "success" and .code == "OK")' \
  "$RESULTS/correlation-success.json" >/dev/null || fail 'Successful correlation did not match the reserved order'
passed 'HTTP 201 and InventoryReserved share the original caller ID'

send_correlated_order() {
  local id=$1 expected=$2 actual returned
  # --fail would discard the deliberately expected 409/504 paths.
  actual=$(curl --silent --show-error --connect-timeout 3 --max-time 15 \
    -D "$(native_path "$WORK/grpc.headers")" -o "$(native_path "$WORK/grpc-response.json")" -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" -H "X-Correlation-ID: $id" -H 'Content-Type: application/json' \
    -d "{\"lines\":[{\"productId\":\"$PRODUCT\",\"quantity\":1}]}" "$API/api/v1/orders") || fail 'Controlled request transport failed'
  [[ $actual == "$expected" ]] || fail "Controlled request returned $actual; expected $expected"
  returned=$(tr -d '\r' <"$WORK/grpc.headers" | awk 'tolower($1) == "x-correlation-id:" {print $2}')
  [[ $returned == "$id" ]] || fail 'Controlled failure lost the response correlation header'
}

REFUSED_CORRELATION=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
sql_inventory -v "product=$PRODUCT" <<'SQL' >/dev/null
UPDATE stock_levels SET available = 0 WHERE product_id = :'product'::uuid;
SQL
send_correlated_order "$REFUSED_CORRELATION" 409
wait_for 15 'business refusal logged as failure even with gRPC OK' \
  correlation_case refused "$REFUSED_CORRELATION" 409 InventoryReservationRejected
jq -e 'any(.events[]; .event == "InventoryReservationRejected" and .outcome == "failure" and .code == "OK") and
       all(.events[]; .event != "InventoryReserved")' "$RESULTS/correlation-refused.json" >/dev/null || fail 'Stock refusal was logged as success'
passed 'HTTP 409 and InventoryReservationRejected share the original caller ID'
sql_inventory -v "product=$PRODUCT" -v "available=$STOCK_AFTER" <<'SQL' >/dev/null
UPDATE stock_levels SET available = :'available'::integer WHERE product_id = :'product'::uuid;
SQL

# Only this disposable project's warehouse is recreated. Health is deliberately not delayed.
dc logs --no-color --timestamps inventory | redact >"$RESULTS/inventory-before-delay.log"
INVENTORY_DELAY_MS=5000 dc up -d --no-deps --no-build --force-recreate --wait --wait-timeout 60 inventory \
  >"$RESULTS/delayed-inventory.txt" 2>&1 || fail 'Could not start the controlled slow warehouse'
TIMEOUT_CORRELATION=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
send_correlated_order "$TIMEOUT_CORRELATION" 504
wait_for 15 'deadline failure and HTTP 504 carrying the caller ID' \
  correlation_case timeout "$TIMEOUT_CORRELATION" 504 InventoryCallFailed
jq -e 'any(.events[]; .event == "InventoryCallFailed" and .method == "/inventory.v1.InventoryService/Reserve" and
        (.code == "Canceled" or .code == "DeadlineExceeded") and (.outcome == "failure" or .outcome == "aborted")) and
       all(.events[]; .event != "InventoryReserved")' "$RESULTS/correlation-timeout.json" >/dev/null || fail 'Expected a controlled gRPC deadline failure'
passed 'HTTP 504 and failed Go Reserve share the original caller ID'

for scenario in refused timeout; do
  failed_order=$(jq -er .order_id "$RESULTS/correlation-$scenario.json")
  [[ $failed_order =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail 'Missing failed order ID'
  count=$(sql_shop -v "order=$failed_order" <<'SQL'
SELECT count(*) FROM orders.orders WHERE id = :'order'::uuid;
SQL
)
  [[ $count == 0 ]] || fail 'A controlled failure saved an order'
  count=$(sql_inventory -v "order=$failed_order" <<'SQL'
SELECT count(*) FROM reservations WHERE order_id = :'order'::uuid AND status = 'reserved';
SQL
)
  [[ $count == 0 ]] || fail 'A controlled failure left reserved stock'
done
jq -s '{status:"passed",scenarios:.,distinct_caller_ids:([.[].correlation_id] | unique | length)}' \
  "$RESULTS/correlation-success.json" "$RESULTS/correlation-refused.json" "$RESULTS/correlation-timeout.json" >"$RESULTS/correlation.json"
jq -e '.distinct_caller_ids == 3' "$RESULTS/correlation.json" >/dev/null || fail 'Proof scenarios reused an ID'
jq -c '.scenarios[].events[]' "$RESULTS/correlation.json" >"$RESULTS/correlation-timeline.jsonl"
