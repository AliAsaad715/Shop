# Sourced before any business traffic so zero-valued counters are genuinely observed at the current time.
step 'R6-07 inspect file provisioning and the live idle dashboard'
GRAFANA=$(published_url grafana 3000)
grafana() { http -u "$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD" "$@"; }
dashboard_ready() {
  grafana "$GRAFANA/api/dashboards/uid/shop-r6-monitoring" >"$RESULTS/grafana-dashboard.json" || return 1
  jq -e '.meta.provisioned == true and .dashboard.uid == "shop-r6-monitoring" and
    (.dashboard.panels | length) == 4 and
    ([.dashboard.panels[].fieldConfig.defaults.unit] == ["short","s","percent","short"]) and
    all(.dashboard.panels[]; .datasource.uid == "shop-prometheus") and
    all(.dashboard.panels[0:2][]; .targets[0].legendFormat == "{{replica}}") and
    .dashboard.panels[2].targets[0].instant == true and .dashboard.panels[2].targets[0].range == false and
    .dashboard.panels[2].fieldConfig.defaults.noValue == "N/A"' "$RESULTS/grafana-dashboard.json" >/dev/null
}
wait_for 60 'four provisioned panels with a current-value errors stat' dashboard_ready
grafana "$GRAFANA/api/datasources/uid/shop-prometheus" >"$RESULTS/grafana-datasource.json"
jq -e '.type == "prometheus" and .url == "http://prometheus:9090" and .access == "proxy" and .isDefault == true' \
  "$RESULTS/grafana-datasource.json" >/dev/null || fail 'Wrong provisioned data source'
dc config --format json >"$WORK/grafana-config.json"
jq -e '.services.grafana.ports[0].host_ip == "127.0.0.1" and
  .services.grafana.environment.GF_AUTH_ANONYMOUS_ENABLED == "false" and
  .services.grafana.environment.GF_USERS_ALLOW_SIGN_UP == "false"' "$WORK/grafana-config.json" >/dev/null || fail 'Grafana UI is not isolated'
rm -f "$WORK/grafana-config.json"
idle_counters_sampled() {
  query 'sum by (replica) (rate(shop_api_requests_total{job="shop-api"}[5m]))' idle-counters.json || return 1
  jq -e '(.data.result | length) == 3 and all(.data.result[]; .value[1] == "0")' "$RESULTS/idle-counters.json" >/dev/null
}
wait_for 90 'three real zero-traffic rate series after at least two scrapes' idle_counters_sampled
error_expr=$(jq -r '.dashboard.panels[2].targets[0].expr' "$RESULTS/grafana-dashboard.json")
grafana --get --data-urlencode "query=$error_expr" \
  "$GRAFANA/api/datasources/proxy/uid/shop-prometheus/api/v1/query" >"$RESULTS/panel-live-idle.json"
jq -e '.status == "success" and .data.result == []' "$RESULTS/panel-live-idle.json" >/dev/null || fail 'Zero traffic must produce N/A, not stale history or zero'
passed 'fresh counters exist at zero and the current errors stat has no value (N/A)'
