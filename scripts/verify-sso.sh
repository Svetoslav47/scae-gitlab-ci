#!/usr/bin/env bash
# Checks the optional SSO example end to end, the way a person would use it:
#   - Keycloak is up, over HTTPS from the local CA, reachable by the browser and by GitLab
#   - a user signs in to GitLab through Keycloak, and gets one GitLab account, linked to
#     their Keycloak user ID
#   - once disabled in Keycloak, they can't sign in to GitLab any more (a leaver)
# It uses a throwaway user with a random password, not alice (whom people may change or
# delete), and removes it from Keycloak and GitLab at the end. Exits non-zero if any check
# fails.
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
browser() { gcurl -s -c "$jar" -b "$jar" "$@"; }

# The throwaway user. Its password is in a temporary file, readable only by you.
test_user="sso-check-$(openssl rand -hex 3)"
password_file=$(mktemp)
openssl rand -base64 18 | tr -d '/+=\n' > "$password_file"
test_user_id=""

cleanup() {
  local gitlab_id
  rm -f "$jar" "$password_file"
  [ -z "$test_user_id" ] || kc_api DELETE "/users/$test_user_id" >/dev/null || true
  gitlab_id=$(api GET "/users?username=$test_user" 2>/dev/null | jq -r '.[0].id // empty' || true)
  [ -z "$gitlab_id" ] || api DELETE "/users/$gitlab_id?hard_delete=true" >/dev/null || true
}
trap cleanup EXIT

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

create_test_user() {
  kc_api POST /users "$(jq -nc --arg u "$test_user" --rawfile p "$password_file" '{
    username: $u, enabled: true, email: "\($u)@example.com", emailVerified: true,
    firstName: "SSO", lastName: "Check",
    credentials: [{type: "password", value: $p, temporary: false}]}')" >/dev/null &&
    test_user_id=$(kc_api GET "/users?username=$test_user&exact=true" | jq -r '.[0].id // empty') &&
    [ -n "$test_user_id" ]
}
set_test_user_enabled() { kc_api PUT "/users/$test_user_id" "{\"enabled\": $1}" >/dev/null; }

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
      --data username="$test_user" --data password=wrong)
  [ "$code" = 400 ] || [ "$code" = 401 ]
}
# Only Keycloak's HTTPS port is published, on loopback; health and metrics (9000) aren't.
only_https_published() {
  # shellcheck disable=SC2016 # a Go template, not shell
  [ "$(docker inspect "$(docker compose ps -q keycloak)" --format \
    '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}:{{.HostPort}}->{{$p}} {{end}}{{end}}')" \
    = "127.0.0.1:8443->8443/tcp " ]
}
# The realm's settings in Keycloak match sso/realm-scae.json (make up applies them).
password_policy_applied() {
  [ "$(kc_api GET "" | jq -r .passwordPolicy)" = "$(jq -r .passwordPolicy sso/realm-scae.json)" ]
}
# Keycloak's sign-in page uses the "scae" theme, and its background is served. (The page needs
# a PKCE challenge: the GitLab client requires one. Any valid value will do to show it.)
theme_applied() {
  local page css
  page=$(gcurl -sf "$ISSUER/protocol/openid-connect/auth?client_id=gitlab&response_type=code&scope=openid&code_challenge_method=S256&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&redirect_uri=$GITLAB_URL/users/auth/openid_connect/callback") || return 1
  css=$(grep -o '/resources/[^"]*/login/scae/css/scae\.css' <<<"$page" | head -n 1)
  [ -n "$css" ] &&
    [ "$(gcurl -sf -o /dev/null -w '%{content_type}' "$KEYCLOAK_URL${css%css/scae.css}img/background.svg")" = image/svg+xml ]
}
signs_in() { sign_in "$test_user" "$password_file"; }
# Exactly one GitLab account for the user, linked to their Keycloak user ID (not the name).
linked_once() {
  local users
  users=$(api GET "/users?username=$test_user")
  [ "$(jq length <<<"$users")" = 1 ] &&
    [ "$(jq -r '.[0].identities[] | select(.provider == "openid_connect") | .extern_uid' <<<"$users")" = "$test_user_id" ]
}
# Disabled: sign-in refused. Enabled again: sign-in works again. Each step must succeed, so
# this can't pass just because sign-in is broken.
disabled_refused() {
  set_test_user_enabled false || return 1
  if signs_in; then set_test_user_enabled true; return 1; fi
  set_test_user_enabled true && signs_in
}

echo "Keycloak"
check "Keycloak is healthy" keycloak_healthy
check "Browser reaches Keycloak at $KEYCLOAK_URL, trusting only the local CA" discovery_from_host
check "GitLab reaches Keycloak at the same address and trusts its certificate" discovery_from_gitlab
check "Only Keycloak's HTTPS port is published, on 127.0.0.1 (not health/metrics)" only_https_published
check "The GitLab client can't exchange a password for tokens (browser sign-in only)" password_grant_refused
check "Realm settings match sso/realm-scae.json (password policy: $(jq -r .passwordPolicy sso/realm-scae.json))" password_policy_applied
check "Keycloak's sign-in page uses the scae theme" theme_applied

echo
echo "Sign-in"
check "GitLab's sign-in page offers Keycloak" sign_in_button
create_test_user || die "could not create the test user $test_user in Keycloak"
check "$test_user (a new Keycloak user) signs in to GitLab through Keycloak" signs_in
check "Signing in again reuses the same account" signs_in
check "$test_user has one GitLab account, linked to their Keycloak user ID" linked_once
check "Disabled in Keycloak, $test_user can't sign in to GitLab; enabled again, they can" disabled_refused

echo
if [ "$failures" -eq 0 ]; then ok "All SSO checks passed"; else fail "$failures check(s) failed"; exit 1; fi
