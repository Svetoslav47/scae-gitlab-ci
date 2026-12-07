#!/usr/bin/env bash
# Checks the optional SSO example end to end, the way a person would use it:
#   - Keycloak is up, over HTTPS from the local CA, reachable by the browser and by GitLab
#   - alice signs in to GitLab through Keycloak, and gets one GitLab account, linked to her
#     Keycloak user ID
#   - once alice is disabled in Keycloak, she can't sign in to GitLab any more (a leaver)
# alice is enabled again at the end. Exits non-zero if any check fails.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_tools
load_env
sso_enabled || die "The SSO example is off; turn it on with 'make sso'"
ensure_admin_token

SSO_DIR="$SECRETS_DIR/sso"
ISSUER="$KEYCLOAK_URL/realms/$KEYCLOAK_REALM"

failures=0
check() { # check "description" command...
  local desc=$1; shift
  if "$@"; then ok "$desc"; else fail "$desc"; failures=$((failures + 1)); fi
}

# curl for the sign-in flow: trusts only the local CA, keeps cookies in a jar, and doesn't
# follow redirects, so each step can be checked.
jar=$(mktemp)
trap 'rm -f "$jar"' EXIT
browser() { gcurl -s -c "$jar" -b "$jar" "$@"; }

# Signs in to GitLab as USER through Keycloak, as a browser would. Succeeds only if GitLab
# ends up with a session for that user.
#   sign_in USER PASSWORD_FILE
sign_in() {
  local user=$1 password_file=$2 csrf login form action callback
  : > "$jar"
  # 1. GitLab's sign-in page; the "Keycloak" button is a form protected by a CSRF token.
  csrf=$(browser "$GITLAB_URL/users/sign_in" |
    sed -n 's/.*<meta name="csrf-token" content="\([^"]*\)".*/\1/p' | head -n 1)
  [ -n "$csrf" ] || return 1
  # 2. Pressing it sends the browser to Keycloak.
  login=$(browser -o /dev/null -w '%{redirect_url}' \
    --data-urlencode "authenticity_token=$csrf" "$GITLAB_URL/users/auth/openid_connect")
  [[ $login == "$ISSUER/protocol/openid-connect/auth?"* ]] || return 1
  # 3. Keycloak's login form, then the username and password (read from the file through
  #    stdin, so the password never appears in curl's arguments).
  form=$(browser "$login")
  action=$(grep -o 'action="[^"]*login-actions/authenticate[^"]*"' <<<"$form" | head -n 1 |
    sed 's/^action="//; s/"$//; s/&amp;/\&/g')
  [ -n "$action" ] || return 1
  callback=$(printf '%s' "$(<"$password_file")" | browser -o /dev/null -w '%{redirect_url}' \
    --data-urlencode "username=$user" --data-urlencode password@- "$action")
  # 4. Keycloak sends the browser back to GitLab with a one-time code, which GitLab redeems
  #    with Keycloak directly. A disabled user never gets this far.
  [[ $callback == "$GITLAB_URL/users/auth/openid_connect/callback?"* ]] || return 1
  browser -o /dev/null "$callback"
  # 5. GitLab now knows who this browser is.
  [ "$(browser "$API/user" | jq -r .username)" = "$user" ]
}

# Keycloak's admin API, as its admin. The password goes to curl through stdin.
kc_token() {
  printf '%s' "$(<"$SSO_DIR/keycloak-admin-password")" |
    gcurl -sf "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
      --data grant_type=password --data client_id=admin-cli --data username=admin \
      --data-urlencode password@- | jq -r .access_token
}
kc_api() { # kc_api METHOD PATH [curl args...]
  local method=$1 path=$2; shift 2
  gcurl -sf -X "$method" -H @<(printf 'Authorization: Bearer %s\n' "$(kc_token)") \
    "$KEYCLOAK_URL/admin/realms/$KEYCLOAK_REALM$path" "$@"
}
alice_id() { kc_api GET '/users?username=alice&exact=true' | jq -r '.[0].id'; }
set_alice_enabled() {
  kc_api PUT "/users/$(alice_id)" -H 'Content-Type: application/json' \
    --data "{\"enabled\": $1}" >/dev/null
}

# --- Checks --------------------------------------------------------------------------------
keycloak_healthy() {
  [ "$(docker inspect --format '{{.State.Health.Status}}' "$(docker compose ps -q keycloak)")" = healthy ]
}
# The browser's view: the issuer is the address in compose.sso.yaml, served with a
# certificate from the local CA (no --insecure anywhere).
discovery_from_host() {
  [ "$(gcurl -sf "$ISSUER/.well-known/openid-configuration" | jq -r .issuer)" = "$ISSUER" ]
}
# GitLab's view, with GitLab's own Ruby, as GitLab does it: the same address resolves to the
# Keycloak container, and GitLab's trust store (with the local CA from trusted-certs) accepts
# its certificate. (Not curl: curl answers every *.localhost name with loopback itself.)
discovery_from_gitlab() {
  docker compose exec -T gitlab /opt/gitlab/embedded/bin/ruby -rnet/http -rjson -e \
    'puts JSON.parse(Net::HTTP.get(URI(ARGV[0])))["issuer"]' \
    "$ISSUER/.well-known/openid-configuration" | grep -qxF "$ISSUER"
}
sign_in_button() { gcurl -sf "$GITLAB_URL/users/sign_in" | grep -q 'users/auth/openid_connect'; }
# Sign-in happens only in the browser: the GitLab client can't trade a password for tokens.
password_grant_refused() {
  local code
  code=$(printf '%s' "$(<"$SSO_DIR/oidc-client-secret")" |
    gcurl -s -o /dev/null -w '%{http_code}' "$ISSUER/protocol/openid-connect/token" \
      --data grant_type=password --data client_id=gitlab --data-urlencode client_secret@- \
      --data username=alice --data password=wrong)
  [ "$code" = 400 ] || [ "$code" = 401 ]
}
# Only Keycloak's HTTPS port is published, on loopback; health and metrics (9000) aren't.
only_https_published() {
  # shellcheck disable=SC2016 # a Go template, not shell
  [ "$(docker inspect "$(docker compose ps -q keycloak)" --format \
    '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}:{{.HostPort}}->{{$p}} {{end}}{{end}}')" \
    = "127.0.0.1:8443->8443/tcp " ]
}
alice_signs_in() { sign_in alice "$SSO_DIR/demo-password"; }
# Exactly one GitLab account for alice, linked to her Keycloak user ID (not her username).
alice_linked_once() {
  local users
  users=$(api GET '/users?username=alice')
  [ "$(jq length <<<"$users")" = 1 ] &&
    [ "$(jq -r '.[0].identities[] | select(.provider == "openid_connect") | .extern_uid' <<<"$users")" = "$(alice_id)" ]
}
disabled_alice_refused() {
  local rc=0
  set_alice_enabled false
  sign_in alice "$SSO_DIR/demo-password" || rc=$?
  set_alice_enabled true
  [ "$rc" -ne 0 ]
}

echo "Keycloak"
check "Keycloak is healthy" keycloak_healthy
check "Browser reaches Keycloak at $KEYCLOAK_URL, trusting only the local CA" discovery_from_host
check "GitLab reaches Keycloak at the same address and trusts its certificate" discovery_from_gitlab
check "Only Keycloak's HTTPS port is published, on 127.0.0.1 (not health/metrics)" only_https_published
check "The GitLab client can't exchange a password for tokens (browser sign-in only)" password_grant_refused

echo
echo "Sign-in"
check "GitLab's sign-in page offers Keycloak" sign_in_button
check "alice signs in to GitLab through Keycloak" alice_signs_in
check "Signing in again reuses the same account" alice_signs_in
check "alice has one GitLab account, linked to her Keycloak user ID" alice_linked_once
check "alice disabled in Keycloak can't sign in to GitLab (then enabled again)" disabled_alice_refused

echo
if [ "$failures" -eq 0 ]; then ok "All SSO checks passed"; else fail "$failures check(s) failed"; exit 1; fi
