#!/usr/bin/env bash
# Backs up everything needed to rebuild this GitLab, into backups/<timestamp>/:
#   gitlab_backup.tar  database, repositories, uploads, CI artifacts and job logs (gitlab-backup)
#   gitlab_config.tar  from /etc/gitlab: gitlab-secrets.json, the keys that decrypt CI
#                      variables, runner tokens and 2FA secrets, and the SSH host keys.
#                      gitlab-backup leaves both out on purpose; without the secrets, a
#                      restored instance can't read any of that data.
#   runner_config.tar  the Runner's config.toml: its registration and token
#   VERSION            the GitLab version; a backup restores only into the same version
# Runs while GitLab is up. The backup holds secrets: treat it like .secrets/ (mode 700 here),
# and in production encrypt it and keep a copy off this machine.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
load_env

dir="backups/$(date +%Y%m%d-%H%M%S)"
(umask 077; mkdir -p "$dir")
inside=/var/opt/gitlab/backups/scae_gitlab_backup.tar

log "Backing up GitLab data (database, repositories, uploads, artifacts)"
# STRATEGY=copy copies files before archiving them, so files that change while GitLab is
# running don't break the archive. BACKUP= fixes the file name; the version is kept in VERSION.
if ! docker compose exec -T gitlab gitlab-backup create BACKUP=scae STRATEGY=copy > "$dir/backup.log" 2>&1; then
  tail -n 20 "$dir/backup.log" >&2
  die "gitlab-backup failed; full log in $dir/backup.log"
fi
docker compose cp "gitlab:$inside" "$dir/gitlab_backup.tar" >/dev/null 2>&1 || die "copying the backup out of the container failed"
docker compose exec -T gitlab rm -f "$inside"   # don't keep a second copy in the data volume

log "Backing up GitLab secrets and SSH host keys"
docker compose exec -T gitlab sh -c 'cd /etc/gitlab && tar -cf - gitlab-secrets.json ssh_host_*' \
  > "$dir/gitlab_config.tar"

log "Backing up the Runner registration"
docker compose exec -T runner tar -C /etc/gitlab-runner -cf - . > "$dir/runner_config.tar"

docker compose exec -T gitlab cat /opt/gitlab/embedded/service/gitlab-rails/VERSION > "$dir/VERSION"
chmod 600 "$dir"/*

ok "Backup of GitLab $(cat "$dir/VERSION") in $dir ($(du -sh "$dir" | cut -f1))"
