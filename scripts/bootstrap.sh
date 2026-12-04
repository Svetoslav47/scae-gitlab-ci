#!/usr/bin/env bash
# Brings the whole setup up from nothing, or repairs it: safe to run any number of times.
#   1. creates .env with a random root password if it doesn't exist
#   2. starts GitLab and the Runner, and waits for GitLab
#   3. registers the Runner, unless a valid registration already exists
#   4. creates the demo project and pushes demo-project/, unless it already exists
#   5. waits for the demo pipeline and reports the result
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_tools

if [ ! -f .env ]; then
  log "Creating .env from .env.example with a random root password"
  password=$(openssl rand -base64 24 | tr -d '/+=')
  (umask 077; sed "s|^GITLAB_ROOT_PASSWORD=.*|GITLAB_ROOT_PASSWORD=$password|" .env.example > .env)
fi
load_env
[ -n "${GITLAB_ROOT_PASSWORD:-}" ] || die "GITLAB_ROOT_PASSWORD is empty in .env"

log "Starting containers"
docker compose up -d --wait --wait-timeout 900
wait_for_gitlab
ensure_admin_token

# --- Runner -------------------------------------------------------------------------------
runner_registered() {
  docker compose exec -T runner grep -q '^\[\[runners\]\]' /etc/gitlab-runner/config.toml 2>/dev/null
}

if runner_registered; then
  # Drops the registration if GitLab no longer knows this runner (e.g. GitLab data was reset).
  docker compose exec -T runner gitlab-runner verify --delete >/dev/null 2>&1 || true
fi

if runner_registered; then
  log "Runner already registered"
else
  log "Registering the Runner"
  runner_token=$(api POST /user/runners \
    --data runner_type=instance_type \
    --data description=docker-runner \
    --data run_untagged=true | jq -r .token)
  if ! out=$(docker compose exec -T runner gitlab-runner register --non-interactive \
      --url http://gitlab:"${GITLAB_HTTP_PORT:-8929}" \
      --clone-url http://gitlab:"${GITLAB_HTTP_PORT:-8929}" \
      --token "$runner_token" \
      --executor docker \
      --docker-image alpine:3 \
      --docker-network-mode scae-gitlab 2>&1); then
    printf '%s\n' "$out" >&2
    die "Runner registration failed"
  fi
fi

for _ in $(seq 1 24); do
  [ "$(online_runner_count)" -ge 1 ] && break
  sleep 5
done
[ "$(online_runner_count)" -ge 1 ] || die "the Runner did not come online; see 'docker compose logs runner'"
log "Runner online"

# --- Demo project -------------------------------------------------------------------------
if api GET "/projects/${DEMO_PROJECT//\//%2F}" >/dev/null 2>&1; then
  log "Demo project already exists"
else
  log "Creating $DEMO_PROJECT and pushing demo-project/"
  api POST /projects --data name=scae-demo --data visibility=private >/dev/null

  workdir=$(mktemp -d)
  trap 'rm -rf "$workdir"' EXIT
  cp -R demo-project/. "$workdir"
  git -C "$workdir" init -q -b main
  git -C "$workdir" add -A
  git -C "$workdir" -c user.name="Administrator" -c user.email="admin@example.com" \
    commit -q -m "Demo app with CI pipeline"
  # The token goes in through the environment, not the URL or argv, so it doesn't show up
  # in the process list or get saved in the remote's config.
  auth=$(printf 'oauth2:%s' "$(cat "$TOKEN_FILE")" | base64 | tr -d '\n')
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader \
    GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
    git -C "$workdir" push -q "$GITLAB_URL/$DEMO_PROJECT.git" main
fi

# --- Pipeline -----------------------------------------------------------------------------
pid=$(project_id)
pipeline=""
for _ in $(seq 1 24); do
  pipeline=$(api GET "/projects/$pid/pipelines?per_page=1" | jq -r '.[0].id // empty')
  [ -n "$pipeline" ] && break
  sleep 5
done
[ -n "$pipeline" ] || die "no pipeline was created for $DEMO_PROJECT"

log "Waiting for pipeline #$pipeline"
status=$(wait_for_pipeline "$pid" "$pipeline")
[ "$status" = success ] || die "pipeline #$pipeline finished with status: $status"

cat <<EOF

GitLab is ready.
  URL:       $GITLAB_URL
  Sign in:   root / GITLAB_ROOT_PASSWORD from .env
  Pipeline:  $GITLAB_URL/$DEMO_PROJECT/-/pipelines/$pipeline  ($status)

Check everything with:  make verify
EOF
