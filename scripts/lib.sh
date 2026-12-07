# Shared helpers for the scripts in this folder. Source it; don't run it.
# shellcheck shell=bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$ROOT_DIR/.secrets"
CA_FILE="$SECRETS_DIR/tls/ca.crt"
TOKEN_FILE="$SECRETS_DIR/admin-token"
DEMO_PROJECT="root/scae-demo"
TOKEN_NAME="scae-automation"

cd "$ROOT_DIR"

if [ -t 1 ]; then
  C_OK=$'\e[32m' C_ERR=$'\e[31m' C_DIM=$'\e[2m' C_OFF=$'\e[0m'
else
  C_OK='' C_ERR='' C_DIM='' C_OFF=''
fi

log()  { printf '%s==>%s %s\n' "$C_DIM" "$C_OFF" "$*"; }
ok()   { printf '%sPASS%s %s\n' "$C_OK" "$C_OFF" "$*"; }
fail() { printf '%sFAIL%s %s\n' "$C_ERR" "$C_OFF" "$*" >&2; }
die()  { fail "$*"; exit 1; }

# Runs a command without its output, unless it fails: then shows the end of it and stops.
quiet() {
  local out
  if ! out=$("$@" 2>&1); then
    printf '%s\n' "$out" | tail -n 20 >&2
    die "failed: $*"
  fi
}

require_tools() {
  local missing=()
  for t in docker curl git jq openssl ssh ssh-keygen; do command -v "$t" >/dev/null || missing+=("$t"); done
  docker compose version >/dev/null 2>&1 || missing+=("docker-compose-plugin")
  [ ${#missing[@]} -eq 0 ] || die "missing tools: ${missing[*]} (see README, Requirements)"
}

load_env() {
  [ -f .env ] || die ".env not found; run 'make up' or copy .env.example to .env"
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
  GITLAB_URL="https://${GITLAB_HOST:-localhost}:${GITLAB_HTTP_PORT:-8929}"
  API="$GITLAB_URL/api/v4"
}

# The optional SSO example (Keycloak) is on when .env adds compose.sso.yaml to COMPOSE_FILE,
# which `make sso` does. Every `docker compose` command then includes it.
sso_enabled() { [[ ":${COMPOSE_FILE:-}:" == *:compose.sso.yaml:* ]]; }
# shellcheck disable=SC2034 # used by the scripts that source this file
KEYCLOAK_URL="https://keycloak.localhost:8443"
# shellcheck disable=SC2034
KEYCLOAK_REALM="scae"

# curl against GitLab, trusting only the local CA (never --insecure).
gcurl() { curl --cacert "$CA_FILE" "$@"; }

# Keycloak's admin API, as its admin, for the SSO example. The password goes to curl through
# stdin and the token through a pipe, so neither appears in curl's arguments.
kc_token() {
  printf '%s' "$(<"$SECRETS_DIR/sso/keycloak-admin-password")" |
    gcurl -sf "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
      --data grant_type=password --data client_id=admin-cli --data username=admin \
      --data-urlencode password@- | jq -r .access_token
}
# kc_api METHOD PATH [JSON]  -> prints the response body; fails on HTTP errors.
# PATH is inside the realm. Retries while Keycloak finishes starting (connection refused,
# 5xx, or no token yet), like api() does for GitLab.
kc_api() {
  local method=$1 path=$2 json=${3:-} out code token data=()
  [ -z "$json" ] || data=(-H 'Content-Type: application/json' --data-binary "$json")
  for _ in 1 2 3 4 5 6; do
    token=$(kc_token 2>/dev/null || true)
    if [ -n "$token" ] && [ "$token" != null ]; then
      out=$(gcurl -sS -X "$method" -H @<(printf 'Authorization: Bearer %s\n' "$token") \
        -w $'\n%{http_code}' "$KEYCLOAK_URL/admin/realms/$KEYCLOAK_REALM$path" \
        ${data[@]+"${data[@]}"}) || true
      code=${out##*$'\n'}
      case $code in
        2??) printf '%s' "${out%$'\n'*}"; return 0 ;;
        5??|000) ;;
        *) fail "Keycloak $method $path -> HTTP $code: ${out%$'\n'*}"; return 1 ;;
      esac
    fi
    sleep 5
  done
  fail "Keycloak $method $path -> no answer after retries"; return 1
}

# The admin token as a header, for `curl -H @<(token_header)`. curl reads it from a pipe, so
# the token never appears in curl's arguments, which any local user can see with `ps`.
token_header() { printf 'PRIVATE-TOKEN: %s\n' "$(<"$TOKEN_FILE")"; }

# An image pinned in compose.yaml, e.g. `pinned_image gitlab-ce`.
pinned_image() { docker compose config --images 2>/dev/null | grep -m1 "/$1:"; }

# Waits until GitLab serves its sign-in page from the host. The container's own health
# check turns green a little before the web app answers, so this is the real readiness signal.
wait_for_gitlab() {
  local timeout=${1:-600} waited=0
  gcurl -sf -o /dev/null "$GITLAB_URL/users/sign_in" && return 0
  log "Waiting for GitLab at $GITLAB_URL (the first start takes a few minutes)"
  until gcurl -sf -o /dev/null "$GITLAB_URL/users/sign_in"; do
    sleep 5; waited=$((waited + 5))
    [ "$waited" -lt "$timeout" ] || die "GitLab not ready after ${timeout}s; see 'docker compose logs gitlab'"
  done
}

# api METHOD PATH [curl args...]  -> prints the response body; fails on HTTP errors.
# Retries briefly on 502/503, which GitLab returns for a moment after restarts.
api() {
  local method=$1 path=$2; shift 2
  local out code
  for _ in 1 2 3 4 5 6; do
    out=$(gcurl -sS -X "$method" -H @<(token_header) \
      -w $'\n%{http_code}' "$API$path" "$@") || true
    code=${out##*$'\n'}
    case $code in
      2??) printf '%s' "${out%$'\n'*}"; return 0 ;;
      502|503|000) sleep 5 ;;
      *) fail "$method $path -> HTTP $code: ${out%$'\n'*}"; return 1 ;;
    esac
  done
  fail "$method $path -> HTTP $code after retries"; return 1
}

# Makes sure .secrets/admin-token holds a working admin API token. Reuses the stored one
# while it is valid; otherwise mints a new 7-day token with `gitlab-rails runner`
# (needs no password or UI) and revokes the previous ones with the same name.
ensure_admin_token() {
  if [ -s "$TOKEN_FILE" ] &&
     gcurl -sf -o /dev/null -H @<(token_header) "$API/user"; then
    return 0
  fi
  log "Creating an admin API token (stored in .secrets/admin-token, valid 7 days)"
  local token
  token=$(docker compose exec -T gitlab gitlab-rails runner "
    user = User.find_by_username!('root')
    user.personal_access_tokens.active.where(name: '$TOKEN_NAME').each(&:revoke!)
    t = user.personal_access_tokens.create!(name: '$TOKEN_NAME', scopes: [:api], expires_at: 7.days.from_now)
    puts t.token
  " 2>/dev/null | tail -n 1)
  [[ $token == glpat-* ]] || die "could not create an admin token"
  (umask 077; mkdir -p "$SECRETS_DIR"; printf '%s\n' "$token" > "$TOKEN_FILE")
}

project_id() {
  api GET "/projects/${DEMO_PROJECT//\//%2F}" | jq -r .id
}

# wait_for_pipeline PROJECT_ID PIPELINE_ID -> prints the final status
wait_for_pipeline() {
  local pid=$1 id=$2 status waited=0
  while :; do
    status=$(api GET "/projects/$pid/pipelines/$id" | jq -r .status)
    case $status in success|failed|canceled|skipped) break ;; esac
    sleep 5; waited=$((waited + 5))
    [ "$waited" -lt 600 ] || { status="timeout"; break; }
  done
  printf '%s' "$status"
}

# Live check: the Runner contacts GitLab right now, with its current URL, CA and token.
# (GitLab's "online" badge only says the runner checked in within the last two hours.)
runner_verified() {
  docker compose exec -T runner gitlab-runner verify 2>&1 | grep -q 'is valid'
}

# What has to survive a restart, or a backup and restore. Prints one JSON object.
#   snapshot PROJECT_ID
# shellcheck disable=SC2034 # used by the scripts that source this file
SNAPSHOT_KEYS="users project commit pipelines runners artifact ssh_host_key"
snapshot() {
  local pid=$1
  jq -n \
    --argjson users     "$(api GET '/users?per_page=100' | jq '[.[].username] | sort')" \
    --argjson project   "$(api GET "/projects/$pid" | jq '{id, path_with_namespace}')" \
    --argjson commit    "$(api GET "/projects/$pid/repository/commits/main" | jq .id)" \
    --argjson pipelines "$(api GET "/projects/$pid/pipelines?per_page=100" | jq '[.[] | {id, status}]')" \
    --argjson runners   "$(api GET '/runners/all' | jq '[.[].id] | sort')" \
    --arg artifact      "$(api GET "/projects/$pid/jobs/artifacts/main/raw/dist/report.txt?job=build" | openssl dgst -sha256 | awk '{print substr($NF, 1, 16)}')" \
    --arg ssh_host_key  "$(docker compose exec -T gitlab cat /etc/gitlab/ssh_host_ed25519_key.pub | cut -d' ' -f2 | cut -c1-24)" \
    '{users: $users, project: $project, commit: $commit, pipelines: $pipelines, runners: $runners,
      artifact: $artifact, ssh_host_key: $ssh_host_key}'
}

online_runner_count() {
  api GET "/runners/all?status=online" | jq length
}
