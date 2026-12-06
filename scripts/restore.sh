#!/usr/bin/env bash
# Restores a backup made by backup.sh into the running GitLab, replacing ALL of its data.
#   restore.sh [--yes] [backups/<timestamp>]     (default: the newest backup)
# GitLab must run the same version the backup was made with. Works on a fresh install too:
# `make up` first (any root password), then `make restore`. Afterwards, root's password is
# the one from the backed-up instance, not .secrets/root-password.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
load_env

yes=false
[ "${1:-}" = --yes ] && { yes=true; shift; }
dir=${1:-$(find backups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1)}
[ -n "$dir" ] || die "no backup found in backups/; run 'make backup' first"
for f in gitlab_backup.tar gitlab_config.tar runner_config.tar VERSION; do
  [ -s "$dir/$f" ] || die "$dir/$f is missing; not a complete backup"
done

running=$(docker compose exec -T gitlab cat /opt/gitlab/embedded/service/gitlab-rails/VERSION)
wanted=$(cat "$dir/VERSION")
[ "$running" = "$wanted" ] || die "the backup is from GitLab $wanted, but $running is running.
     Set that version in compose.yaml (or check out the commit that had it), run make up, then restore."

if ! $yes; then
  printf 'This replaces ALL data in this GitLab with the backup in %s. Type "restore" to continue: ' "$dir"
  read -r answer
  [ "$answer" = restore ] || die "aborted"
fi

inside=/var/opt/gitlab/backups/scae_gitlab_backup.tar
log "Copying the backup into the GitLab container"
docker compose cp "$dir/gitlab_backup.tar" "gitlab:$inside" >/dev/null 2>&1 || die "copying the backup into the container failed"
docker compose exec -T gitlab chown git:git "$inside"

# Secrets first: the restored database is encrypted with them.
log "Restoring GitLab secrets and SSH host keys"
docker compose exec -T gitlab tar -C /etc/gitlab -xf - < "$dir/gitlab_config.tar"

# The steps from GitLab's restore guide for Docker: stop the processes that use the
# database, restore, then restart the container so it reconfigures with the secrets.
log "Restoring GitLab data (puma and sidekiq stopped meanwhile)"
docker compose exec -T gitlab gitlab-ctl stop puma >/dev/null
docker compose exec -T gitlab gitlab-ctl stop sidekiq >/dev/null
if ! docker compose exec -T gitlab gitlab-backup restore BACKUP=scae force=yes > "$dir/restore.log" 2>&1; then
  tail -n 20 "$dir/restore.log" >&2
  die "gitlab-backup restore failed; full log in $dir/restore.log"
fi
docker compose exec -T gitlab rm -f "$inside"

log "Restoring the Runner registration"
docker compose exec -T runner tar -C /etc/gitlab-runner -xf - < "$dir/runner_config.tar"

log "Restarting GitLab and the Runner"
docker compose restart gitlab runner >/dev/null
docker compose up -d --wait --wait-timeout 900 >/dev/null 2>&1
wait_for_gitlab

# Every encrypted value in the database must decrypt with the restored secrets (CI
# variables, runner tokens, 2FA, ...). A wrong gitlab-secrets.json shows up here.
log "Checking that the restored secrets decrypt the database"
doctor=$(docker compose exec -T gitlab gitlab-rake gitlab:doctor:secrets 2>&1)
if ! grep -q 'Total: 0 row(s) affected' <<<"$doctor" || ! grep -q 'Done!' <<<"$doctor"; then
  grep -E 'failures: [1-9]|Total:|rror' <<<"$doctor" >&2 || tail -n 10 <<<"$doctor" >&2
  die "some data can't be decrypted: the secrets don't match this database"
fi
ok "All encrypted data decrypts with the restored secrets"

# Brings everything else in line: admin token, instance settings, Runner check.
log "Running make up to reconcile"
"$ROOT_DIR/scripts/bootstrap.sh"
