#!/usr/bin/env bash
# Brings the whole setup up from nothing, or repairs it: safe to run any number of times.
#   1. creates .env with a random root password if it doesn't exist
#   2. starts GitLab and the Runner, and waits for GitLab
#   3. registers the Runner, unless a valid registration already exists
#   4. creates the demo project if needed, and pushes demo-project/ when it has changed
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

# GitLab reads config/gitlab.rb only when it starts, and editing the file doesn't restart
# the container. While applying the file, GitLab records its fingerprint (see
# GITLAB_OMNIBUS_CONFIG in compose.yaml); if the file has changed since, restart to apply it.
current=$(docker compose exec -T gitlab sha256sum /omnibus_config.rb | cut -d' ' -f1)
applied=$(docker compose exec -T gitlab cat /etc/gitlab/applied-config.sha256 2>/dev/null || true)
if [ "$applied" != "$current" ]; then
  log "config/gitlab.rb changed since GitLab started; restarting GitLab to apply it"
  docker compose restart gitlab >/dev/null
  docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
  wait_for_gitlab
fi

ensure_admin_token

# --- Runner -------------------------------------------------------------------------------
# Every setting of the registered runner. config.toml is written by `register` and holds the
# runner's token, so it isn't kept in git; instead, a fingerprint of these settings is stored
# next to it, and a change in .env or here leads to a fresh registration.
runner_settings=(
  --url "http://gitlab:${GITLAB_HTTP_PORT:-8929}"
  --clone-url "http://gitlab:${GITLAB_HTTP_PORT:-8929}"
  --executor docker
  --docker-image alpine:3
  --docker-network-mode scae-gitlab
  # Each job container gets a hard memory cap and no swap beyond it, plus a CPU cap,
  # so one job can't starve GitLab or the other services on the host.
  --docker-memory "${JOB_MEMORY_LIMIT:-1g}"
  --docker-memory-swap "${JOB_MEMORY_LIMIT:-1g}"
  --docker-cpus "${JOB_CPUS:-1.5}"
)
settings_file=/etc/gitlab-runner/scae-settings.sha256
wanted=$(printf '%s\n' "${runner_settings[@]}" | docker compose exec -T runner sha256sum | cut -d' ' -f1)

runner_registered() {
  docker compose exec -T runner grep -q '^\[\[runners\]\]' /etc/gitlab-runner/config.toml 2>/dev/null
}

if runner_registered; then
  # Drops the registration if GitLab no longer knows this runner (e.g. GitLab data was reset).
  docker compose exec -T runner gitlab-runner verify --delete >/dev/null 2>&1 || true
fi

if runner_registered &&
   [ "$(docker compose exec -T runner cat "$settings_file" 2>/dev/null)" != "$wanted" ]; then
  log "Runner settings changed; registering it again"
  # Also removes the old runner from GitLab, using its token.
  docker compose exec -T runner gitlab-runner unregister --all-runners >/dev/null 2>&1
fi

if runner_registered; then
  log "Runner already registered with the current settings"
else
  log "Registering the Runner"
  runner_token=$(api POST /user/runners \
    --data runner_type=instance_type \
    --data description=docker-runner \
    --data run_untagged=true | jq -r .token)
  if ! out=$(docker compose exec -T runner gitlab-runner register --non-interactive \
      --token "$runner_token" "${runner_settings[@]}" 2>&1); then
    printf '%s\n' "$out" >&2
    die "Runner registration failed"
  fi
  printf '%s\n' "$wanted" | docker compose exec -T runner sh -c "cat > $settings_file"
fi

# How many jobs may run at the same time. A top-level setting, outside any registration,
# so it's set directly; the Runner reloads config.toml on change.
docker compose exec -T runner sed -i \
  "s/^concurrent = .*/concurrent = ${RUNNER_CONCURRENT:-2}/" /etc/gitlab-runner/config.toml

for _ in $(seq 1 24); do
  [ "$(online_runner_count)" -ge 1 ] && break
  sleep 5
done
[ "$(online_runner_count)" -ge 1 ] || die "the Runner did not come online; see 'docker compose logs runner'"
log "Runner online"

# --- Demo project -------------------------------------------------------------------------
if ! api GET "/projects/${DEMO_PROJECT//\//%2F}" >/dev/null 2>&1; then
  log "Creating $DEMO_PROJECT"
  api POST /projects --data name=scae-demo --data visibility=private >/dev/null
fi

# Keeps the project in sync with demo-project/: if the files differ from main in GitLab,
# a new commit is pushed on top (which starts a pipeline). Otherwise nothing is pushed.
# The token goes to git through the environment, not the URL or argv, so it doesn't show
# up in the process list or get saved in a remote's config.
auth=$(printf 'oauth2:%s' "$(cat "$TOKEN_FILE")" | base64 | tr -d '\n')
git_auth() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader \
    GIT_CONFIG_VALUE_0="Authorization: Basic $auth" git -C "$workdir" "$@"
}
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
git -C "$workdir" init -q -b main
cp -R demo-project/. "$workdir"
git -C "$workdir" add -A
tree=$(git -C "$workdir" write-tree)

parent=()
if git_auth fetch -q "$GITLAB_URL/$DEMO_PROJECT.git" main 2>/dev/null; then
  parent=(-p FETCH_HEAD)
fi

pushed_sha=""
if [ ${#parent[@]} -gt 0 ] && [ "$(git -C "$workdir" rev-parse 'FETCH_HEAD^{tree}')" = "$tree" ]; then
  log "Demo project is up to date with demo-project/"
else
  log "Pushing demo-project/ to $DEMO_PROJECT"
  pushed_sha=$(GIT_AUTHOR_NAME=Administrator GIT_AUTHOR_EMAIL=admin@example.com \
    GIT_COMMITTER_NAME=Administrator GIT_COMMITTER_EMAIL=admin@example.com \
    git -C "$workdir" commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "Sync demo-project/ from the setup repository")
  git_auth push -q "$GITLAB_URL/$DEMO_PROJECT.git" "$pushed_sha:refs/heads/main"
fi

# --- Pipeline -----------------------------------------------------------------------------
# After a push, wait for the pipeline of that commit; otherwise check the latest one.
pid=$(project_id)
filter="per_page=1${pushed_sha:+&sha=$pushed_sha}"
pipeline=""
for _ in $(seq 1 24); do
  pipeline=$(api GET "/projects/$pid/pipelines?$filter" | jq -r '.[0].id // empty')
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
