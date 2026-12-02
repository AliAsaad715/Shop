#!/usr/bin/env bash
# R6-03: real Compose deployment, four scrape targets, named empty queue, replica recovery and durable history.
set +x
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
ROOT=$PWD
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
PROOF_ID=r6-03
[[ ${R6_DASHBOARD_PROOF:-false} != true ]] || PROOF_ID=r6-07
PROJECT="shop-$PROOF_ID-${RUN_ID,,}"
RESULTS_ROOT=${RESULTS_DIR:-"$ROOT/artifacts/requirement-6/$PROOF_ID"}
mkdir -p "$RESULTS_ROOT/$RUN_ID"
RESULTS=$(cd "$RESULTS_ROOT/$RUN_ID" && pwd -P)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/$PROJECT.XXXXXX")
STARTED=$(date -u +%FT%TZ)
STAGE=prerequisites STATUS=failed REASON='Run did not finish' OWNED=false CLEANED=false
JWT_SIGNING_KEY='' S3_SECRET_KEY=''
readonly PROM_IMAGE=prom/prometheus:v3.16.0
readonly COUNTER='shop_api_requests_total{job="shop-api",status_class="2xx"}'
readonly READY='rabbitmq_detailed_queue_messages_ready{job="rabbitmq",queue="email.order-confirmation",vhost="/"}'
readonly UNACKED='rabbitmq_detailed_queue_messages_unacked{job="rabbitmq",queue="email.order-confirmation",vhost="/"}'
: >"$RESULTS/checks.jsonl"

docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) jq() { command jq --binary "$@"; } ;; esac
native_path() {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;; *) printf '%s\n' "$1" ;; esac
}
dc() {
  docker compose --project-name "$PROJECT" --project-directory "$ROOT_NATIVE" --env-file "$ENV_NATIVE" \
    -f "$COMPOSE_NATIVE" -f "$OVERRIDE_NATIVE" "$@"
}
http() { MSYS_NO_PATHCONV=1 command curl --silent --show-error --fail --connect-timeout 3 --max-time 10 "$@"; }
fail() { REASON=$*; printf 'FAILED: %s\n' "$REASON" >&2; exit 1; }
step() { STAGE=$1; printf '\n== %s\n' "$STAGE"; }
passed() {
  jq -nc --arg check "$1" --arg at "$(date -u +%FT%TZ)" '{check:$check,status:"passed",timestamp:$at}' >>"$RESULTS/checks.jsonl"
  printf '   PASS: %s\n' "$1"
}
wait_for() {
  local seconds=$1 description=$2 deadline
  shift 2
  deadline=$((SECONDS + seconds))
  until "$@"; do
    ((SECONDS < deadline)) || fail "Timed out after ${seconds}s: $description"
    sleep 1
  done
}
json_or_null() { if [[ -s $RESULTS/$1 ]]; then jq -c . "$RESULTS/$1"; else printf 'null\n'; fi; }
shop_snapshot() {
  docker ps -a --filter label=com.docker.compose.project=shop --format '{{json .}}' |
    jq -s 'map({id:.ID,name:.Names,state:.State}) | sort_by(.id)'
}
redact() {
  jq -Rr --arg signing "$JWT_SIGNING_KEY" --arg storage "$S3_SECRET_KEY" \
    'reduce ([$signing,$storage][] | select(length > 0)) as $secret (.; split($secret) | join("[redacted]"))'
}
services_snapshot() {
  local ids=()
  mapfile -t ids < <(dc ps -a -q)
  ((${#ids[@]})) || return 1
  docker inspect "${ids[@]}" | jq '[.[] | {service:.Config.Labels["com.docker.compose.service"],
    id:.Id,name:(.Name | ltrimstr("/")),state:.State.Status,health:(.State.Health.Status // null),
    exit_code:.State.ExitCode,image:.Config.Image,image_id:.Image,ports:.NetworkSettings.Ports,
    mounts:[.Mounts[] | {type:.Type,name:.Name,destination:.Destination}]}]' >"$RESULTS/services.json"
}
finish() {
  local result=$?
  trap - EXIT ERR INT TERM
  set +e
  if [[ $OWNED == true ]]; then
    dc logs --no-color --timestamps 2>&1 | redact >"$RESULTS/compose.log"
    services_snapshot
    dc down --volumes --remove-orphans >"$RESULTS/cleanup.txt" 2>&1
    if [[ $? == 0 ]]; then CLEANED=true; else STATUS=failed REASON='Compose cleanup failed; see cleanup.txt'; fi
    for image in "$PROJECT-api" "$PROJECT-worker" "$PROJECT-inventory" "$PROJECT-support"; do
      if docker image inspect "$image" >/dev/null 2>&1; then
        if ! docker image rm "$image" >>"$RESULTS/cleanup.txt" 2>&1; then
          CLEANED=false STATUS=failed REASON='Application image cleanup failed; see cleanup.txt'
        fi
      fi
    done
    shop_snapshot >"$RESULTS/shop-after.json"
    if ! cmp -s "$RESULTS/shop-before.json" "$RESULTS/shop-after.json"; then
      STATUS=failed REASON='Existing shop IDs/states changed; compare shop-before.json and shop-after.json'
    fi
  fi
  [[ $result == 0 && $STATUS == passed ]] || STATUS=failed
  if type -P jq >/dev/null 2>&1; then
    jq -n --arg status "$STATUS" --arg reason "$REASON" --arg stage "$STAGE" --arg run "$RUN_ID" \
      --arg project "$PROJECT" --arg started "$STARTED" --arg finished "$(date -u +%FT%TZ)" --argjson cleaned "$CLEANED" \
      --slurpfile checks "$RESULTS/checks.jsonl" --argjson provenance "$(json_or_null provenance.json)" \
      --argjson targets "$(json_or_null targets-initial.json)" --argjson traffic "$(json_or_null distribution.json)" \
      --argjson queue "$(json_or_null queue.json)" --argjson down "$(json_or_null up-down.json)" \
      --argjson recovered "$(json_or_null up-recovered.json)" --argjson persistence "$(json_or_null persistence.json)" \
      '{status:$status,reason:$reason,stage:$stage,run_id:$run,project:$project,started_at:$started,finished_at:$finished,
        cleanup_completed:$cleaned,checks:$checks,provenance:$provenance,targets:$targets,traffic:$traffic,
        queue:$queue,replica_down:$down,replica_recovered:$recovered,persistence:$persistence}' \
      >"$RESULTS/collection.json" || {
        STATUS=failed REASON='Report assembly failed; inspect individual evidence files'
        printf '{"status":"failed","reason":"Report assembly failed"}\n' >"$RESULTS/collection.json"
      }
  else
    printf '{"status":"failed","reason":"jq is required; see summary.txt"}\n' >"$RESULTS/collection.json"
  fi
  printf '%s: %s\nRun: %s\nProject: %s\nStage: %s\nResult: %s\nCleanup: %s\n' \
    "${PROOF_ID^^}" "$STATUS" "$RUN_ID" "$PROJECT" "$STAGE" "$REASON" "$CLEANED" >"$RESULTS/summary.txt"
  rm -f "$WORK/empty.env" "$WORK/override.yaml" "$WORK/effective.json" "$WORK/headers" "$WORK/products.json" "$WORK/blocked.html"
  printf '\n%s: %s\nArtifacts: %s\nScratch publish folder: %s\n' "${STATUS^^}" "$REASON" "$RESULTS" "$WORK"
  [[ $STATUS == passed ]] && exit 0
  exit 1
}
trap finish EXIT
trap 'REASON="Command failed during $STAGE at line $LINENO"; exit 1' ERR
trap 'REASON="Run interrupted during $STAGE"; exit 1' INT TERM

for tool in docker dotnet git jq curl; do type -P "$tool" >/dev/null || fail "$tool is required"; done
docker info >/dev/null 2>&1 || fail 'Docker Engine is unavailable; start Linux containers and rerun'
[[ -f warehouse/Dockerfile ]] || fail 'Initialize the pinned warehouse submodule first'
[[ $(git -C warehouse rev-parse HEAD) == "$(git ls-tree HEAD warehouse | awk '{print $3}')" ]] || fail 'warehouse does not match the pinned commit'
[[ -z $(git -C warehouse status --porcelain) ]] || fail 'warehouse has local changes'
shop_snapshot >"$RESULTS/shop-before.json"

# No developer env file, SMTP account, host ports or Compose profiles are inherited into this project.
unset COMPOSE_FILE COMPOSE_PROFILES COMPOSE_ENV_FILES
export SHOP_NETWORK_SUBNET=${COLLECTION_NETWORK_SUBNET:-172.30.61.0/24}
export JWT_SIGNING_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
export S3_ACCESS_KEY=proof S3_BUCKET=shop-images S3_SECRET_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
export GRAFANA_PORT=0
export ALERTMANAGER_PORT=0 ALERT_RECEIVER_PORT=0
export GRAFANA_ADMIN_USER=admin GRAFANA_ADMIN_PASSWORD=R6-Grafana-Proof-123!
export API_PORT=0 PROMETHEUS_PORT=0 POSTGRES_PORT=0 REPLICA_PORT=0 REDIS_PORT=0 RABBITMQ_PORT=0 RABBITMQ_UI_PORT=0
export MAILPIT_UI_PORT=0 MAILPIT_SMTP_PORT=0 EMAIL_PROVIDER=Mailpit EMAIL_FROM='Shop <orders@shop.local>'
export SMTP_HOST=unused.invalid SMTP_PORT=587 SMTP_SECURITY=StartTls SMTP_USER='' SMTP_PASSWORD=''
export ADMIN_EMAIL=admin@shop.local ADMIN_PASSWORD='R6-Collection-123!' DEMO_SEED_ENABLED=true
export ASPNETCORE_ENVIRONMENT=Production READ_ROUTING_ENABLED=false READ_YOUR_WRITES_WINDOW=00:00:10 CATALOG_CACHE_ENABLED=true
export LOGIN_RATE_LIMIT_PERMIT_LIMIT=5 LOGIN_RATE_LIMIT_WINDOW_SECONDS=60 FRONTEND_ORIGIN=http://localhost:5173
export POSTGRES_DB=shop POSTGRES_USER=shop POSTGRES_PASSWORD=shop POSTGRES_MAX_CONNECTIONS=100
export API_DB_POOL_SIZE=15 API_READ_DB_POOL_SIZE=10 WORKER_DB_POOL_SIZE=5 MIGRATOR_DB_POOL_SIZE=5
export INVENTORY_DB_NAME=inventory INVENTORY_DB_USER=inventory INVENTORY_DB_PASSWORD=inventory INVENTORY_DELAY_MS=0 INVENTORY_LOG_LEVEL=info
export RABBITMQ_USER=shop RABBITMQ_PASSWORD=shop REPLICATION_PASSWORD=replicator REPLICA_APPLY_DELAY=0
: >"$WORK/empty.env"
cat >"$WORK/override.yaml" <<EOF
services:
  migrator: { image: $PROJECT-api }
  api1: { image: $PROJECT-api }
  api2: { image: $PROJECT-api }
  api3: { image: $PROJECT-api }
  worker: { image: $PROJECT-worker }
  inventory: { image: $PROJECT-inventory }
  alert-receiver: { image: $PROJECT-support }
EOF
ROOT_NATIVE=$(native_path "$ROOT")
ENV_NATIVE=$(native_path "$WORK/empty.env")
COMPOSE_NATIVE=$(native_path "$ROOT/compose.yaml")
OVERRIDE_NATIVE=$(native_path "$WORK/override.yaml")
jq -n --arg commit "$(git rev-parse HEAD)" --arg warehouse "$(git -C warehouse rev-parse HEAD)" \
  --arg dirty "$(git status --porcelain)" --arg sdk "$(dotnet --version)" --arg image "$PROM_IMAGE" \
  '{shop_commit:$commit,warehouse_commit:$warehouse,worktree_status:$dirty,dotnet_sdk:$sdk,prometheus_image:$image,
    application_build:"host dotnet publish; checked-in Dockerfile runtime stages"}' >"$RESULTS/provenance.json"
passed 'prerequisites and pinned source'

step 'Validate Prometheus and Compose configuration'
docker run --rm --entrypoint /bin/promtool \
  --mount "type=bind,source=$(native_path "$ROOT/deploy/observability/prometheus.yml"),target=/etc/prometheus/prometheus.yml,readonly" \
  --mount "type=bind,source=$(native_path "$ROOT/deploy/observability/rules"),target=/etc/prometheus/rules,readonly" \
  "$PROM_IMAGE" check config /etc/prometheus/prometheus.yml >"$RESULTS/promtool.txt" 2>&1 || fail 'promtool rejected the scrape configuration'
dc config --quiet || fail 'Compose configuration is invalid'
dc config --format json >"$WORK/effective.json"
jq -e '.services.prometheus.image == "prom/prometheus:v3.16.0" and
  ((.services.prometheus.profiles // []) | length) == 0 and ((.services.prometheus.depends_on // {}) | length) == 0 and
  .services.prometheus.ports[0].host_ip == "127.0.0.1" and .services.prometheus.ports[0].published == "0" and
  all(.services.rabbitmq.ports[]; .target != 15692)' "$WORK/effective.json" >/dev/null || fail 'Collector isolation/startup or broker port configuration is wrong'
jq '{services:(.services | with_entries(.value |= {image,ports,depends_on,command,volumes})),networks}' \
  "$WORK/effective.json" >"$RESULTS/compose-shape.json"
cp deploy/observability/prometheus.yml "$RESULTS/prometheus.yml"
passed 'promtool and Compose configuration'

step 'Publish the current source and start the isolated deployment'
OWNED=true
for host in Api Worker; do
  (umask 022; dotnet publish "src/Shop.$host/Shop.$host.csproj" -c Release -o "$WORK/$host" -p:UseAppHost=false -nologo -v q) \
    >"$RESULTS/publish-$host.txt" 2>&1 || fail "Shop.$host publish failed; see publish-$host.txt"
  # Use precisely the checked-in runtime stage, replacing its multi-stage COPY with the host's publish output.
  tr -d '\r' <"src/Shop.$host/Dockerfile" | awk '/^FROM .* AS runtime$/ {copy=1} copy' |
    sed 's|^COPY --from=build /app/publish \.$|COPY . .|' >"$RESULTS/$host.runtime.Dockerfile"
  [[ -s $RESULTS/$host.runtime.Dockerfile ]] || fail "No runtime stage found for Shop.$host"
  docker build -q -t "$PROJECT-${host,,}" -f "$(native_path "$RESULTS/$host.runtime.Dockerfile")" "$(native_path "$WORK/$host")" \
    >"$RESULTS/build-$host.txt" 2>&1 || fail "Shop.$host runtime image build failed"
done
dc build inventory >"$RESULTS/build-inventory.txt" 2>&1 || fail 'Warehouse image build failed'
bash tests/proof/requirement-6/build-support-image.sh "$PROJECT-support" "$WORK/Support" "$RESULTS" || fail 'Observability receiver build failed'
dc up -d --no-build --wait --wait-timeout 300 >"$RESULTS/startup.txt" 2>&1 || fail 'Compose startup failed; check startup.txt and subnet overlap'
services_snapshot
mapfile -t image_ids < <(jq -r '.[].image_id' "$RESULTS/services.json" | sort -u)
docker image inspect "${image_ids[@]}" | jq '[.[] | {id:.Id,tags:.RepoTags,digests:(.RepoDigests // [])}]' >"$RESULTS/images.json"
published_url() { printf 'http://127.0.0.1:%s\n' "$(dc port "$1" "$2" | head -n 1 | sed 's/.*://')"; }
API=$(published_url nginx 80)
PROM=$(published_url prometheus 9090)
RABBIT=$(published_url rabbitmq 15672)
deployment_healthy() { [[ $(http "$API/health") == Healthy ]]; }
wait_for 60 'the isolated API deployment to report Healthy' deployment_healthy
jq -e '([.[] | select(.service == "worker" and .state == "running")] | length) == 3 and
  all(.[] | select(.service | test("^api[123]$")); .ports["8080/tcp"] == null) and
  any(.[]; .service == "migrator" and .exit_code == 0 and .state == "exited") and
  any(.[]; .service == "rabbitmq" and .ports["15692/tcp"] == null)' "$RESULTS/services.json" >/dev/null || fail 'Unexpected private deployment layout'
app_connections() {
  http -u shop:shop "$RABBIT/api/connections" | jq '[.[] | {name:.client_properties.connection_name,vhost,state} |
    select(.name != null) | select((.name | startswith("shop-api ")) or (.name | startswith("shop-worker ")))]' \
    >"$RESULTS/connections.json" || return 1
  jq -e 'length == 6 and all(.[]; .state == "running" and .vhost == "/") and
    ([.[] | select(.name | startswith("shop-api ")) | .name] | sort) == ["shop-api api1","shop-api api2","shop-api api3"] and
    ([.[] | select(.name | startswith("shop-worker "))] | length) == 3' "$RESULTS/connections.json" >/dev/null
}
wait_for 60 'six running application connections using the configured scrape vhost /' app_connections
passed 'healthy isolated stack and active vhost'

query() {
  local expression=$1 file=$2 at=${3:-} args=(-G --data-urlencode "query=$1")
  [[ -z $at ]] || args+=(--data-urlencode "time=$at")
  http "${args[@]}" "$PROM/api/v1/query" >"$RESULTS/$file" || return 1
  jq -e '.status == "success" and .data.resultType == "vector"' "$RESULTS/$file" >/dev/null
}
up_state() {
  local phase=$1 api2=$2
  query 'up{job="shop-api"}' "up-$phase.json" || return 1
  jq -e --argjson api2 "$api2" '(.data.result | sort_by(.metric.replica) |
    map({replica:.metric.replica,instance:.metric.instance,up:(.value[1] | tonumber)})) ==
    [{replica:"api1",instance:"api1:8080",up:1},{replica:"api2",instance:"api2:8080",up:$api2},{replica:"api3",instance:"api3:8080",up:1}]' \
    "$RESULTS/up-$phase.json" >/dev/null || return 1
  query 'up{job="rabbitmq"}' "broker-up-$phase.json" || return 1
  jq -e '.data.result | length == 1 and .[0].metric.instance == "rabbitmq:15692" and .[0].value[1] == "1"' \
    "$RESULTS/broker-up-$phase.json" >/dev/null
}
targets_up() {
  http "$PROM/api/v1/targets?state=active" >"$RESULTS/targets-initial.json" || return 1
  jq -e '.status == "success" and (.data.activeTargets | length) == 4 and
    all(.data.activeTargets[]; .health == "up" and .lastError == "") and
    ([.data.activeTargets[] | select(.labels.job == "shop-api") | .scrapeUrl] | sort) ==
      ["http://api1:8080/metrics","http://api2:8080/metrics","http://api3:8080/metrics"] and
    any(.data.activeTargets[]; .labels.job == "rabbitmq" and (.scrapeUrl | startswith("http://rabbitmq:15692/metrics/detailed?")) and
      (.scrapeUrl | contains("family=queue_coarse_metrics")) and (.scrapeUrl | contains("vhost=%2F")))' \
    "$RESULTS/targets-initial.json" >/dev/null && up_state initial 1
}
step 'Collect from all four static targets'
wait_for 90 'four healthy scrape targets with stable replica labels' targets_up
passed 'four live scrape targets with correct jobs, URLs and replica labels'

queue_zero() {
  query "$READY" queue-ready.json && query "$UNACKED" queue-unacked.json || return 1
  for file in queue-ready.json queue-unacked.json; do
    jq -e '.data.result | length == 1 and .[0].metric.queue == "email.order-confirmation" and
      .[0].metric.vhost == "/" and .[0].value[1] == "0"' "$RESULTS/$file" >/dev/null || return 1
  done
}
wait_for 90 'existing ready/unacked series for the empty named queue' queue_zero
jq -n --slurpfile ready "$RESULTS/queue-ready.json" --slurpfile unacked "$RESULTS/queue-unacked.json" \
  '{ready:$ready[0],unacked:$unacked[0]}' >"$RESULTS/queue.json"
passed 'named empty queue has two real zero-valued series'
if [[ ${R6_DASHBOARD_PROOF:-false} == true ]]; then
  source "$ROOT/tests/proof/requirement-6/dashboard-provisioning.sh"
fi

step 'Ingest business metrics without exposing exporters through Nginx'
: >"$RESULTS/distribution.jsonl"
for ((i=1; i<=60; i++)); do
  status=$(http -D "$(native_path "$WORK/headers")" -o "$(native_path "$WORK/products.json")" -w '%{http_code}' "$API/api/v1/products")
  replica=$(tr -d '\r' <"$WORK/headers" | awk 'tolower($1) == "x-instance:" {print $2}')
  [[ $status == 200 && $replica =~ ^api[123]$ ]] || fail 'Product read failed or has no known X-Instance'
  jq -nc --arg replica "$replica" '{replica:$replica}' >>"$RESULTS/distribution.jsonl"
done
jq -s '{total:length,counts:(group_by(.replica) | map({key:.[0].replica,value:length}) | from_entries)}' \
  "$RESULTS/distribution.jsonl" >"$RESULTS/distribution.json"
jq -e '(.counts | keys) == ["api1","api2","api3"]' "$RESULTS/distribution.json" >/dev/null || fail 'Reads did not reach all replicas'
ingested() {
  query "$COUNTER" counters.json && query 'shop_api_request_duration_seconds_count{job="shop-api"}' histogram-counts.json &&
    query 'count by (replica) (shop_api_request_duration_seconds_bucket{job="shop-api"})' histogram-buckets.json || return 1
  for file in counters.json histogram-counts.json; do
    jq -e '(.data.result | length) == 3 and ([.data.result[].metric.replica] | sort) == ["api1","api2","api3"] and
      all(.data.result[]; (.value[1] | tonumber) > 0)' "$RESULTS/$file" >/dev/null || return 1
  done
  jq -e '(.data.result | length) == 3 and all(.data.result[]; .value[1] == "9")' "$RESULTS/histogram-buckets.json" >/dev/null
}
wait_for 90 'counter and classic histogram samples from every replica' ingested
blocked=$(MSYS_NO_PATHCONV=1 command curl --silent --show-error --connect-timeout 3 --max-time 10 \
  -o "$(native_path "$WORK/blocked.html")" -w '%{http_code}' "$API/metrics")
[[ $blocked == 404 ]] || fail 'Nginx exposes the private metrics endpoint'
passed 'business counters and classic histograms ingested; Nginx blocks /metrics'

step 'Keep a stopped replica visible and observe its recovery'
dc stop api2 >"$RESULTS/api2-stop.txt" 2>&1
wait_for 60 'api2 up=0 while api1/api3 and RabbitMQ remain up' up_state down 0
http "$PROM/api/v1/targets?state=active" >"$RESULTS/targets-down.json"
jq -e '(.data.activeTargets | length) == 4 and any(.data.activeTargets[];
  .labels.replica == "api2" and .health == "down")' "$RESULTS/targets-down.json" >/dev/null || fail 'Stopped replica disappeared from static targets'
# Compose start also starts dependencies, including the exited one-shot migrator. Recover only this replica.
docker start "$(dc ps -a -q api2)" >"$RESULTS/api2-start.txt" 2>&1
wait_for 90 'api2 recovered under its original labels' up_state recovered 1
passed 'stopped api2 retained its target and recovered without configuration changes'

step 'Recreate Prometheus and read the earlier sample from its persistent volume'
query "$COUNTER" history-before.json
HISTORY_TIME=$(jq -r '.data.result[0].value[0]' "$RESULTS/history-before.json")
old_id=$(dc ps -q prometheus)
old_volume=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/prometheus"}}{{.Name}}{{end}}{{end}}' "$old_id")
dc up -d --no-build --no-deps --force-recreate --wait --wait-timeout 90 prometheus >"$RESULTS/prometheus-recreate.txt" 2>&1
new_id=$(dc ps -q prometheus)
new_volume=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/prometheus"}}{{.Name}}{{end}}{{end}}' "$new_id")
[[ $new_id != "$old_id" && -n $old_volume && $new_volume == "$old_volume" ]] || fail 'Prometheus was not recreated with the same named volume'
# Port 0 is assigned again on recreation; the old query address is no longer valid.
PROM=$(published_url prometheus 9090)
query "$COUNTER" history-after.json "$HISTORY_TIME"
jq -e --slurpfile before "$RESULTS/history-before.json" \
  '(.data.result | sort_by(.metric.replica)) == ($before[0].data.result | sort_by(.metric.replica)) and (.data.result | length) == 3' \
  "$RESULTS/history-after.json" >/dev/null || fail 'The pre-recreation sample did not survive'
wait_for 90 'all scrape targets healthy after Prometheus recreation' up_state restarted 1
jq -n --arg before "$old_id" --arg after "$new_id" --arg volume "$new_volume" --arg at "$HISTORY_TIME" \
  --slurpfile history "$RESULTS/history-after.json" \
  '{old_container:$before,new_container:$after,volume:$volume,query_time:$at,historical_query:$history[0]}' >"$RESULTS/persistence.json"
passed 'historical samples survived Prometheus container recreation'
if [[ ${R6_DASHBOARD_PROOF:-false} == true ]]; then
  source "$ROOT/tests/proof/requirement-6/dashboard-scenarios.sh"
fi
STATUS=passed REASON="All $PROOF_ID collection/dashboard checks passed" STAGE=complete
