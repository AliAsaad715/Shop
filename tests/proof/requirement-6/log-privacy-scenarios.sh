# Sourced by baseline-checks.sh; never run against an existing/shared deployment.
step 'R6-09 exercise success, validation, authentication and exception paths through Nginx'
touch "$WORK/issued-tokens.jsonl"
jq -n --arg password "$TEST_PASSWORD" --arg token "$PRIVACY_TOKEN" --arg cookie "$PRIVACY_COOKIE" \
  --arg jwt "$TOKEN" --arg signing "$JWT_SIGNING_KEY" --arg storage "$S3_SECRET_KEY" \
  --arg grafana "${GRAFANA_ADMIN_PASSWORD:-}" --rawfile issued "$WORK/issued-tokens.jsonl" \
  '({password:$password,token:$token,cookie:$cookie,issued_jwt:$jwt,signing_key:$signing,storage_key:$storage}
    + (if ($grafana | length) >= 12 then {grafana_password:$grafana} else {} end)
    + ($issued | split("\n") | map(select(length > 0)) | to_entries |
       map({key:("issued_jwt_" + (.key | tostring)),value:.value}) | from_entries))' >"$WORK/privacy-secrets.json"
: >"$RESULTS/privacy-cases.jsonl"
privacy_request() {
  local name=$1 expected=$2 path=$3 body=$4 authorization=$5 method=${6:-POST} cid status
  cid=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  # curl --fail would hide the expected 4xx/5xx body/status. Transport errors still fail the proof.
  status=$(curl --silent --show-error --connect-timeout 3 --max-time 20 \
    -D "$(native_path "$WORK/privacy.headers")" -o "$(native_path "$WORK/privacy-response.json")" -w '%{http_code}' \
    -H "X-Correlation-ID: $cid" -H "Authorization: Bearer $authorization" \
    -H "Cookie: session=$PRIVACY_COOKIE" -H "X-Unknown-Secret: $PRIVACY_TOKEN" \
    -H 'Content-Type: application/json' -X "$method" --data "$body" \
    "$API$path?password=$TEST_PASSWORD&token=$PRIVACY_TOKEN&access_token=$PRIVACY_TOKEN&access_token=$PRIVACY_TOKEN&unknown=$PRIVACY_COOKIE")
  [[ $status =~ ^($expected)$ ]] || fail "Privacy case $name returned HTTP $status instead of $expected"
  if [[ $name != proxy_failure ]]; then
    [[ $(tr -d '\r' <"$WORK/privacy.headers" | awk 'tolower($1) == "x-correlation-id:" {print $2}') == "$cid" ]] || fail 'Privacy response lost correlation ID'
  fi
  # This is an HTTP route, not a host filename: native jq.exe must not receive MSYS's C:/.../api conversion.
  MSYS_NO_PATHCONV=1 jq -nc --arg name "$name" --arg path "$path" --arg method "$method" --arg cid "$cid" --arg at "$(date -u +%FT%TZ)" --argjson status "$status" \
    '{name:$name,method:$method,route:$path,correlation_id:$cid,status:$status,timestamp:$at}' >>"$RESULTS/privacy-cases.jsonl"
}
login_body=$(jq -nc --arg email "$CUSTOMER" --arg password "$TEST_PASSWORD" '{email:$email,password:$password}')
privacy_request success 200 /api/v1/auth/login "$login_body" "$PRIVACY_TOKEN"
# A successful login issues another sensitive JWT. Scan it too, without retaining its response as an artifact.
jq --arg jwt "$(jq -er .accessToken "$WORK/privacy-response.json")" '. + {login_jwt:$jwt}' \
  "$WORK/privacy-secrets.json" >"$WORK/privacy-secrets-next.json"
mv "$WORK/privacy-secrets-next.json" "$WORK/privacy-secrets.json"
validation_body=$(jq -nc --arg password "$TEST_PASSWORD" '{email:"invalid",password:$password}')
privacy_request validation_failure 422 /api/v1/auth/register "$validation_body" "$PRIVACY_TOKEN"
order_body=$(jq -nc --arg product "$PRODUCT" --arg password "$TEST_PASSWORD" --arg token "$PRIVACY_TOKEN" \
  '{lines:[{productId:$product,quantity:1}],password:$password,token:$token}')
privacy_request authentication_failure 401 /api/v1/orders "$order_body" "$PRIVACY_TOKEN"

# A trigger in this run's private database exercises the real exception handler, not a production test endpoint.
# Its message is deliberately constant: PostgreSQL owns separate diagnostics and must never receive our canaries.
sql_shop <<'SQL'
CREATE FUNCTION orders.r609_fail_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'Controlled R6-09 persistence failure'; END; $$;
CREATE TRIGGER r609_fail_insert BEFORE INSERT ON orders.orders FOR EACH ROW EXECUTE FUNCTION orders.r609_fail_insert();
SQL
privacy_request exception_failure 500 /api/v1/orders "$order_body" "$TOKEN"
jq -e '.code == "common.internal_error"' "$WORK/privacy-response.json" >/dev/null || fail 'Exception was not mapped to the safe public error'
sql_shop <<'SQL'
DROP TRIGGER r609_fail_insert ON orders.orders;
DROP FUNCTION orders.r609_fail_insert();
SQL
privacy_request recovered_success 201 /api/v1/orders "$order_body" "$TOKEN"
unset login_body validation_body order_body
# Exercise a proxy-generated failure too: ordinary Nginx error text would contain our raw query.
# Stop/start the same owned containers so all their earlier stdout/stderr is retained.
mapfile -t privacy_api_ids < <(dc ps -q api1 api2 api3)
dc stop api1 api2 api3 >"$RESULTS/privacy-api-stop.txt" 2>&1
# A stopped address may refuse immediately (502) or time out (504), depending on the Docker network.
privacy_request proxy_failure '502|504' /health '' "$PRIVACY_TOKEN" GET
docker start "${privacy_api_ids[@]}" >"$RESULTS/privacy-api-start.txt"
privacy_recovered() { [[ $(http "$API/health") == Healthy ]]; }
wait_for 60 'API ingress healthy again after the proxy failure' privacy_recovered
jq -s . "$RESULTS/privacy-cases.jsonl" >"$RESULTS/privacy-cases.json"
passed 'six privacy cases returned their exact expected statuses; raw logs will be scanned before redaction'
