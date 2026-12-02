#!/usr/bin/env bash
# R6-10: one build, sequential isolated projects, real screenshots and a validated shareable acceptance package.
set +x
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
ROOT=$PWD
source tests/proof/requirement-6/python-runtime.sh
select_python
docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) jq() { command jq --binary "$@"; } ;; esac
native_path() { case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;; *) printf '%s\n' "$1" ;; esac; }
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
mkdir -p "${RESULTS_DIR:-$ROOT/artifacts/requirement-6/r6-10}/$RUN_ID"
RESULTS=$(cd "${RESULTS_DIR:-$ROOT/artifacts/requirement-6/r6-10}/$RUN_ID" && pwd -P)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/shop-r6-10-$RUN_ID.XXXXXX")
CHILD_PID=''
export PROOF_IMAGE_SET="$WORK/build-images.json" PROOF_KEEP_BUILD=true BASELINE_USE_HOST_PUBLISH=true
export BASELINE_NETWORK_SUBNET=${ACCEPTANCE_NETWORK_SUBNET:-172.30.63.0/24}
snapshot() {
  docker ps -a --filter label=com.docker.compose.project=shop --format '{{json .}}' |
    jq -s 'map({id:.ID,name:.Names,state:.State}) | sort_by(.id)'
}
finish() {
  local status=$?
  trap - EXIT INT TERM
  set +e
  if [[ -n $CHILD_PID ]] && kill -0 "$CHILD_PID" 2>/dev/null; then
    kill -TERM "$CHILD_PID"
    wait "$CHILD_PID"
    status=1
  fi
  if [[ -f $PROOF_IMAGE_SET ]]; then
    while IFS= read -r tag; do
      case "$tag" in shop-r6-10-main-"${RUN_ID,,}"-main-*) docker image rm "$tag" >>"$RESULTS/image-cleanup.txt" 2>&1 || status=1 ;; *) status=1 ;; esac
    done < <(jq -r '.images[].tag' "$PROOF_IMAGE_SET")
  fi
  snapshot >"$RESULTS/shop-after.json"
  cmp -s "$RESULTS/shop-before.json" "$RESULTS/shop-after.json" || status=1
  if [[ $status == 0 ]]; then
    "$PYTHON_BIN" tests/proof/requirement-6/acceptance-report.py package "$(native_path "$RESULTS")" || status=1
  fi
  if [[ $status != 0 ]]; then
    rm -f "$RESULTS/evidence.zip"
    printf '{"schema_version":1,"status":"failed","reason":"A phase, cleanup or acceptance check failed; inspect safe phase reports"}\n' >"$RESULTS/acceptance.json"
  fi
  rm -f "$PROOF_IMAGE_SET"
  rmdir "$WORK" 2>/dev/null || true
  printf '\nR6-10 result: %s\nEvidence: %s\n' "$status" "$RESULTS"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT TERM
for tool in docker git jq curl dotnet node npm; do type -P "$tool" >/dev/null || { printf '%s is required\n' "$tool" >&2; exit 1; }; done
docker info >/dev/null
node -e 'if (Number(process.versions.node.split(".")[0]) < 24) process.exit(1)'
snapshot >"$RESULTS/shop-before.json"
# Browser dependencies belong only to the proof; Chromium is cached outside tracked source.
npm ci --ignore-scripts --prefix tests/proof/requirement-6/browser >"$RESULTS/browser-install.txt" 2>&1
(cd tests/proof/requirement-6/browser && npx playwright install --no-shell chromium) >>"$RESULTS/browser-install.txt" 2>&1
for phase in main errors; do
  printf '\n== R6-10 %s: identical build, owned isolated project\n' "$phase"
  R6_ACCEPTANCE_PHASE=$phase R6_PRIVACY_PROOF=true R6_ALERT_PROOF=false \
    PROOF_RUN_ID="$RUN_ID-$phase" PROOF_RESULTS_PATH="$RESULTS/$phase" \
    bash tests/proof/requirement-6/baseline-checks.sh &
  CHILD_PID=$!
  if wait "$CHILD_PID"; then CHILD_PID=''; else phase_status=$?; CHILD_PID=''; exit "$phase_status"; fi
done
