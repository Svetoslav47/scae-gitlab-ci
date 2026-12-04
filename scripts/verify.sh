#!/usr/bin/env bash
# Checks the task's definition of done and prints PASS/FAIL for each item.
#   verify.sh            checks the running setup and runs a fresh pipeline
#   verify.sh --restart  also runs `docker compose down` + `up`, then checks that users,
#                        the repository, pipeline history and the Runner all survived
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
gitlab_reachable() { curl -sf -o /dev/null "$GITLAB_URL/users/sign_in"; }
runner_online()    { [ "$(online_runner_count)" -ge 1 ]; }
has_ci_file()      { api GET "/projects/$pid/repository/files/.gitlab-ci.yml?ref=main" >/dev/null; }
last_pipeline_ok() { [ "$(api GET "/projects/$pid/pipelines?per_page=1" | jq -r '.[0].status')" = success ]; }

new_pipeline_ok() {
  local id status
  id=$(api POST "/projects/$pid/pipeline?ref=main" | jq -r .id)
  status=$(wait_for_pipeline "$pid" "$id")
  printf '     pipeline #%s: %s (%s)\n' "$id" "$status" "$GITLAB_URL/$DEMO_PROJECT/-/pipelines/$id"
  [ "$status" = success ]
}

# What has to survive a down/up: users, the repository, pipeline history, the runner.
snapshot() {
  jq -n \
    --argjson users     "$(api GET '/users?per_page=100' | jq '[.[].username] | sort')" \
    --argjson project   "$(api GET "/projects/$pid" | jq '{id, path_with_namespace}')" \
    --argjson commit    "$(api GET "/projects/$pid/repository/commits/main" | jq .id)" \
    --argjson pipelines "$(api GET "/projects/$pid/pipelines?per_page=100" | jq '[.[] | {id, status}]')" \
    --argjson runners   "$(api GET '/runners/all' | jq '[.[].id] | sort')" \
    '{users: $users, project: $project, commit: $commit, pipelines: $pipelines, runners: $runners}'
}

core_checks() {
  check "GitLab and Runner containers are running" containers_running
  check "GitLab answers at $GITLAB_URL" gitlab_reachable
  check "Runner is registered and online" runner_online
  check "Demo project $DEMO_PROJECT has a .gitlab-ci.yml" has_ci_file
  check "Latest demo pipeline passed" last_pipeline_ok
}

wait_for_gitlab 120
ensure_admin_token
pid=$(project_id) || die "demo project $DEMO_PROJECT not found; run 'make up'"

echo "Definition of done"
core_checks

if $restart; then
  before=$(snapshot)
  echo
  echo "Persistence: docker compose down, then up"
  docker compose down >/dev/null 2>&1
  if [ -z "$(docker compose ps -aq)" ]; then ok "All containers removed"
  else fail "Containers still present after down"; failures=$((failures + 1)); fi
  docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
  wait_for_gitlab
  sleep 10 # give the Runner a moment to check in again
  after=$(snapshot)

  for key in users project commit pipelines runners; do
    b=$(jq -c ".$key" <<<"$before") a=$(jq -c ".$key" <<<"$after")
    if [ "$a" = "$b" ]; then ok "Survived restart: $key"
    else fail "Changed after restart: $key (before $b, after $a)"; failures=$((failures + 1)); fi
  done
  core_checks
fi

echo
echo "Running a fresh pipeline on the Runner"
check "New pipeline runs on the Runner and passes" new_pipeline_ok

echo
if [ "$failures" -eq 0 ]; then ok "All checks passed"; else fail "$failures check(s) failed"; exit 1; fi
