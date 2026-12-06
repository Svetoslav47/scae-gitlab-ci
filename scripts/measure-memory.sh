#!/usr/bin/env bash
# Measures memory the same way every time, so before/after numbers are comparable.
#   measure-memory.sh LABEL              the setup as configured (config/gitlab.rb, .env)
#   measure-memory.sh --defaults LABEL   GitLab's default memory settings: config/base.rb
#                                        only (scripts/defaults.compose.yaml). GitLab is put
#                                        back to the configured settings afterwards.
# Restarts GitLab, waits until it has settled, samples idle memory, then runs a pipeline
# and samples again while it runs. Writes docs/memory/LABEL.md and prints it.
#
# Per-process numbers are PSS (proportional set size): memory shared between processes,
# such as PostgreSQL's shared buffers or pages Puma forks share, is split between them
# instead of being counted once per process as RSS does.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

defaults=false
[ "${1:-}" = --defaults ] && { defaults=true; shift; }
label=${1:?usage: measure-memory.sh [--defaults] LABEL}
settle=${SETTLE_SECONDS:-300}
out="docs/memory/$label.md"

require_tools
load_env

if $defaults; then
  config="GitLab's default memory settings: \`config/base.rb\` only (\`scripts/defaults.compose.yaml\`)"
  log "Starting GitLab with its default memory settings"
  # Whatever happens, GitLab goes back to the configured settings at the end.
  restore_configured() {
    log "Putting GitLab back to the configured settings"
    docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
    wait_for_gitlab
  }
  trap restore_configured EXIT
  docker compose -f compose.yaml -f scripts/defaults.compose.yaml \
    up -d --wait --wait-timeout 900 gitlab >/dev/null 2>&1
else
  config="as configured: \`config/gitlab.rb\` and \`.env\`"
  log "Restarting GitLab for a clean start"
  docker compose restart gitlab >/dev/null
  docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
fi
wait_for_gitlab
ensure_admin_token
log "Letting GitLab settle for ${settle}s (background jobs run after a start)"
sleep "$settle"

# One sample, in MiB: "gitlab N", "runner N" and "host-used N" (the whole Docker host).
# Container numbers are what `docker stats` reports: cgroup usage minus inactive page cache.
# CI job containers aren't sampled: the demo's jobs live 1-2 s, shorter than a sample, and
# their memory is bounded by the Runner's per-job limit anyway (see README, Memory).
sample_once() {
  docker compose ps -q | xargs docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' | awk '
    function mib(v) {
      if (v ~ /GiB$/) return v * 1024; if (v ~ /MiB$/) return v + 0
      if (v ~ /KiB$/) return v / 1024; return v / 1048576
    }
    { name = $1; sub(/^scae-gitlab-/, "", name); sub(/-1$/, "", name)
      printf "%s %d\n", name, mib($2) }'
  docker compose exec -T gitlab free -m | awk '/^Mem:/ {print "host-used", $3}'
}

# Aggregates samples into "name avg max" lines.
summarize() {
  awk '{ s[$1] += $2; n[$1]++; if ($2 > m[$1]) m[$1] = $2 }
       END { for (k in s) printf "%s %d %d\n", k, s[k] / n[k], m[k] }' | sort
}

# PSS per GitLab component. Reading another user's smaps needs CAP_SYS_PTRACE, which the
# GitLab container (rightly) doesn't have. So a throwaway container from the same image
# joins GitLab's process namespace with that capability, reads /proc and exits.
# Processes are grouped by program (the first word of the command line). The helper's own
# processes (its session) are skipped, and runit's supervisors and log writers are a group
# of their own rather than counted as the service they supervise.
components() {
  docker run --rm -i --pid "container:$(docker compose ps -q gitlab)" --cap-add SYS_PTRACE \
    --network none --entrypoint bash "$(pinned_image gitlab-ce)" -s <<'SCRIPT'
own_session=$(cut -d' ' -f6 /proc/$$/stat)
for p in /proc/[0-9]*; do
  [ "$(cut -d' ' -f6 "$p/stat" 2>/dev/null)" = "$own_session" ] && continue
  pss=$(awk '/^Pss:/ {print $2}' "$p/smaps_rollup" 2>/dev/null) || continue
  [ -n "$pss" ] || continue
  printf '%s\t%s\n' "$pss" "$(tr '\0' ' ' < "$p/cmdline" | cut -c1-200)"
done | awk -F'\t' '
  { kb = $1; cmd = $2; split(cmd, w, " "); prog = w[1]; sub(/.*\//, "", prog); c = "other"
    if (prog ~ /^(runsv|runsvdir|svlogd)$/)               c = "runit (supervisors, log writers)"
    else if (cmd ~ /^puma/)                               c = "Puma (web/API)"
    else if (cmd ~ /^sidekiq|sidekiq-cluster/)            c = "Sidekiq (background jobs)"
    else if (cmd ~ /omnibus-ctl|gitlab-ctl/)              c = "gitlab-ctl (container console log)"
    else if (prog ~ /^gitaly/)                            c = "Gitaly (Git storage)"
    else if (prog == "postgres" || cmd ~ /^postgres:/)    c = "PostgreSQL"
    else if (prog == "redis-server")                      c = "Redis"
    else if (prog ~ /^(prometheus|alertmanager)$/)        c = "Prometheus"
    else if (prog ~ /exporter/)                           c = "Monitoring exporters"
    else if (prog == "gitlab-workhorse")                  c = "Workhorse"
    else if (cmd ~ /^nginx/)                              c = "nginx"
    else if (prog == "gitlab-kas")                        c = "KAS (Kubernetes agent)"
    else if (cmd ~ /^sshd/ || prog == "sshd")             c = "SSH"
    t[c] += kb; n[c]++ }
  END { for (k in t) printf "%d\t%d\t%s\n", t[k] / 1024, n[k], k }' | sort -rn
SCRIPT
}

host_memory() { # what the Docker host (the VM) has in total and in use, in MiB
  docker compose exec -T gitlab free -m | awk '/^Mem:/ {print $2, $3, $7}'
}

log "Sampling idle memory (60 s)"
idle=$(for _ in $(seq 1 12); do sample_once; sleep 5; done | summarize)
comps=$(components)
read -r host_total _ _ <<<"$(host_memory)"
cap=$(( $(docker inspect -f '{{.HostConfig.Memory}}' "$(docker compose ps -q gitlab)") / 1048576 ))
# Anything else running on the Docker host would distort the "whole host" row; say so.
others=$(docker ps --format '{{.Names}}' | grep -v '^scae-gitlab-' | paste -sd, - | sed 's/,/, /g' || true)

log "Running a pipeline and sampling while it runs"
pid=$(project_id)
pipeline=$(api POST "/projects/$pid/pipeline?ref=main" | jq -r .id)
busy=$(
  while :; do
    sample_once
    status=$(api GET "/projects/$pid/pipelines/$pipeline" | jq -r .status)
    [[ $status =~ ^(success|failed|canceled|skipped)$ ]] && break
  done | summarize
)
status=$(api GET "/projects/$pid/pipelines/$pipeline" | jq -r .status)

row() { # row KEY TITLE
  local i b
  i=$(awk -v k="$1" '$1 == k {print $2, $3}' <<<"$idle")
  b=$(awk -v k="$1" '$1 == k {print $3}' <<<"$busy")
  read -r avg max <<<"$i"
  echo "| $2 | ${avg:-–} | ${max:-–} | ${b:-–} |"
}

mkdir -p docs/memory
{
  echo "# Memory: $label"
  echo
  echo "- Measured: $(date -u '+%Y-%m-%d %H:%M UTC'), ${settle}s after GitLab became ready"
  echo "- Configuration: $config"
  echo "- $(pinned_image gitlab-ce), $(pinned_image gitlab-runner)"
  echo "- GitLab container memory cap: $cap MiB"
  echo "- Docker host: ${host_total} MiB RAM; other containers running: ${others:-none}"
  echo "- Pipeline #$pipeline: $status"
  echo
  echo "## Memory use (MiB)"
  echo
  echo "| | Idle avg | Idle max | Peak during pipeline |"
  echo "|---|---:|---:|---:|"
  row gitlab "GitLab container"
  row runner "Runner container"
  row host-used "Whole Docker host, used"
  echo
  echo "## Inside the GitLab container (PSS, idle)"
  echo
  echo "| Component | MiB | Processes |"
  echo "|---|---:|---:|"
  while IFS=$'\t' read -r mb n name; do echo "| $name | $mb | $n |"; done <<<"$comps"
} > "$out"

cat "$out"
log "Saved to $out"
