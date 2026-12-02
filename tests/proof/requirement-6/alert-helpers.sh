# Shared by the standalone R6-08 proof and the R6-10 acceptance phases.
start_alert_services() {
  local capacity=${1:-true} include_grafana=${2:-false} email_rule=EmailQueueFull
  export COMPOSE_PROFILES=observability-demo
  if [[ $capacity == true ]]; then
    sed 's/email-backlog.yml/email-queue-full-demo.yml/' deploy/observability/prometheus.yml >"$WORK/alert-prometheus.yml"
  else
    cp deploy/observability/prometheus.yml "$WORK/alert-prometheus.yml"
    email_rule=EmailQueueBacklogHigh
  fi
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
  local services=(prometheus alertmanager alert-receiver inventory-stub)
  [[ $include_grafana != true ]] || services+=(grafana)
  dc up -d --no-build --wait --wait-timeout 120 "${services[@]}" >"$RESULTS/alert-startup.txt" 2>&1 || fail 'Alert services did not become ready'
  PROM=$(published_url prometheus 9090)
  RECEIVER=$(published_url alert-receiver 8080)
  STUB=$(published_url inventory-stub 8080)
  [[ $include_grafana != true ]] || GRAFANA=$(published_url grafana 3000)
  dc config --format json | jq '{services:(.services | with_entries(select(.key == "prometheus" or .key == "alertmanager" or .key == "alert-receiver" or .key == "inventory-stub")) |
    with_entries(.value |= {image,profiles,ports,command,volumes}))}' >"$RESULTS/alert-compose-shape.json"
  wait_for 90 'three healthy named alert targets' all_targets_up
  http "$PROM/api/v1/rules" >"$RESULTS/loaded-alert-rules.json"
  jq -e --arg email "$email_rule" '([.data.groups[].rules[] | select(.type == "alerting") | .name] | sort) ==
    (["ApiHighErrorRate","ApiReplicaDown",$email] | sort)' "$RESULTS/loaded-alert-rules.json" >/dev/null || fail 'Wrong active alert set'
  http "$PROM/api/v1/alertmanagers" >"$RESULTS/alertmanager-discovery.json"
  jq -e '.data.activeAlertmanagers | length == 1' "$RESULTS/alertmanager-discovery.json" >/dev/null || fail 'No Alertmanager destination'
}

prom_query() {
  http -G --data-urlencode "query=$1" "$PROM/api/v1/query" >"$RESULTS/$2" || return 1
  jq -e '.status == "success"' "$RESULTS/$2" >/dev/null
}
all_targets_up() {
  prom_query 'up{job="shop-api"}' alerts-up.json || return 1
  jq -e '(.data.result | length) == 3 and ([.data.result[].metric.replica] | sort) == ["api1","api2","api3"] and
    all(.data.result[]; .value[1] == "1")' "$RESULTS/alerts-up.json" >/dev/null
}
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
  printf '%s\n' "$TOKEN" >>"$WORK/issued-tokens.jsonl"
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
