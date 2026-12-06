#!/usr/bin/env bash
# Creates (or renews) the local certificate authority and GitLab's HTTPS certificate in
# .secrets/tls/. Called by bootstrap.sh. Prints "renewed" if it wrote a new certificate, and
# "new-ca" if it had to replace an existing CA.
#
# The CA is name-constrained: it can only issue certificates for localhost, 127.0.0.0/8, the
# "gitlab" service name and GITLAB_HOST. If its key ever leaked, it still couldn't be used
# to impersonate any real website, which makes trusting it in a browser low-risk. Because
# of that, a new GITLAB_HOST needs a new CA, which then has to be trusted again.
#
# OpenSSL runs inside the GitLab image (which bundles OpenSSL 3), so the result is the same
# on every host, whatever openssl version the host has (macOS ships LibreSSL).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
load_env

tls_dir="$SECRETS_DIR/tls"
(umask 077; mkdir -p "$tls_dir")
image=$(pinned_image gitlab-ce)

# Docker must see this folder: compose.yaml mounts files from it. Docker Desktop and Colima
# run Docker in a VM that shares only some Mac folders (Colima: just your home folder);
# elsewhere, Docker silently mounts an empty folder instead.
docker run --rm --network none -v "$ROOT_DIR:/repo:ro" --entrypoint test "$image" -f /repo/compose.yaml ||
  die "Docker can't see $ROOT_DIR. Docker runs in a VM that shares only some folders with it
     (Colima shares only your home folder). Clone this repository under your home folder,
     or add this folder to Docker's file sharing settings."

docker run --rm -i --network none --user "$(id -u):$(id -g)" \
  -v "$tls_dir:/tls" -e GITLAB_HOST="${GITLAB_HOST:-localhost}" \
  --entrypoint bash "$image" -s <<'EOF'
set -euo pipefail
umask 077
openssl=/opt/gitlab/embedded/bin/openssl
cd /tls

# Names the certificate must cover. GITLAB_HOST may be a name or an IPv4 address.
dns="localhost gitlab" ips="127.0.0.1" constraints="IP:127.0.0.0/255.0.0.0"
if [[ $GITLAB_HOST =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  [[ $GITLAB_HOST == 127.* ]] || { ips="$ips $GITLAB_HOST"; constraints="$constraints,IP:$GITLAB_HOST/255.255.255.255"; }
elif [ "$GITLAB_HOST" != localhost ]; then
  dns="$dns $GITLAB_HOST"
fi
for n in $dns; do constraints="$constraints,DNS:$n"; done

# CA: valid ~2 years. Recreated if missing, expiring within 30 days, or if its constraints
# (read back from the certificate) differ from the names above.
ca_constraints=$($openssl x509 -in ca.crt -noout -ext nameConstraints 2>/dev/null |
  awk 'NR > 2 {print $1}' | paste -sd, - || true)
if [ ! -s ca.key ] || ! $openssl x509 -in ca.crt -noout -checkend 2592000 >/dev/null 2>&1 ||
   [ "$ca_constraints" != "$constraints" ]; then
  [ ! -s ca.key ] || echo new-ca
  $openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout ca.key -out ca.crt -days 825 -subj "/CN=scae-gitlab local CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "nameConstraints=critical,permitted;${constraints//,/,permitted;}" 2>/dev/null
  rm -f gitlab.crt   # a new CA means a new server certificate
fi

# Server certificate: valid 397 days, the most browsers accept. Renewed within 30 days of
# expiry, or when the names it must cover have changed.
san=""
for i in $ips; do san="$san,IP:$i"; done
for n in $dns; do san="$san,DNS:$n"; done
san=${san#,}
current_san=$($openssl x509 -in gitlab.crt -noout -ext subjectAltName 2>/dev/null | tail -n 1 | tr -d ' ' || true)
wanted_san=$(printf '%s' "$san" | sed 's/IP:/IPAddress:/g')
if [ ! -s gitlab.key ] || ! $openssl x509 -in gitlab.crt -noout -checkend 2592000 >/dev/null 2>&1 ||
   [ "$(printf '%s' "$current_san" | tr ',' '\n' | sort | tr '\n' ',')" != \
     "$(printf '%s' "$wanted_san" | tr ',' '\n' | sort | tr '\n' ',')" ]; then
  $openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout gitlab.key -out gitlab.csr -subj "/CN=$GITLAB_HOST" 2>/dev/null
  printf '%s\n' "subjectAltName=$san" "extendedKeyUsage=serverAuth" \
    "keyUsage=critical,digitalSignature" "basicConstraints=critical,CA:FALSE" > gitlab.ext
  $openssl x509 -req -in gitlab.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days 397 -extfile gitlab.ext -out gitlab.crt 2>/dev/null
  rm -f gitlab.csr gitlab.ext
  echo renewed
fi
# Certificates are public; only the keys stay private. (The runner reads ca.crt as a root
# user without capabilities, which can't read another user's 0600 file.)
chmod 644 ca.crt gitlab.crt
EOF

for f in ca.crt gitlab.crt gitlab.key; do
  [ -s "$tls_dir/$f" ] || die "the certificate step didn't create .secrets/tls/$f"
done
