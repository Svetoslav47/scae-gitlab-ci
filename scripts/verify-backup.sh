#!/usr/bin/env bash
# Proves a backup restores: backs up, DELETES all GitLab and Runner data (docker compose
# down -v), starts an empty GitLab, restores the backup into it, and checks that nothing
# was lost. Then runs `make verify`. Takes about 5 minutes.
#
# Beyond the restart test's checks (users, repository, pipelines, runner, artifact, SSH
# host key), it stores a CI/CD variable before the backup and reads it back afterwards.
# CI variables are encrypted with gitlab-secrets.json, so this fails if the secrets
# weren't restored, which is the most common way GitLab restores go wrong.
#   verify-backup.sh [--yes]
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require_tools
load_env
wait_for_gitlab 120
ensure_admin_token
pid=$(project_id) || die "demo project $DEMO_PROJECT not found; run 'make up'"

if [ "${1:-}" != --yes ]; then
  printf 'This deletes all GitLab data and restores it from a new backup. Type "restore-test" to continue: '
  read -r answer
  [ "$answer" = restore-test ] || die "aborted"
fi

failures=0
compare() { # compare "description" before after
  if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (before $2, after $3)"; failures=$((failures + 1)); fi
}

# A CI/CD variable with a fresh random value, stored encrypted.
marker=$(openssl rand -hex 12)
api DELETE "/projects/$pid/variables/BACKUP_CHECK" >/dev/null 2>&1 || true
api POST "/projects/$pid/variables" --data key=BACKUP_CHECK --data "value=$marker" >/dev/null
before=$(snapshot "$pid")

echo "Backup"
scripts/backup.sh
dir=$(find backups -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1)

echo
echo "Deleting all data: docker compose down -v"
docker compose down -v >/dev/null 2>&1
if [ -z "$(docker volume ls -q --filter label=com.docker.compose.project=scae-gitlab)" ]; then
  ok "All GitLab and Runner volumes deleted"
else
  fail "Volumes still present after down -v"; failures=$((failures + 1))
fi

log "Starting an empty GitLab (first start takes a few minutes)"
docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
wait_for_gitlab 900
# The admin token belongs to the old database, so it doesn't work on the empty instance.
# That proves the wipe really happened; the restore brings the token back.
if gcurl -sf -o /dev/null -H @<(token_header) "$API/user"; then
  fail "The admin token still works on the empty GitLab; the data wasn't really deleted"
  failures=$((failures + 1))
else
  ok "Empty GitLab running (the old admin token is unknown to it)"
fi

echo
echo "Restore"
if ! scripts/restore.sh --yes "$dir" > "$dir/restore-run.log" 2>&1; then
  tail -n 20 "$dir/restore-run.log" >&2
  die "restore failed; full output in $dir/restore-run.log"
fi
grep -E '^(==> Restor|==> Check|PASS)' "$dir/restore-run.log" || true
after=$(snapshot "$pid")

echo
echo "Comparing with the state before the backup"
for key in $SNAPSHOT_KEYS; do
  compare "Restored: $key" "$(jq -c ".$key" <<<"$before")" "$(jq -c ".$key" <<<"$after")"
done
restored_marker=$(api GET "/projects/$pid/variables/BACKUP_CHECK" | jq -r .value || true)
compare "Restored: encrypted CI/CD variable decrypts to its value" "$marker" "$restored_marker"
api DELETE "/projects/$pid/variables/BACKUP_CHECK" >/dev/null || true

echo
scripts/verify.sh || failures=$((failures + 1))

echo
if [ "$failures" -eq 0 ]; then ok "Backup restores completely ($dir)"; else fail "$failures check(s) failed"; exit 1; fi
