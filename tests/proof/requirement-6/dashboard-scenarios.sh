#!/usr/bin/env bash
# Sourced by the collection runner, after real traffic, queue-zero and target-recovery checks.
step 'R6-07 inspect file-provisioned Grafana dashboard and data source'
GRAFANA=$(published_url grafana 3000)
grafana() { http -u "$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD" "$@"; }
dashboard_ready() {
  grafana "$GRAFANA/api/dashboards/uid/shop-r6-monitoring" >"$RESULTS/grafana-dashboard.json" || return 1
  jq -e '.meta.provisioned == true and .dashboard.uid == "shop-r6-monitoring" and
    (.dashboard.panels | length) == 4 and
    ([.dashboard.panels[].fieldConfig.defaults.unit] == ["short","s","percent","short"]) and
    all(.dashboard.panels[]; .datasource.uid == "shop-prometheus")' "$RESULTS/grafana-dashboard.json" >/dev/null
}
wait_for 60 'four panels provisioned on a fresh Grafana database' dashboard_ready
grafana "$GRAFANA/api/datasources/uid/shop-prometheus" >"$RESULTS/grafana-datasource.json"
jq -e '.type == "prometheus" and .url == "http://prometheus:9090" and .access == "proxy" and .isDefault == true' \
  "$RESULTS/grafana-datasource.json" >/dev/null || fail 'Wrong provisioned data source'
dc config --format json >"$WORK/grafana-config.json"
jq -e '.services.grafana.ports[0].host_ip == "127.0.0.1" and
  .services.grafana.environment.GF_AUTH_ANONYMOUS_ENABLED == "false" and
  .services.grafana.environment.GF_USERS_ALLOW_SIGN_UP == "false"' "$WORK/grafana-config.json" >/dev/null || fail 'Grafana UI is not isolated'
rm -f "$WORK/grafana-config.json"

step 'R6-07 evaluate every checked-in panel through Grafana against real Prometheus'
index=0
while IFS= read -r expr; do
  grafana --get --data-urlencode "query=$expr" \
    "$GRAFANA/api/datasources/proxy/uid/shop-prometheus/api/v1/query" >"$RESULTS/panel-$index.json"
  jq -e '.status == "success" and (.data.result | length > 0) and
    all(.data.result[]; (.value[1] | tonumber) >= 0)' "$RESULTS/panel-$index.json" >/dev/null || fail "Panel query $index returned no valid data"
  index=$((index + 1))
done < <(jq -r '.dashboard.panels[].targets[].expr' "$RESULTS/grafana-dashboard.json")
[[ $index == 5 ]] || fail 'Expected five expressions across four panels'
for index in 0 1; do
  jq -e '([.data.result[].metric.replica] | sort) == ["api1","api2","api3"]' \
    "$RESULTS/panel-$index.json" >/dev/null || fail 'Three-replica legend is missing'
done
jq -e '.data.result[0].value[1] | tonumber == 0' "$RESULTS/panel-2.json" >/dev/null || fail 'Healthy traffic did not show 0% errors'
for index in 3 4; do
  jq -e 'all(.data.result[]; (.value[1] | tonumber) == 0)' "$RESULTS/panel-$index.json" >/dev/null || fail 'Empty named queue did not show zero'
done
error_expr=$(jq -r '.dashboard.panels[2].targets[0].expr' "$RESULTS/grafana-dashboard.json")
# A range with no scrapes must remain empty/undefined, not be replaced with a fake 0%.
grafana --get --data-urlencode "query=$error_expr" --data-urlencode "time=$(($(date +%s) + 3600))" \
  "$GRAFANA/api/datasources/proxy/uid/shop-prometheus/api/v1/query" >"$RESULTS/panel-no-traffic.json"
jq -e '.status == "success" and .data.result == []' "$RESULTS/panel-no-traffic.json" >/dev/null || fail 'No-traffic errors were replaced by zero'
passed 'all panel expressions, units, replica labels, healthy zero, empty queue and no-traffic semantics verified'

step 'R6-07 recreate Grafana without importing anything manually'
old_grafana=$(dc ps -q grafana)
dc up -d --no-deps --force-recreate --wait --wait-timeout 90 grafana >"$RESULTS/grafana-recreate.txt" 2>&1
[[ $(dc ps -q grafana) != "$old_grafana" ]] || fail 'Grafana container was not recreated'
GRAFANA=$(published_url grafana 3000)
wait_for 60 'stable dashboard UID after Grafana recreation' dashboard_ready
passed 'file provisioning survives container recreation with no UI import'
