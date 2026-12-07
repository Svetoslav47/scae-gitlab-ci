#!/usr/bin/env bash
# Turns the optional SSO example (Keycloak, compose.sso.yaml) on or off.
#   sso.sh on    adds compose.sso.yaml to COMPOSE_FILE in .env, then runs `make up`
#   sso.sh off   removes Keycloak's container and the GitLab sign-in button; Keycloak's
#                data volume is kept, so `sso.sh on` brings back the same users
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

[ -f .env ] || cp .env.example .env
load_env

# Sets COMPOSE_FILE in .env, in place, keeping the rest of the file and its permissions.
set_compose_file() {
  local tmp
  tmp=$(mktemp)
  if grep -q '^COMPOSE_FILE=' .env; then
    awk -v v="$1" '/^COMPOSE_FILE=/ {print "COMPOSE_FILE=" v; next} {print}' .env > "$tmp"
  else
    cat .env > "$tmp"
    [ -z "$(tail -c 1 "$tmp")" ] || echo >> "$tmp"
    echo "COMPOSE_FILE=$1" >> "$tmp"
  fi
  cat "$tmp" > .env
  rm -f "$tmp"
}

case ${1:-} in
  on)
    # keycloak.localhost resolves only on this machine, and the example is meant for it only.
    [ "${GITLAB_HOST:-localhost}" = localhost ] && [ "${GITLAB_BIND_ADDRESS:-127.0.0.1}" = 127.0.0.1 ] ||
      die "The SSO example runs on this machine only: it needs GITLAB_HOST=localhost and
     GITLAB_BIND_ADDRESS=127.0.0.1 in .env (Keycloak's address, keycloak.localhost, can't be
     reached from other machines)."
    set_compose_file compose.yaml:compose.sso.yaml
    scripts/bootstrap.sh
    echo
    ok "SSO example is on"
    cat <<EOF
     Sign in at $GITLAB_URL with "Keycloak":
       user alice, password in .secrets/sso/demo-password
     Keycloak's admin console: $KEYCLOAK_URL/admin/master/console/#/$KEYCLOAK_REALM/users
       user admin, password in .secrets/sso/keycloak-admin-password
     Check it with: make verify-sso
EOF
    ;;
  off)
    sso_enabled || { ok "SSO example is already off"; exit 0; }
    # Removed while compose.sso.yaml is still part of the project, so Compose knows it.
    docker compose rm --stop --force keycloak >/dev/null
    set_compose_file compose.yaml
    scripts/bootstrap.sh
    ok "SSO example is off. Keycloak's data (users, realm) is kept for the next 'make sso'."
    ;;
  *)
    die "usage: sso.sh on|off"
    ;;
esac
