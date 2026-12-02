#!/usr/bin/env bash
# R6-01: baseline the real R5 stack in a disposable Compose project, then follow one order to Mailpit.
set +x
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
ROOT=$PWD
source "$ROOT/tests/proof/requirement-6/python-runtime.sh"
CORRELATION_PROOF=${R6_GRPC_CORRELATION_PROOF:-false}
PROOF_ID=r6-01
[[ $CORRELATION_PROOF != true ]] || PROOF_ID=r6-05
[[ ${R6_OUTBOX_CORRELATION_PROOF:-false} != true ]] || PROOF_ID=r6-06
[[ ${R6_ALERT_PROOF:-false} != true ]] || PROOF_ID=r6-08
[[ ${R6_PRIVACY_PROOF:-false} != true ]] || PROOF_ID=r6-09
[[ -z ${R6_ACCEPTANCE_PHASE:-} ]] || PROOF_ID="r6-10-$R6_ACCEPTANCE_PHASE"
RUN_ID=${PROOF_RUN_ID:-"$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"}
PROJECT="shop-$PROOF_ID-${RUN_ID,,}"
RESULTS_ROOT=${RESULTS_DIR:-"$ROOT/artifacts/requirement-6/$PROOF_ID"}
mkdir -p "${PROOF_RESULTS_PATH:-$RESULTS_ROOT/$RUN_ID}"
RESULTS=$(cd "${PROOF_RESULTS_PATH:-$RESULTS_ROOT/$RUN_ID}" && pwd -P)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/$PROJECT.XXXXXX")
STARTED=$(date -u +%FT%TZ)
STAGE=prerequisites STATUS=failed REASON='Run did not finish' OWNED=false CLEANED=false
TOKEN='' JWT_SIGNING_KEY='' S3_SECRET_KEY='' TEST_PASSWORD='R6-Check-Pass-123!'
if [[ ${R6_PRIVACY_PROOF:-false} == true ]]; then
  TEST_PASSWORD="R609-Pass-${RUN_ID}!"
  PRIVACY_TOKEN="R609-Token-${RUN_ID}"
  PRIVACY_COOKIE="R609-Cookie-${RUN_ID}"
fi
readonly PRODUCT=019a2180-0000-7000-8000-000000000202
readonly EMAIL_QUEUE=email.order-confirmation DLQ=email.order-confirmation.dlq
: >"$RESULTS/checks.jsonl"

# Windows Docker needs native host paths, while paths/commands inside containers must stay POSIX.
docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }
case "$(uname -s)" in
  # Native jq.exe otherwise adds CR to every value read by Bash (including image IDs and the vhost).
  MINGW*|MSYS*|CYGWIN*) jq() { command jq --binary "$@"; } ;;
esac
native_path() {
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
dc() {
  local extras=()
  [[ -z ${ALERT_OVERRIDE_NATIVE:-} ]] || extras+=(-f "$ALERT_OVERRIDE_NATIVE")
  [[ -z ${ALERT_API_OVERRIDE_NATIVE:-} ]] || extras+=(-f "$ALERT_API_OVERRIDE_NATIVE")
  docker compose --project-name "$PROJECT" --project-directory "$ROOT_NATIVE" \
    --env-file "$ENV_NATIVE" -f "$COMPOSE_NATIVE" -f "$OVERRIDE_NATIVE" "${extras[@]}" "$@"
}
http() { curl --silent --show-error --fail --connect-timeout 3 --max-time 10 "$@"; }
fail() { REASON=$*; printf 'FAILED: %s\n' "$REASON" >&2; exit 1; }
step() { STAGE=$1; printf '\n== %s\n' "$STAGE"; }
passed() {
  jq -nc --arg check "$1" --arg at "$(date -u +%FT%TZ)" '{check:$check,status:"passed",timestamp:$at}' \
    >>"$RESULTS/checks.jsonl"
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
json_or_null() {
  if [[ -s $RESULTS/$1 ]]; then jq -c . "$RESULTS/$1"; else printf 'null\n'; fi
}
redact() {
  jq -Rr --arg token "$TOKEN" --arg signing "$JWT_SIGNING_KEY" --arg storage "$S3_SECRET_KEY" \
    --arg password "$TEST_PASSWORD" \
    'reduce ([$token,$signing,$storage,$password][] | select(length > 0)) as $secret
      (.; split($secret) | join("[redacted]"))'
}
shop_snapshot() {
  docker ps -a --filter label=com.docker.compose.project=shop --format '{{json .}}' |
    jq -s 'map({id:.ID,name:.Names,state:.State}) | sort_by(.id)'
}
services_snapshot() {
  local ids=()
  mapfile -t ids < <(dc ps -a -q)
  ((${#ids[@]})) || return 1
  docker inspect "${ids[@]}" | jq '[.[] | {
    service:.Config.Labels["com.docker.compose.service"],container:(.Name | ltrimstr("/")),id:.Id,
    state:.State.Status,health:(.State.Health.Status // null),exit_code:.State.ExitCode,
    started_at:.State.StartedAt,finished_at:.State.FinishedAt,image:.Config.Image,image_id:.Image,
    published_ports:[(.NetworkSettings.Ports // {}) | to_entries[] | select(.value != null) |
      {target:.key,bindings:.value}]}]' >"$RESULTS/services.json"
}
finish() {
  local result=$?
  trap - EXIT ERR INT TERM
  set +e
  if [[ $OWNED == true ]]; then
    if [[ ${R6_ALERT_PROOF:-false} == true || -n ${R6_ACCEPTANCE_PHASE:-} ]]; then
      # Only named containers owned by this run; stop a still-running load generator on failure/interruption.
      for phase in replica errors recovery mixed fault healthy; do docker rm -f "$PROJECT-k6-$phase" >/dev/null 2>&1 || true; done
      [[ -z ${RECEIVER:-} ]] || http "$RECEIVER/events" >"$RESULTS/receiver-final.json" 2>/dev/null || true
    fi
    # Capture the failed state BEFORE deleting only this run's project and images.
    if [[ ${R6_PRIVACY_PROOF:-false} == true ]]; then
      # Scan raw stdout AND stderr before any artifact redaction. Keep credential-bearing files private.
      if dc logs --no-color --timestamps >"$WORK/privacy-raw.log" 2>&1; then
        [[ ! -f $WORK/apis-before-recreate.log ]] || cat "$WORK/apis-before-recreate.log" >>"$WORK/privacy-raw.log"
        if ! "$PYTHON_BIN" "$ROOT/tests/proof/requirement-6/check-log-privacy.py" "$WORK/privacy-raw.log" \
          "$WORK/privacy-secrets.json" "$RESULTS/privacy-cases.json" "$RESULTS/privacy.json"; then
          STATUS=failed REASON='Raw log privacy validation failed; see privacy.json'
        fi
      else
        STATUS=failed REASON='Could not capture raw Compose logs'
      fi
      # Never upload a leaking raw log, even on failure. The report contains counts, never secret values/lines.
      if [[ $STATUS == passed ]]; then
        redact <"$WORK/privacy-raw.log" >"$RESULTS/compose.log"
        if [[ -n ${R6_ACCEPTANCE_PHASE:-} ]]; then
          "$PYTHON_BIN" "$ROOT/tests/proof/requirement-6/acceptance-report.py" publish "$WORK" "$RESULTS" || {
            STATUS=failed REASON='Acceptance evidence publication failed'
          }
        fi
      fi
    else
      dc logs --no-color --timestamps 2>&1 | redact >"$RESULTS/compose.log"
    fi
    # Compose only retains the current container's output after the controlled warehouse recreate.
    if [[ -f $RESULTS/inventory-before-delay.log ]]; then
      cat "$RESULTS/inventory-before-delay.log" >>"$RESULTS/compose.log"
    fi
    if [[ -f $RESULTS/apis-before-alerts.log ]]; then
      cat "$RESULTS/apis-before-alerts.log" >>"$RESULTS/compose.log"
    fi
    services_snapshot
    dc down --volumes --remove-orphans >"$RESULTS/cleanup.txt" 2>&1
    if [[ $? == 0 ]]; then CLEANED=true; else STATUS=failed; REASON='Compose cleanup failed; see cleanup.txt'; fi
    for image in "$PROJECT-api" "$PROJECT-worker" "$PROJECT-inventory" "$PROJECT-support"; do
      [[ ${PROOF_KEEP_BUILD:-false} != true || ! -f ${PROOF_IMAGE_SET:-/nonexistent} ]] || continue
      if docker image inspect "$image" >/dev/null 2>&1; then
        if ! docker image rm "$image" >>"$RESULTS/cleanup.txt" 2>&1; then
          CLEANED=false STATUS=failed REASON='Application image cleanup failed; see cleanup.txt'
        fi
      fi
    done
    shop_snapshot >"$RESULTS/shop-after.json"
    if ! cmp -s "$RESULTS/shop-before.json" "$RESULTS/shop-after.json"; then
      STATUS=failed REASON='Existing shop container IDs/states changed; see shop-before.json and shop-after.json'
    fi
  fi
  [[ $result == 0 && $STATUS == passed ]] || STATUS=failed
  if type -P jq >/dev/null 2>&1; then
    jq -n --arg run_id "$RUN_ID" --arg project "$PROJECT" --arg status "$STATUS" --arg stage "$STAGE" \
      --arg reason "$REASON" --arg started "$STARTED" --arg finished "$(date -u +%FT%TZ)" \
      --argjson cleaned "$CLEANED" --slurpfile checks "$RESULTS/checks.jsonl" \
      --argjson provenance "$(json_or_null provenance.json)" --argjson services "$(json_or_null services.json)" \
      --argjson replicas "$(json_or_null replicas.json)" --argjson traffic "$(json_or_null distribution.json)" \
      --argjson rabbitmq "$(json_or_null rabbitmq.json)" --argjson order "$(json_or_null order.json)" \
      --argjson correlation "$(json_or_null correlation.json)" \
      '{run_id:$run_id,project:$project,status:$status,stage:$stage,reason:$reason,
        started_at:$started,finished_at:$finished,cleanup_completed:$cleaned,checks:$checks,
        provenance:$provenance,services:$services,replicas:$replicas,traffic:$traffic,rabbitmq:$rabbitmq,order:$order,correlation:$correlation}' \
      >"$RESULTS/baseline.json" || {
        STATUS=failed REASON='Could not assemble baseline.json; inspect the individual evidence files'
        printf '{"status":"failed","reason":"Report assembly failed; see individual evidence files"}\n' >"$RESULTS/baseline.json"
      }
  else
    printf '{"status":"failed","reason":"jq is required; see summary.txt"}\n' >"$RESULTS/baseline.json"
  fi
  {
    printf '%s baseline: %s\nRun: %s\nProject: %s\nStarted (UTC): %s\n' "${PROOF_ID^^}" "$STATUS" "$RUN_ID" "$PROJECT" "$STARTED"
    printf 'Stage: %s\nResult: %s\nProject cleanup completed: %s\n' "$STAGE" "$REASON" "$CLEANED"
    if [[ $STATUS == passed ]]; then
      printf 'API replicas: api1, api2, api3; workers: 3; vhost: %s\n' "$VHOST"
      printf 'Queue limits (messages/bytes): %s / %s\n' "$MAX_MESSAGES" "$MAX_BYTES"
      printf 'Order: %s\nMessage: %s\nWorker: %s\nStock: %s -> %s\n' \
        "$ORDER" "$MESSAGE" "$DELIVERY_WORKER" "$STOCK_BEFORE" "$STOCK_AFTER"
    fi
  } >"$RESULTS/summary.txt"
  # Only credential-bearing scratch files belong here; remove named files, never a recursive computed path.
  rm -f "$WORK/empty.env" "$WORK/override.yaml" "$WORK/effective.json" "$WORK/order.headers" "$WORK/order.json" \
    "$WORK/login.json" "$WORK/mail.json" "$WORK/mail-search.json" "$WORK/grpc.headers" "$WORK/grpc-response.json" \
    "$WORK/alert-override.yaml" "$WORK/alert-api-override.yaml" "$WORK/alert-prometheus.yml" "$WORK/alert-token.txt" "$WORK/k6-summary.json" \
    "$WORK/privacy-raw.log" "$WORK/privacy-secrets.json" "$WORK/privacy-secrets-next.json" "$WORK/privacy-response.json" "$WORK/privacy.headers"
  if [[ -n ${R6_ACCEPTANCE_PHASE:-} ]]; then
    "$PYTHON_BIN" "$ROOT/tests/proof/requirement-6/acceptance-report.py" remove-private "$WORK" || {
      printf 'Failed to remove named private acceptance files.\n' >&2
    }
  fi
  rm -f "$WORK/issued-tokens.jsonl"
  rmdir "$WORK" 2>/dev/null
  printf '\n%s: %s\nArtifacts: %s\n' "${STATUS^^}" "$REASON" "$RESULTS"
  [[ ${BASELINE_USE_HOST_PUBLISH:-false} != true ]] || printf 'Scratch publish folder: %s\n' "$WORK"
  [[ $STATUS == passed ]] && exit 0
  exit 1
}
trap finish EXIT
trap 'REASON="Command failed during $STAGE at line $LINENO"; exit 1' ERR
trap 'REASON="Run interrupted during $STAGE"; exit 1' INT TERM

for tool in docker git jq curl; do type -P "$tool" >/dev/null || fail "$tool is required"; done
[[ ${R6_PRIVACY_PROOF:-false} != true && -z ${R6_ACCEPTANCE_PHASE:-} ]] || select_python || fail 'Python is required for privacy/acceptance checks'
[[ ${BASELINE_USE_HOST_PUBLISH:-false} != true ]] || type -P dotnet >/dev/null || fail 'dotnet is required for host publish'
docker info >/dev/null 2>&1 || fail 'Docker Engine is unavailable; start Docker Desktop (Linux containers) and rerun'
docker compose version >/dev/null || fail 'Docker Compose v2 or later is required'
[[ -f warehouse/Dockerfile ]] || fail 'Initialize the warehouse with git submodule update --init warehouse'
WAREHOUSE_COMMIT=$(git -C warehouse rev-parse HEAD)
EXPECTED_WAREHOUSE=$(git ls-tree HEAD warehouse | awk '{print $3}')
if [[ $CORRELATION_PROOF == true && ${R6_ALLOW_WORKTREE_SOURCE:-false} == true ]]; then
  printf 'Development proof: building the recorded warehouse worktree, including uncommitted changes.\n'
else
  [[ $WAREHOUSE_COMMIT == "$EXPECTED_WAREHOUSE" ]] || fail 'warehouse does not match the submodule commit pinned by Shop'
  [[ -z $(git -C warehouse status --porcelain) ]] || fail 'warehouse has local changes; use a clean pinned submodule'
fi
shop_snapshot >"$RESULTS/shop-before.json"

# Every substituted setting is owned by this run, including settings inherited from the invoking shell.
unset COMPOSE_FILE COMPOSE_PROFILES COMPOSE_ENV_FILES
export SHOP_NETWORK_SUBNET=${BASELINE_NETWORK_SUBNET:-172.30.60.0/24}
export JWT_SIGNING_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
export S3_ACCESS_KEY=proof S3_BUCKET=shop-images
export S3_SECRET_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
export GRAFANA_PORT=0
if [[ -n ${R6_ACCEPTANCE_PHASE:-} ]]; then
  export GRAFANA_ADMIN_USER=admin GRAFANA_ADMIN_PASSWORD="R610-Grafana-$RUN_ID!"
fi
export ALERTMANAGER_PORT=0 ALERT_RECEIVER_PORT=0
export API_PORT=0 POSTGRES_PORT=0 REPLICA_PORT=0 REDIS_PORT=0 RABBITMQ_PORT=0 RABBITMQ_UI_PORT=0
export PROMETHEUS_PORT=0
export MAILPIT_UI_PORT=0 MAILPIT_SMTP_PORT=0 EMAIL_PROVIDER=Mailpit EMAIL_FROM='Shop <orders@shop.local>'
export SMTP_HOST=unused.invalid SMTP_PORT=587 SMTP_SECURITY=StartTls SMTP_USER='' SMTP_PASSWORD=''
export ADMIN_EMAIL=admin@shop.local ADMIN_PASSWORD='R6-Admin-Pass-123!' DEMO_SEED_ENABLED=true
export ASPNETCORE_ENVIRONMENT=Production READ_ROUTING_ENABLED=false READ_YOUR_WRITES_WINDOW=00:00:10
export CATALOG_CACHE_ENABLED=true LOGIN_RATE_LIMIT_PERMIT_LIMIT=5 LOGIN_RATE_LIMIT_WINDOW_SECONDS=60
export FRONTEND_ORIGIN=http://localhost:5173 POSTGRES_DB=shop POSTGRES_USER=shop POSTGRES_PASSWORD=shop
export POSTGRES_MAX_CONNECTIONS=100 API_DB_POOL_SIZE=15 API_READ_DB_POOL_SIZE=10 WORKER_DB_POOL_SIZE=5 MIGRATOR_DB_POOL_SIZE=5
export INVENTORY_DB_NAME=inventory INVENTORY_DB_USER=inventory INVENTORY_DB_PASSWORD=inventory
export INVENTORY_LOG_LEVEL=info INVENTORY_DELAY_MS=0 RABBITMQ_USER=shop RABBITMQ_PASSWORD=shop
export REPLICATION_PASSWORD=replicator REPLICA_APPLY_DELAY=0
: >"$WORK/empty.env"
API_IMAGE="$PROJECT-api" WORKER_IMAGE="$PROJECT-worker" INVENTORY_IMAGE="$PROJECT-inventory" SUPPORT_IMAGE="$PROJECT-support"
REUSE_BUILD=false
if [[ -n ${PROOF_IMAGE_SET:-} && -f $PROOF_IMAGE_SET ]]; then
  "$PYTHON_BIN" "$ROOT/tests/proof/requirement-6/acceptance-report.py" verify-source "$PROOF_IMAGE_SET" || fail 'Shared build does not match the current source'
  for role in api worker inventory support; do
    image_tag=$(jq -er --arg role "$role" '.images[$role].tag' "$PROOF_IMAGE_SET")
    image_id=$(docker image inspect -f '{{.Id}}' "$image_tag")
    [[ $image_id == "$(jq -er --arg role "$role" '.images[$role].id' "$PROOF_IMAGE_SET")" ]] || fail 'Shared image ID mismatch'
  done
  API_IMAGE=$(jq -r .images.api.tag "$PROOF_IMAGE_SET")
  WORKER_IMAGE=$(jq -r .images.worker.tag "$PROOF_IMAGE_SET")
  INVENTORY_IMAGE=$(jq -r .images.inventory.tag "$PROOF_IMAGE_SET")
  SUPPORT_IMAGE=$(jq -r .images.support.tag "$PROOF_IMAGE_SET")
  REUSE_BUILD=true
fi
cat >"$WORK/override.yaml" <<EOF
services:
  migrator: { image: $API_IMAGE }
  api1: { image: $API_IMAGE }
  api2: { image: $API_IMAGE }
  api3: { image: $API_IMAGE }
  worker: { image: $WORKER_IMAGE }
  inventory: { image: $INVENTORY_IMAGE }
  alert-receiver: { image: $SUPPORT_IMAGE }
  inventory-stub: { image: $SUPPORT_IMAGE }
EOF
ROOT_NATIVE=$(native_path "$ROOT")
ENV_NATIVE=$(native_path "$WORK/empty.env")
COMPOSE_NATIVE=$(native_path "$ROOT/compose.yaml")
OVERRIDE_NATIVE=$(native_path "$WORK/override.yaml")
jq -n --arg commit "$(git rev-parse HEAD)" --arg warehouse "$WAREHOUSE_COMMIT" \
  --arg dirty "$(git status --porcelain)" --arg engine "$(docker version --format '{{.Server.Version}}')" \
  --arg warehouse_dirty "$(git -C warehouse status --porcelain)" --arg host_publish "${BASELINE_USE_HOST_PUBLISH:-false}" \
  --arg compose "$(docker compose version --short)" \
  '{shop_commit:$commit,warehouse_commit:$warehouse,worktree_status:$dirty,warehouse_worktree_status:$warehouse_dirty,
    host_publish:($host_publish == "true"),docker_engine:$engine,compose:$compose,
    configuration:{environment:"Production",email_provider:"Mailpit",read_routing:false,demo_seed:true}}' \
  >"$RESULTS/provenance.json"
passed 'prerequisites and warehouse source provenance recorded'

step 'Build and start the isolated R5 stack'
dc config --quiet || fail 'Invalid isolated Compose configuration'
dc config --format json >"$WORK/effective.json"
# Publish the configuration shape, never the environment/connection strings or the full Docker inspect result.
jq '{name,services:(.services | with_entries(.value |= {image,ports,depends_on})),networks}' \
  "$WORK/effective.json" >"$RESULTS/compose-shape.json"
OWNED=true
if [[ $REUSE_BUILD == true ]]; then
  passed 'reusing the exact recorded application image IDs'
elif [[ ${BASELINE_USE_HOST_PUBLISH:-false} == true ]]; then
  # Same runtime stages as the Dockerfiles; only compilation uses the host SDK/package cache.
  for host in Api Worker; do
    (umask 022; dotnet publish "src/Shop.$host/Shop.$host.csproj" -c Release -o "$(native_path "$WORK/$host")" -p:UseAppHost=false -nologo -v q) \
      >"$RESULTS/publish-$host.txt" 2>&1 || fail "Shop.$host publish failed; see publish-$host.txt"
    tr -d '\r' <"src/Shop.$host/Dockerfile" | awk '/^FROM .* AS runtime$/ {copy=1} copy' |
      sed 's|^COPY --from=build /app/publish \.$|COPY . .|' >"$RESULTS/$host.runtime.Dockerfile"
    [[ -s $RESULTS/$host.runtime.Dockerfile ]] || fail "No runtime stage found for Shop.$host"
    docker build -q -t "$PROJECT-${host,,}" -f "$(native_path "$RESULTS/$host.runtime.Dockerfile")" "$(native_path "$WORK/$host")" \
      >"$RESULTS/build-$host.txt" 2>&1 || fail "Shop.$host runtime build failed"
  done
  dc build inventory >"$RESULTS/build.log" 2>&1 || fail 'Warehouse image build failed; see build.log'
else
  dc build api1 worker inventory >"$RESULTS/build.log" 2>&1 || fail 'Image build failed; see build.log'
fi
if [[ $REUSE_BUILD != true && ( ${R6_ALERT_PROOF:-false} == true || -n ${R6_ACCEPTANCE_PHASE:-} ) ]]; then
  bash tests/proof/requirement-6/build-support-image.sh "$PROJECT-support" "$WORK/Support" "$RESULTS" || fail 'Observability support build failed'
fi
if [[ -n ${PROOF_IMAGE_SET:-} ]]; then
  if [[ $REUSE_BUILD != true ]]; then
    jq -n --arg api "$API_IMAGE" --arg worker "$WORKER_IMAGE" --arg inventory "$INVENTORY_IMAGE" --arg support "$SUPPORT_IMAGE" \
      --arg aid "$(docker image inspect -f '{{.Id}}' "$API_IMAGE")" --arg wid "$(docker image inspect -f '{{.Id}}' "$WORKER_IMAGE")" \
      --arg iid "$(docker image inspect -f '{{.Id}}' "$INVENTORY_IMAGE")" --arg sid "$(docker image inspect -f '{{.Id}}' "$SUPPORT_IMAGE")" \
      '{images:{api:{tag:$api,id:$aid},worker:{tag:$worker,id:$wid},inventory:{tag:$inventory,id:$iid},support:{tag:$support,id:$sid}}}' >"$PROOF_IMAGE_SET"
    "$PYTHON_BIN" "$ROOT/tests/proof/requirement-6/acceptance-report.py" stamp-source "$PROOF_IMAGE_SET"
  fi
  cp "$PROOF_IMAGE_SET" "$RESULTS/build-images.json"
fi
dc up -d --no-build --wait --wait-timeout 300 api1 api2 api3 worker nginx \
  >"$RESULTS/startup.txt" 2>&1 || fail 'Stack startup failed; see startup.txt (check subnet overlap if the network failed)'
services_snapshot
jq -e '
  ([.[] | select(.service == "worker" and .state == "running")] | length) == 3 and
  ([.[] | select(.service | test("^api[123]$"))] | length) == 3 and
  all(.[] | select(.service | test("^api[123]$")); .state == "running" and (.published_ports | length) == 0) and
  any(.[]; .service == "migrator" and .state == "exited" and .exit_code == 0) and
  (. as $services | first(.[] | select(.service == "migrator")) | .finished_at as $finished |
    all($services[] | select((.service == "worker") or (.service | test("^api[123]$"))); .started_at >= $finished))
' "$RESULTS/services.json" >/dev/null || fail 'Expected three private APIs, three workers and a successful preceding migrator'
mapfile -t image_ids < <(jq -r '.[].image_id' "$RESULTS/services.json" | sort -u)
docker image inspect "${image_ids[@]}" | jq '[.[] | {id:.Id,tags:.RepoTags,digests:(.RepoDigests // [])}]' \
  >"$RESULTS/images.json"
passed 'three API replicas and three workers started after the migrator'

step 'Probe every replica and Nginx'
probe_replica() {
  local service=$1 response status instance
  response=$(dc exec -T "$service" bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/8080; printf "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" >&3; timeout 10 cat <&3') || return 1
  status=$(awk 'NR == 1 {print $2}' <<<"$response")
  instance=$(tr -d '\r' <<<"$response" | awk 'tolower($1) == "x-instance:" {print $2}')
  [[ $status == 200 && $instance == "$service" ]] || return 1
  tr -d '\r' <<<"$response" | grep -qx Healthy || return 1
  jq -n --arg replica "$service" '{replica:$replica,http_status:200,health:"Healthy",x_instance:$replica}' \
    >"$RESULTS/$service.json"
}
for service in api1 api2 api3; do wait_for 60 "$service to report Healthy" probe_replica "$service"; done
jq -s . "$RESULTS/api1.json" "$RESULTS/api2.json" "$RESULTS/api3.json" >"$RESULTS/replicas.json"
published_url() { printf 'http://127.0.0.1:%s\n' "$(dc port "$1" "$2" | head -n 1 | sed 's/.*://')"; }
API=$(published_url nginx 80)
RABBIT=$(published_url rabbitmq 15672)
MAILPIT=$(published_url mailpit 8025)
[[ $(http "$API/health") == Healthy ]] || fail 'Nginx /health is not Healthy'
[[ $(http -L -o /dev/null -w '%{http_code}' "$API/docs") == 200 ]] || fail 'Nginx /docs did not return 200'
: >"$RESULTS/distribution.jsonl"
for ((i=1; i<=60; i++)); do
  status=$(http -D "$WORK/order.headers" -o /dev/null -w '%{http_code}' "$API/api/v1/products")
  instance=$(tr -d '\r' <"$WORK/order.headers" | awk 'tolower($1) == "x-instance:" {print $2}')
  [[ $status == 200 && $instance =~ ^api[123]$ ]] || fail 'Product read through Nginx failed or returned an unknown replica'
  jq -nc --arg instance "$instance" '{replica:$instance,http_status:200}' >>"$RESULTS/distribution.jsonl"
done
jq -s '{total:length,counts:(group_by(.replica) | map({key:.[0].replica,value:length}) | from_entries)}' \
  "$RESULTS/distribution.jsonl" >"$RESULTS/distribution.json"
jq -e '(.counts | keys) == ["api1","api2","api3"]' "$RESULTS/distribution.json" >/dev/null || fail 'Nginx did not serve reads from all three replicas'
passed 'Healthy direct replicas, Nginx health/docs and reads served by all three replicas'

step 'Read the live vhost, queue arguments and policies'
broker() { http -u "$RABBITMQ_USER:$RABBITMQ_PASSWORD" "$RABBIT/api/$1"; }
app_connections() {
  broker connections | jq '[.[] | {name:.client_properties.connection_name,vhost,state} |
    select(.name != null) | select((.name | startswith("shop-api ")) or (.name | startswith("shop-worker ")))]' \
    >"$RESULTS/connections.json" || return 1
  jq -e 'length == 6 and all(.[]; .state == "running") and
    ([.[] | select(.name | startswith("shop-api ")) | .name] | sort) == ["shop-api api1","shop-api api2","shop-api api3"] and
    ([.[] | select(.name | startswith("shop-worker "))] | length) == 3 and ([.[].vhost] | unique | length) == 1' \
    "$RESULTS/connections.json" >/dev/null
}
wait_for 60 'six application connections sharing one vhost' app_connections
VHOST=$(jq -r '.[0].vhost' "$RESULTS/connections.json")
# Pass the vhost through stdin: Git Bash rewrites a native executable's literal "/" argument as a Windows path.
ENCODED_VHOST=$(printf '%s' "$VHOST" | jq -Rr '@uri')
broker "policies/$ENCODED_VHOST" | jq '[.[] | {name,vhost,pattern,apply_to:."apply-to",priority,definition}]' >"$RESULTS/policies.json"
broker "operator-policies/$ENCODED_VHOST" | jq '[.[] | {name,vhost,pattern,apply_to:."apply-to",priority,definition}]' >"$RESULTS/operator-policies.json"
queue_snapshot() {
  broker "queues/$ENCODED_VHOST/$1" | jq '{name,vhost,type,durable,state,consumers,messages_ready,messages_unacknowledged,
    arguments,policy,operator_policy,effective_policy_definition:(.effective_policy_definition // {})}'
}
queue_empty() {
  local target=$1
  queue_snapshot "$EMAIL_QUEUE" >"$RESULTS/queue-$target.json" || return 1
  queue_snapshot "$DLQ" >"$RESULTS/dlq-$target.json" || return 1
  # Queue statistics can lag the /consumers endpoint. Require the initial queue sample
  # itself to report all three consumers inside the bounded readiness poll.
  if [[ $target == before ]]; then
    jq -e '.consumers == 3' "$RESULTS/queue-$target.json" >/dev/null || return 1
  fi
  jq -e '.messages_ready == 0 and .messages_unacknowledged == 0' "$RESULTS/queue-$target.json" >/dev/null &&
    jq -e '.messages_ready == 0 and .messages_unacknowledged == 0' "$RESULTS/dlq-$target.json" >/dev/null
}
consumers_ready() {
  broker "consumers/$ENCODED_VHOST" | jq --arg queue "$EMAIL_QUEUE" \
    '[.[] | select(.queue.name == $queue) | {queue:.queue.name,vhost:.queue.vhost,prefetch_count,ack_required,
      connection:.channel_details.connection_name,consumer_tag}]' >"$RESULTS/consumers.json" || return 1
  jq -e 'length == 3 and all(.[]; .prefetch_count == 1 and .ack_required == true)' "$RESULTS/consumers.json" >/dev/null
}
wait_for 60 'three email consumers with manual ACK and prefetch one' consumers_ready
wait_for 60 'three queue consumers and empty email queue/DLQ (last samples: queue-before.json, dlq-before.json)' queue_empty before
jq -e '.type == "quorum" and .durable == true and .arguments."x-delivery-limit" == 4 and
  .arguments."x-overflow" == "reject-publish" and .arguments."x-dead-letter-strategy" == "at-least-once" and
  .arguments."x-dead-letter-exchange" == "shop.dlx" and .arguments."x-dead-letter-routing-key" == "email.order-confirmation"' \
  "$RESULTS/queue-before.json" >/dev/null || fail 'Email queue type, durability or dead-letter arguments differ from the expected R5 topology; see queue-before.json'
jq '{messages:([.arguments."x-max-length",.effective_policy_definition."max-length"] | map(select(. != null)) |
    if length == 0 then null else min end),
  bytes:([.arguments."x-max-length-bytes",.effective_policy_definition."max-length-bytes"] | map(select(. != null)) |
    if length == 0 then null else min end)} |
  . + {classification:(if .messages == null and .bytes == null then "unbounded" else "bounded" end),
    note:"delivery-limit counts failed deliveries, not queue capacity; no demo capacity is applied"}' \
  "$RESULTS/queue-before.json" >"$RESULTS/queue-limits.json"
MAX_MESSAGES=$(jq -r '.messages // "unset"' "$RESULTS/queue-limits.json")
MAX_BYTES=$(jq -r '.bytes // "unset"' "$RESULTS/queue-limits.json")
jq -n --slurpfile connections "$RESULTS/connections.json" --slurpfile queue "$RESULTS/queue-before.json" --slurpfile limits "$RESULTS/queue-limits.json" \
  --slurpfile policies "$RESULTS/policies.json" --slurpfile operators "$RESULTS/operator-policies.json" \
  --slurpfile consumers "$RESULTS/consumers.json" \
  '{vhost:$connections[0][0].vhost,queue_before:$queue[0],limits:$limits[0],policies:$policies[0],operator_policies:$operators[0],consumers:$consumers[0]}' \
  >"$RESULTS/rabbitmq.json"
passed 'live vhost, effective queue capacity, policies and three consumers recorded'

step 'Follow one order through inventory, outbox and the email worker'
sql_shop() { dc exec -T postgres sh -c 'exec psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' sh "$@"; }
sql_inventory() { dc exec -T inventory-db sh -c 'exec psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' sh "$@"; }
STOCK_BEFORE=$(sql_inventory -v "product=$PRODUCT" <<'SQL'
SELECT available FROM stock_levels WHERE product_id = :'product'::uuid;
SQL
)
[[ $STOCK_BEFORE =~ ^[0-9]+$ && $STOCK_BEFORE -gt 0 ]] || fail 'Demo product has no available warehouse stock'
CUSTOMER="r601-$RUN_ID@shop.test"
credentials=$(jq -nc --arg email "$CUSTOMER" --arg password "$TEST_PASSWORD" '{email:$email,password:$password}')
http -o /dev/null -H 'Content-Type: application/json' -d "$credentials" "$API/api/v1/auth/register"
TOKEN=$(http -H 'Content-Type: application/json' -d "$credentials" "$API/api/v1/auth/login" | jq -er '.accessToken | select(type == "string" and length > 0)')
printf '%s\n' "$TOKEN" >>"$WORK/issued-tokens.jsonl"
unset credentials
ORDER_STARTED=$(date -u +%FT%TZ)
ORDER_CORRELATION=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
status=$(http -D "$WORK/order.headers" -o "$WORK/order.json" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
  -H "X-Correlation-ID: $ORDER_CORRELATION" -H 'Content-Type: application/json' \
  -d "{\"lines\":[{\"productId\":\"$PRODUCT\",\"quantity\":1}]}" "$API/api/v1/orders")
[[ $status == 201 ]] || fail "Order creation returned HTTP $status instead of 201"
ORDER=$(jq -er .id "$WORK/order.json")
[[ $ORDER =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || fail 'Order response has no valid ID'
ORDER_REPLICA=$(tr -d '\r' <"$WORK/order.headers" | awk 'tolower($1) == "x-instance:" {print $2}')
ORDER_CORRELATION_RESPONSE=$(tr -d '\r' <"$WORK/order.headers" | awk 'tolower($1) == "x-correlation-id:" {print $2}')
[[ $ORDER_CORRELATION_RESPONSE == "$ORDER_CORRELATION" ]] || fail 'Order response lost the caller correlation ID'
[[ $ORDER_REPLICA =~ ^api[123]$ ]] || fail 'Order response has no known X-Instance'
sql_inventory -v "order=$ORDER" -v "product=$PRODUCT" <<'SQL' >"$RESULTS/reservation.json"
SELECT json_build_object('order_id',r.order_id,'status',r.status,'updated_at',r.updated_at,
  'lines',(SELECT json_agg(json_build_object('product_id',product_id,'quantity',quantity))
    FROM reservation_lines WHERE order_id = r.order_id),
  'stock_available',(SELECT available FROM stock_levels WHERE product_id = :'product'::uuid))
FROM reservations r WHERE r.order_id = :'order'::uuid;
SQL
jq -e --arg order "$ORDER" --arg product "$PRODUCT" --argjson before "$STOCK_BEFORE" \
  '.order_id == $order and .status == "reserved" and .lines == [{product_id:$product,quantity:1}] and .stock_available == $before - 1' \
  "$RESULTS/reservation.json" >/dev/null || fail 'Warehouse reservation/stock does not match the successful order'
STOCK_AFTER=$(jq -r .stock_available "$RESULTS/reservation.json")
outbox_processed() {
  sql_shop -v "order=$ORDER" <<'SQL' >"$RESULTS/outbox.json" || return 1
SELECT coalesce(json_agg(json_build_object('message_id',o.id,'type',o.type,'occurred_at',o.occurred_at,
  'published_at',o.published_at,'attempts',o.attempts,'processed_at',p.processed_at,
  'order_saved',EXISTS(SELECT 1 FROM orders.orders WHERE id = :'order'::uuid))),'[]'::json)
FROM orders.outbox_messages o LEFT JOIN notifications.processed_messages p ON p.message_id = o.id
WHERE o.type = 'order.placed' AND o.payload->>'orderId' = :'order';
SQL
  jq -e 'length == 1 and .[0].order_saved == true and .[0].published_at != null and .[0].processed_at != null' \
    "$RESULTS/outbox.json" >/dev/null
}
wait_for 60 'published outbox row and matching processed-message record' outbox_processed
MESSAGE=$(jq -r '.[0].message_id' "$RESULTS/outbox.json")
mail_received() {
  http -G --data-urlencode "query=to:$CUSTOMER" "$MAILPIT/api/v1/search" >"$WORK/mail-search.json" || return 1
  jq -e --arg suffix "${ORDER: -8}" '.messages_count == 1 and .messages[0].Subject == ("We received your order " + $suffix)' \
    "$WORK/mail-search.json" >/dev/null || return 1
  jq '{count:.messages_count,messages:[.messages[] | {id:.ID,subject:.Subject,created:.Created}]}' \
    "$WORK/mail-search.json" >"$RESULTS/mailpit.json"
}
wait_for 60 'one matching order confirmation in Mailpit' mail_received
find_delivery_worker() {
  local id name line
  : >"$RESULTS/worker-delivery.jsonl"
  for id in $(dc ps -q worker); do
    line=$(docker logs --since "$ORDER_STARTED" "$id" 2>/dev/null | jq -Rc --arg order "$ORDER" \
      'fromjson? | select(.event == "EmailCompleted" and .order_id == $order and .outcome == "success")')
    if [[ -n $line ]]; then
      name=$(docker inspect -f '{{.Name}}' "$id")
      jq -nc --arg name "${name#/}" --arg line "$line" '{container:$name,log:$line}' >>"$RESULTS/worker-delivery.jsonl"
    fi
  done
  jq -s . "$RESULTS/worker-delivery.jsonl" >"$RESULTS/worker-delivery.json"
  jq -e 'length == 1' "$RESULTS/worker-delivery.json" >/dev/null
}
wait_for 60 'the worker success log for this order' find_delivery_worker
DELIVERY_WORKER=$(jq -r '.[0].container' "$RESULTS/worker-delivery.json")
dc logs --no-log-prefix --no-color inventory | jq -Rc --arg order "$ORDER" \
  'fromjson? | select(.order_id == $order and .method == "/inventory.v1.InventoryService/Reserve" and .code == "OK")' \
  >"$RESULTS/inventory-reserve.jsonl"
jq -se 'length >= 1' "$RESULTS/inventory-reserve.jsonl" >/dev/null || fail 'No successful warehouse Reserve log matches the order'
wait_for 60 'email queue drained and DLQ still empty' queue_empty after
jq --slurpfile after "$RESULTS/queue-after.json" --slurpfile dead "$RESULTS/dlq-after.json" \
  '. + {queue_after:$after[0],dlq_after:$dead[0]}' "$RESULTS/rabbitmq.json" >"$RESULTS/rabbitmq-final.json"
mv "$RESULTS/rabbitmq-final.json" "$RESULTS/rabbitmq.json"
jq -n --arg order "$ORDER" --arg replica "$ORDER_REPLICA" --arg created "$ORDER_STARTED" --arg correlation "$ORDER_CORRELATION" \
  --arg message "$MESSAGE" --argjson before "$STOCK_BEFORE" --slurpfile reservation "$RESULTS/reservation.json" \
  --slurpfile outbox "$RESULTS/outbox.json" --slurpfile mail "$RESULTS/mailpit.json" \
  --slurpfile worker "$RESULTS/worker-delivery.json" --slurpfile grpc "$RESULTS/inventory-reserve.jsonl" \
  '{order_id:$order,correlation_id:$correlation,http_status:201,api_replica:$replica,request_started_at:$created,message_id:$message,
    stock_before:$before,reservation:$reservation[0],outbox:$outbox[0],warehouse_events:$grpc,
    mailpit:$mail[0],worker_delivery:$worker[0]}' >"$RESULTS/order.json"
passed 'one HTTP order reserved stock, published its outbox event and reached the email worker and Mailpit'
passed 'email queue and DLQ empty after delivery'
if [[ $CORRELATION_PROOF == true ]]; then
  source "$ROOT/tests/proof/requirement-6/grpc-correlation-scenarios.sh"
fi
if [[ ${R6_OUTBOX_CORRELATION_PROOF:-false} == true ]]; then
  source "$ROOT/tests/proof/requirement-6/outbox-correlation-scenarios.sh"
fi
if [[ -n ${R6_ACCEPTANCE_PHASE:-} ]]; then
  source "$ROOT/tests/proof/requirement-6/acceptance-scenarios.sh"
elif [[ ${R6_ALERT_PROOF:-false} == true ]]; then
  source "$ROOT/tests/proof/requirement-6/alert-scenarios.sh"
fi
if [[ ${R6_PRIVACY_PROOF:-false} == true ]]; then
  source "$ROOT/tests/proof/requirement-6/log-privacy-scenarios.sh"
fi
STATUS=passed REASON="All ${PROOF_ID^^} baseline checks passed" STAGE=complete
