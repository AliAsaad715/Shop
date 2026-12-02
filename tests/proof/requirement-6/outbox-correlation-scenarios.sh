#!/usr/bin/env bash
# Sourced by the baseline runner; its trap owns cleanup of the private stack.
step 'R6-06 reconstruct the complete order timeline'
timeline() {
  local cid=$1 path=$2
  dc logs --no-log-prefix --no-color api1 api2 api3 inventory worker |
    jq -Rc --arg cid "$cid" 'fromjson? | select(.correlation_id == $cid)' |
    jq -s 'sort_by(.timestamp)' >"$RESULTS/$path"
  jq -e '
    ([.[].event] | contains(["OrderReceived","InventoryReserved","OutboxPublished","EmailCompleted"])) and
    ([.[] | select(.event == "OutboxPublished") | .message_id] | length > 0) and
    ([.[] | select(.event == "EmailCompleted") | .message_id] | length > 0) and
    ([.[] | select(.event == "OutboxPublished") | .message_id] | unique) ==
      ([.[] | select(.event == "EmailCompleted") | .message_id] | unique)
  ' "$RESULTS/$path" >/dev/null
}
wait_for 60 'all four boundaries carry the original HTTP ID' timeline "$ORDER_CORRELATION" order-timeline.json
passed 'HTTP, inventory, confirmed outbox publish and successful email have one correlation ID'

step 'R6-06 publish after the HTTP request and broker outage have finished'
dc stop rabbitmq >"$RESULTS/broker-stop.txt" 2>&1
delayed_cid=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
status=$(http -D "$WORK/delayed.headers" -o "$WORK/delayed.json" -w '%{http_code}' \
  -H "Authorization: Bearer $TOKEN" -H "X-Correlation-ID: $delayed_cid" -H 'Content-Type: application/json' \
  -d "{\"lines\":[{\"productId\":\"$PRODUCT\",\"quantity\":1}]}" "$API/api/v1/orders")
[[ $status == 201 ]] || fail 'Delayed order did not return 201 while the broker was stopped'
delayed_order=$(jq -er .id "$WORK/delayed.json")
sql_shop -v "order=$delayed_order" <<'SQL' >"$RESULTS/delayed-outbox.json"
SELECT json_build_object('id',id,'correlation_id',correlation_id,'published_at',published_at)
FROM orders.outbox_messages WHERE payload->>'orderId' = :'order';
SQL
jq -e --arg cid "$delayed_cid" '.correlation_id == $cid and .published_at == null' \
  "$RESULTS/delayed-outbox.json" >/dev/null || fail 'The original ID was not saved atomically with the waiting order'
docker start "$(dc ps -a -q rabbitmq)" >"$RESULTS/broker-start.txt"
wait_for 90 'delayed publish and worker completion retain the caller ID' timeline "$delayed_cid" delayed-timeline.json
passed 'broker recovery preserves the original HTTP correlation and immutable message ID'
