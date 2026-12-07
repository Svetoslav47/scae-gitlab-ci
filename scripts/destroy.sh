#!/usr/bin/env bash
# Deletes this setup's containers and ALL its data: the Compose volumes, the containers and
# cache volumes that CI jobs created, and .secrets/. Keeps .env and backups/.
#   destroy.sh [--yes]
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

if [ "${1:-}" != --yes ]; then
  printf 'This deletes all GitLab data, the Runner registration and CI caches. Type "destroy" to continue: '
  read -r answer
  [ "$answer" = destroy ] || die "aborted"
fi

# Containers and cache volumes created by CI jobs aren't part of the Compose project. Each
# carries the ID of the Runner installation that made it, so only this Runner's are removed,
# not those of another GitLab Runner on the same Docker host. The ID is read before the
# Runner's config volume is deleted.
system_id=$(docker compose run --rm --no-deps -T --entrypoint cat runner \
  /etc/gitlab-runner/.runner_system_id 2>/dev/null || true)

docker compose down -v --remove-orphans
# Keycloak's data, if the SSO example was used and is off now (when it's on, `down -v` above
# already removed it).
docker volume rm scae-gitlab_keycloak-data >/dev/null 2>&1 || true

if [ -n "$system_id" ]; then
  label="com.gitlab.gitlab-runner.runner.system_id=$system_id"
  ids=$(docker container ls -aq --filter "label=$label")
  # shellcheck disable=SC2086 # one argument per ID
  [ -z "$ids" ] || docker container rm -f $ids >/dev/null
  ids=$(docker volume ls -q --filter "label=$label")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker volume rm $ids >/dev/null
  ok "Removed CI job containers and caches of this Runner ($system_id)"
fi

rm -rf "$SECRETS_DIR"
ok "Done. A new root password is generated on the next make up. .env and backups/ are kept."
