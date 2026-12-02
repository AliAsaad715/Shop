#!/usr/bin/env bash
# Build the checked-in support runtime using the host SDK/cache, as the API/worker proof builds do.
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
image=$1 publish=$2 results=$3
docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }
native_path() { case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;; *) printf '%s\n' "$1" ;; esac; }
mkdir -p "$publish" "$results"
(umask 022; dotnet publish deploy/observability/test-support/Shop.Observability.TestSupport.csproj -c Release \
  -o "$(native_path "$publish")" -p:UseAppHost=false -nologo -v q) >"$results/publish-support.txt" 2>&1
tr -d '\r' <deploy/observability/test-support/Dockerfile | awk '/^FROM .* AS runtime$/ {copy=1} copy' |
  sed 's|^COPY --from=build /app/publish \.$|COPY . .|' >"$results/support.runtime.Dockerfile"
docker build -q -t "$image" -f "$(native_path "$results/support.runtime.Dockerfile")" "$(native_path "$publish")" \
  >"$results/build-support.txt" 2>&1
