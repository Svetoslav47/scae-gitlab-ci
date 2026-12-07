#!/usr/bin/env bash
# Checks the task's definition of done and prints PASS/FAIL for each item.
#   verify.sh            checks the running setup and runs a fresh pipeline
#   verify.sh --restart  also runs `docker compose down` + `up`, then checks that users,
#                        the repository, pipeline history, the Runner, the latest build
#                        artifact and the SSH host key all survived
# Exits non-zero if any check fails.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

restart=false
[ "${1:-}" = "--restart" ] && restart=true

require_tools
load_env

failures=0
check() { # check "description" command...
  local desc=$1; shift
  if "$@"; then ok "$desc"; else fail "$desc"; failures=$((failures + 1)); fi
}

containers_running() {
  local running
  running=$(docker compose ps --status running --services)
  grep -qx gitlab <<<"$running" && grep -qx runner <<<"$running"
}
gitlab_reachable() { gcurl -sf -o /dev/null "$GITLAB_URL/users/sign_in"; }
runner_online()    { [ "$(online_runner_count)" -ge 1 ] && runner_verified; }
# This setup's runner is the instance runner named docker-runner; runners added by hand don't count.
one_runner()       { [ "$(api GET '/runners/all?type=instance_type&per_page=100' |
                         jq '[.[] | select(.description == "docker-runner")] | length')" -eq 1 ]; }
has_ci_file()      { api GET "/projects/$pid/repository/files/.gitlab-ci.yml?ref=main" >/dev/null; }
last_pipeline_ok() { [ "$(api GET "/projects/$pid/pipelines?ref=main&per_page=1" | jq -r '.[0].status')" = success ]; }

new_pipeline_ok() {
  local id status
  id=$(api POST "/projects/$pid/pipeline?ref=main" | jq -r .id)
  status=$(wait_for_pipeline "$pid" "$id")
  printf '     pipeline #%s: %s (%s)\n' "$id" "$status" "$GITLAB_URL/$DEMO_PROJECT/-/pipelines/$id"
  [ "$status" = success ]
}

# --- Security ------------------------------------------------------------------------------
setting() { api GET /application/settings | jq -r ".$1"; }
signup_off()           { [ "$(setting signup_enabled)" = false ]; }
registration_tokens_off() { [ "$(setting allow_runner_registration_token)" = false ]; }
git_password_off()     { [ "$(setting password_authentication_enabled_for_git)" = false ]; }
https_trusted()  { gcurl -sf -o /dev/null "$GITLAB_URL/users/sign_in"; }
# Without the local CA the certificate must be rejected (curl exit 60), proving it's real TLS
# checked against that CA, not something any client would accept. The client trusts only an
# unrelated, freshly made CA. It runs inside the GitLab container, with GitLab's OpenSSL curl,
# against the same HTTPS server: on the host, macOS's curl also trusts the system keychain,
# so it would accept the certificate on a Mac where someone trusted the local CA.
https_untrusted_rejected() {
  # shellcheck disable=SC2016 # expanded by the container's shell, not here
  docker compose exec -T -e PORT="${GITLAB_HTTP_PORT:-8929}" gitlab bash -c '
    tmp=$(mktemp -d); mkdir "$tmp/no-system-cas"; rc=0
    /opt/gitlab/embedded/bin/openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -nodes -keyout "$tmp/key" -out "$tmp/other-ca.crt" -days 1 -subj "/CN=unrelated CA" 2>/dev/null
    /opt/gitlab/embedded/bin/curl -s -o /dev/null --cacert "$tmp/other-ca.crt" \
      --capath "$tmp/no-system-cas" "https://localhost:$PORT/users/sign_in" || rc=$?
    rm -r "$tmp"
    [ "$rc" -eq 60 ]'
}
plain_http_refused() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://${GITLAB_HOST:-localhost}:${GITLAB_HTTP_PORT:-8929}/")" = 400 ]
}
no_password_in_env() {
  ! docker inspect "$(docker compose ps -q gitlab)" --format '{{range .Config.Env}}{{println .}}{{end}}' |
    grep -qi password
}
ports_on_bind_address() { # every published port is bound to GITLAB_BIND_ADDRESS only
  local ips
  # shellcheck disable=SC2016 # a Go template, not shell
  ips=$(docker compose ps -q | xargs docker inspect \
    --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}} {{end}}{{end}}')
  [ -n "$(tr -d ' \n' <<<"$ips")" ] &&
    ! tr ' ' '\n' <<<"$ips" | grep -v '^$' | grep -qvxF "${GITLAB_BIND_ADDRESS:-127.0.0.1}"
}

# A pipeline on a throwaway branch that checks, from inside real CI jobs, what the Runner
# promises: the "probe" job must pass, and the job with an unlisted image must be refused.
# shellcheck disable=SC2016 # expanded by the CI job's shell, not here
PROBE_CI='probe:
  image: alpine:3
  script:
    - capeff=$(awk "/^CapEff/ {print \$2}" /proc/self/status)
    - echo "CapEff=$capeff"
    - test $(( 0x$capeff & (1 << 21) )) -eq 0     # no CAP_SYS_ADMIN, so not privileged
    - test $(( 0x$capeff & (1 << 13) )) -eq 0     # no CAP_NET_RAW
    - grep -Eq "^NoNewPrivs:[[:space:]]+1" /proc/self/status
    - test ! -e /var/run/docker.sock              # no access to the host Docker
    - test -f /sys/fs/cgroup/memory.max                # cgroup v2 (the checks below need it)
    - test "$(cat /sys/fs/cgroup/memory.max)" != max   # memory is capped
    - test "$(cat /sys/fs/cgroup/memory.swap.max)" = 0 # and no swap beyond the cap
unlisted-image:
  image: ubuntu:24.04
  script:
    - echo "this must never run"'

# Leaves nothing behind: the branch and the probe pipeline (which fails on purpose, because
# of the refused job) are deleted afterwards, so the project's history stays green.
run_probe() {
  local branch=security-probe sha pipeline="" jobs probe unlisted trace
  PROBE_OK=no UNLISTED_REFUSED=no
  # Called as a condition, so `set -e` doesn't apply in here: every step checks for itself.
  api DELETE "/projects/$pid/repository/branches/$branch" >/dev/null 2>&1 || true
  sha=$(jq -n --arg b "$branch" --arg ci "$PROBE_CI" '{
      branch: $b, start_branch: "main", commit_message: "Security probe (make verify)",
      actions: [{action: "update", file_path: ".gitlab-ci.yml", content: $ci}]}' |
    api POST "/projects/$pid/repository/commits" -H 'Content-Type: application/json' --data @- |
    jq -r '.id // empty') || return 1
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
  for _ in $(seq 1 24); do
    pipeline=$(api GET "/projects/$pid/pipelines?ref=$branch&sha=$sha" | jq -r '.[0].id // empty')
    [ -n "$pipeline" ] && break
    sleep 5
  done
  [ -n "$pipeline" ] || return 1
  wait_for_pipeline "$pid" "$pipeline" >/dev/null || return 1
  jobs=$(api GET "/projects/$pid/pipelines/$pipeline/jobs") || return 1
  probe=$(jq -r '.[] | select(.name == "probe") | .status' <<<"$jobs")
  unlisted=$(jq -r '.[] | select(.name == "unlisted-image") | .id' <<<"$jobs")
  printf '     probe pipeline #%s: probe job %s\n' "$pipeline" "${probe:-missing}"
  [ "$probe" = success ] && PROBE_OK=yes
  if [ -n "$unlisted" ] && trace=$(api GET "/projects/$pid/jobs/$unlisted/trace"); then
    grep -qi 'not present on list of allowed images' <<<"$trace" && UNLISTED_REFUSED=yes
  fi
  api DELETE "/projects/$pid/pipelines/$pipeline" >/dev/null || true
  api DELETE "/projects/$pid/repository/branches/$branch" >/dev/null 2>&1 || true
}

# Git over SSH, the way a person would use it: a key added to their account, and GitLab's
# real host key pinned in known_hosts, so host key checking stays on. Also checks that the
# SSH server offers only public-key login: with passwords allowed, it would also list
# "password" in its "Permission denied (...)" reply.
run_ssh_checks() {
  local tmp key_id ssh_cmd reply port=${GITLAB_SSH_PORT:-2424} host=${GITLAB_HOST:-localhost}
  SSH_CLONE_OK=no SSH_PASSWORD_REFUSED=no
  tmp=$(mktemp -d)
  ssh-keygen -q -t ed25519 -N '' -C scae-verify -f "$tmp/key" || return 1
  key_id=$(api POST /user/keys --data title=scae-verify \
    --data-urlencode "key=$(cat "$tmp/key.pub")" | jq -r '.id // empty') || true
  if [ -n "$key_id" ]; then
    printf '[%s]:%s %s\n' "$host" "$port" \
      "$(docker compose exec -T gitlab cut -d' ' -f1,2 /etc/gitlab/ssh_host_ed25519_key.pub)" > "$tmp/known_hosts"
    ssh_cmd="ssh -i $tmp/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$tmp/known_hosts -o BatchMode=yes"
    GIT_SSH_COMMAND=$ssh_cmd git clone -q "ssh://git@$host:$port/$DEMO_PROJECT.git" "$tmp/clone" 2>/dev/null &&
      [ -f "$tmp/clone/.gitlab-ci.yml" ] && SSH_CLONE_OK=yes
    # ssh always exits 255 here (login refused), so its output is captured, not piped:
    # with pipefail, a pipe would report ssh's failure instead of grep's match.
    reply=$($ssh_cmd -p "$port" -o PubkeyAuthentication=no git@"$host" 2>&1 </dev/null || true)
    grep -q 'Permission denied (publickey)\.' <<<"$reply" && SSH_PASSWORD_REFUSED=yes
    api DELETE "/user/keys/$key_id" >/dev/null || true
  fi
  rm -rf "$tmp"
}

security_checks() {
  run_ssh_checks || true
  check "Git over SSH clones with a key, verifying GitLab's host key" test "$SSH_CLONE_OK" = yes
  check "SSH offers no password login (public keys only)" test "$SSH_PASSWORD_REFUSED" = yes
  check "HTTPS certificate verifies against the local CA" https_trusted
  check "Without the local CA, the certificate is rejected" https_untrusted_rejected
  check "Plain HTTP is refused" plain_http_refused
  check "Public sign-up is off" signup_off
  check "Old-style runner registration tokens are off" registration_tokens_off
  check "Git over HTTPS refuses account passwords (tokens only)" git_password_off
  check "Root password is not in the GitLab container's environment" no_password_in_env
  check "Published ports are bound to ${GITLAB_BIND_ADDRESS:-127.0.0.1} only" ports_on_bind_address
  # Run as a condition, so a failing API call inside marks the checks below as failed
  # instead of stopping the script (set -e) before the summary.
  run_probe || log "the probe pipeline didn't complete; see the checks below"
  check "CI job: unprivileged, no NET_RAW, no-new-privileges, no Docker socket, memory capped, no swap" \
    test "${PROBE_OK:-no}" = yes
  check "CI job with an image outside the allowed list is refused" test "${UNLISTED_REFUSED:-no}" = yes
}

core_checks() {
  check "GitLab and Runner containers are running" containers_running
  check "GitLab answers at $GITLAB_URL" gitlab_reachable
  check "Runner is registered and online" runner_online
  check "Exactly one runner is registered" one_runner
  check "Demo project $DEMO_PROJECT has a .gitlab-ci.yml" has_ci_file
  check "Latest demo pipeline passed" last_pipeline_ok
}

wait_for_gitlab 120
ensure_admin_token
pid=$(project_id) || die "demo project $DEMO_PROJECT not found; run 'make up'"

echo "Definition of done"
core_checks

if $restart; then
  before=$(snapshot "$pid")
  echo
  echo "Persistence: docker compose down, then up"
  docker compose down >/dev/null 2>&1
  if [ -z "$(docker compose ps -aq)" ]; then ok "All containers removed"
  else fail "Containers still present after down"; failures=$((failures + 1)); fi
  quiet docker compose up -d --wait --wait-timeout 900
  wait_for_gitlab
  sleep 10 # give the Runner a moment to check in again
  after=$(snapshot "$pid")

  for key in $SNAPSHOT_KEYS; do
    b=$(jq -c ".$key" <<<"$before") a=$(jq -c ".$key" <<<"$after")
    if [ "$a" = "$b" ]; then ok "Survived restart: $key"
    else fail "Changed after restart: $key (before $b, after $a)"; failures=$((failures + 1)); fi
  done
  core_checks
fi

echo
echo "Security"
security_checks

echo
echo "Running a fresh pipeline on the Runner"
check "New pipeline runs on the Runner and passes" new_pipeline_ok

echo
if [ "$failures" -eq 0 ]; then ok "All checks passed"; else fail "$failures check(s) failed"; exit 1; fi
