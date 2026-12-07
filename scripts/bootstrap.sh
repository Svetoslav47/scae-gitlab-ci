#!/usr/bin/env bash
# Brings the whole setup up from nothing, or repairs it: safe to run any number of times.
# Each step is described in the README, "What `make up` does".
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_tools

# .env holds per-machine settings. A setting added to .env.example later (after a git pull)
# is added to an existing .env with its default; settings no longer used are pointed out.
if [ ! -f .env ]; then
  log "Creating .env from .env.example"
  cp .env.example .env
fi
env_keys() { sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' "$1"; }
while read -r key; do
  if ! grep -q "^$key=" .env; then
    log "Adding the new setting $key to .env with its default"
    [ -z "$(tail -c 1 .env)" ] || echo >> .env   # .env may not end with a newline
    grep "^$key=" .env.example >> .env
  fi
done < <(env_keys .env.example)
while read -r key; do
  grep -q "^$key=" .env.example || log "Note: $key in .env is no longer used; you can remove it"
done < <(env_keys .env)
load_env

# The root password lives in .secrets/root-password (mode 600, git-ignored) and reaches
# GitLab as a Compose secret. It's used only when GitLab creates its database.
(umask 077; mkdir -p "$SECRETS_DIR")
if [ ! -s "$SECRETS_DIR/root-password" ]; then
  log "Generating a root password in .secrets/root-password"
  (umask 077; openssl rand -base64 24 | tr -d '/+=' > "$SECRETS_DIR/root-password")
fi

# With the SSO example on (make sso): Keycloak's admin password, the demo user's password and
# the client secret GitLab and Keycloak share. Keycloak runs as its own user (1000), which
# can't read files that only you can read, so these are readable by all; .secrets/ itself is
# readable only by you, so on this machine they stay private all the same.
if sso_enabled; then
  (umask 077; mkdir -p "$SECRETS_DIR/sso")
  for f in oidc-client-secret keycloak-admin-password demo-password; do
    if [ ! -s "$SECRETS_DIR/sso/$f" ]; then
      log "Generating .secrets/sso/$f"
      (umask 022; openssl rand -base64 24 | tr -d '/+=' > "$SECRETS_DIR/sso/$f")
    fi
  done
fi

# HTTPS certificate from the local CA (see scripts/tls.sh). A renewed certificate is a new
# file, which the running containers don't see, so they are re-created to pick it up.
# (Assigned first: a failure inside `[ -n "$(...)" ]` wouldn't stop the script.)
recreate=()
tls_result=$(scripts/tls.sh)
if [ -n "$tls_result" ]; then
  log "Created a new HTTPS certificate in .secrets/tls/"
  recreate=(--force-recreate)
fi
if grep -q new-ca <<<"$tls_result"; then
  log "The local CA was replaced (GITLAB_HOST changed, or the CA was about to expire). If you"
  log "trusted the old one, remove it and trust .secrets/tls/ca.crt (README, HTTPS in the browser)."
fi

log "Starting containers"
docker compose up -d ${recreate[@]+"${recreate[@]}"} --wait --wait-timeout 900
wait_for_gitlab

# GitLab reads config/*.rb only when it starts, and editing them doesn't restart
# the container. While applying them, GitLab records their fingerprint (see
# GITLAB_OMNIBUS_CONFIG in compose.yaml); if they have changed since, restart to apply them.
current=$(docker compose exec -T gitlab /opt/gitlab/embedded/bin/ruby -rdigest -e \
  'puts Digest::SHA256.hexdigest(Dir["/scae-config/*.rb"].sort.map { |f| File.read(f) }.join)')
applied=$(docker compose exec -T gitlab cat /etc/gitlab/applied-config.sha256 2>/dev/null || true)
if [ "$applied" != "$current" ]; then
  log "config/ changed since GitLab started; restarting GitLab to apply it"
  docker compose restart gitlab >/dev/null
  quiet docker compose up -d --wait --wait-timeout 900
  wait_for_gitlab
fi

ensure_admin_token

# --- Instance settings --------------------------------------------------------------------
# Stored in GitLab's database, not gitlab.rb, so they're enforced through the API on every
# run. Anything changed by hand in the Admin area is put back. The last one: without it, the
# Web IDE falls back to serving its extension code from GitLab's own origin when the separate
# extension domain is unreachable, which GitLab itself flags as a security risk in the Admin
# area. Off, the Web IDE needs that domain (cdn.web-ide.gitlab-static.net) to be reachable.
log "Applying instance security settings"
api PUT /application/settings \
  --data signup_enabled=false \
  --data require_admin_approval_after_user_signup=true \
  --data allow_runner_registration_token=false \
  --data password_authentication_enabled_for_git=false \
  --data default_project_visibility=private \
  --data default_group_visibility=private \
  --data default_snippet_visibility=private \
  --data 'restricted_visibility_levels[]=public' \
  --data vscode_extension_marketplace_single_origin_fallback_enabled=false >/dev/null

# --- SSO example: Keycloak realm settings ------------------------------------------------
# Keycloak imports sso/realm-scae.json only once, when the realm doesn't exist yet. Its
# settings (password policy, sign-in theme and so on, but not users or clients, which people
# change in Keycloak) are applied again on every run, like GitLab's instance settings above.
if sso_enabled; then
  log "Applying the Keycloak realm settings from sso/realm-scae.json"
  kc_api PUT "" "$(jq -c 'del(.users, .clients)' sso/realm-scae.json)" >/dev/null ||
    die "could not apply the realm settings to Keycloak"
fi

# --- Runner -------------------------------------------------------------------------------
# Every setting of the registered runner. config.toml is written by `register` and holds the
# runner's token, so it isn't kept in git; instead, a fingerprint of these settings is stored
# next to it, and a change in .env or here leads to a fresh registration.
runner_settings=(
  --url "https://gitlab:${GITLAB_HTTP_PORT:-8929}"
  --clone-url "https://gitlab:${GITLAB_HTTP_PORT:-8929}"
  # Trust only the local CA for GitLab; jobs get the same file for cloning and artifacts.
  --tls-ca-file /run/secrets/gitlab_ca
  --executor docker
  --docker-image alpine:3
  --docker-network-mode scae-gitlab
  # Each job container gets a hard memory cap and no swap beyond it, plus a CPU cap,
  # so one job can't starve GitLab or the other services on the host.
  --docker-memory "${JOB_MEMORY_LIMIT:-1g}"
  --docker-memory-swap "${JOB_MEMORY_LIMIT:-1g}"
  --docker-cpus "${JOB_CPUS:-1.5}"
  # Jobs run unprivileged (no access to host devices, no nested Docker), can't gain new
  # privileges through setuid binaries, and can't craft raw packets on the network.
  --docker-privileged=false
  --docker-security-opt no-new-privileges:true
  --docker-cap-drop NET_RAW
  # Every job checks the registry for the current image, and a job can't choose otherwise.
  # With if-not-present, a job could run a private image another job had pulled, without
  # credentials, and tags like node:26-alpine would never get updates. The cost is one
  # registry request per job (see README for a pull-through cache in production).
  --docker-pull-policy always
  --docker-allowed-pull-policies always
)
# Only images (and service images) from this list may run. A job asking for anything else
# fails before it starts.
IFS=',' read -r -a allowed_images <<<"${JOB_ALLOWED_IMAGES:-alpine:*,node:*}"
for image in "${allowed_images[@]}"; do
  runner_settings+=(--docker-allowed-images "$image" --docker-allowed-services "$image")
done
# A job that runs longer than this is stopped, whatever its own timeout says.
runner_max_timeout=${RUNNER_MAX_TIMEOUT:-3600}

settings_file=/etc/gitlab-runner/scae-settings.sha256
wanted=$(printf '%s\n' "${runner_settings[@]}" "max-timeout=$runner_max_timeout" |
  docker compose exec -T runner sha256sum | cut -d' ' -f1)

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
  # Deletes the old runner in GitLab by its ID (admin API), then clears the local
  # registration. `gitlab-runner unregister` isn't used: it needs the old settings to still
  # reach GitLab, which is exactly what may have changed (e.g. http:// to https://).
  for id in $(docker compose exec -T runner awk '$1 == "id" {print $3}' /etc/gitlab-runner/config.toml); do
    api DELETE "/runners/$id" >/dev/null 2>&1 || true
  done
  docker compose exec -T runner sh -c \
    "printf 'concurrent = 1\ncheck_interval = 0\n' > /etc/gitlab-runner/config.toml"
fi

if runner_registered; then
  log "Runner already registered with the current settings"
else
  log "Registering the Runner"
  runner_token=$(api POST /user/runners \
    --data runner_type=instance_type \
    --data description=docker-runner \
    --data run_untagged=true \
    --data maximum_timeout="$runner_max_timeout" | jq -r .token)
  # The token reaches `register` through the environment (CI_SERVER_TOKEN), not arguments.
  if ! out=$(CI_SERVER_TOKEN=$runner_token docker compose exec -T -e CI_SERVER_TOKEN runner \
      gitlab-runner register --non-interactive "${runner_settings[@]}" 2>&1); then
    printf '%s\n' "$out" >&2
    die "Runner registration failed"
  fi
  printf '%s\n' "$wanted" | docker compose exec -T runner sh -c "cat > $settings_file"
fi

# How many jobs may run at the same time. A top-level setting, outside any registration,
# so it's set directly; the Runner reloads config.toml on change.
docker compose exec -T runner sed -i \
  "s/^concurrent = .*/concurrent = ${RUNNER_CONCURRENT:-2}/" /etc/gitlab-runner/config.toml

for _ in $(seq 1 12); do
  runner_verified && break
  sleep 5
done
runner_verified || die "the Runner can't reach GitLab with its settings; see 'docker compose logs runner'"

# This setup owns every instance runner named docker-runner. Any other than the one in use
# is left over from an earlier registration, so remove it.
current_id=$(docker compose exec -T runner awk '$1 == "id" {print $3}' /etc/gitlab-runner/config.toml)
for id in $(api GET '/runners/all?type=instance_type&per_page=100' |
            jq -r --argjson keep "$current_id" '.[] | select(.description == "docker-runner" and .id != $keep) | .id'); do
  log "Removing leftover runner $id"
  api DELETE "/runners/$id" >/dev/null
done
log "Runner online: it reached GitLab just now with its current settings"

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
  # credential.helper is emptied so no helper (e.g. the macOS keychain) is asked for, or
  # stores, credentials for this GitLab: the header is all git needs.
  GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=http.extraHeader \
    GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
    GIT_CONFIG_KEY_1=http.sslCAInfo GIT_CONFIG_VALUE_1="$CA_FILE" \
    GIT_CONFIG_KEY_2=credential.helper GIT_CONFIG_VALUE_2="" git -C "$workdir" "$@"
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
  Sign in:   root / password in .secrets/root-password
  Pipeline:  $GITLAB_URL/$DEMO_PROJECT/-/pipelines/$pipeline  ($status)

Check everything with:  make verify
EOF
