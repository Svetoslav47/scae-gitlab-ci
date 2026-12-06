# What this setup needs to work at all: address, SSH port, root password and HTTPS.
# Loaded by gitlab.rb. On its own, it's GitLab with its default memory settings, which is
# what `make measure-baseline` measures against.
# Values that differ per machine come from the environment (set in compose.yaml from .env).

external_url ENV.fetch('GITLAB_EXTERNAL_URL')
gitlab_rails['gitlab_shell_ssh_port'] = ENV.fetch('GITLAB_SSH_PORT').to_i

# Root password for the first start only (when the database is created). It arrives as a
# Compose secret file, not an environment variable; see compose.yaml.
gitlab_rails['initial_root_password'] = File.read('/run/secrets/root_password').strip

# HTTPS with a certificate from the local CA (scripts/tls.sh), delivered as Compose secrets.
# external_url starts with https://, which would otherwise make GitLab try Let's Encrypt;
# that can't work for localhost. In production: a real certificate, from Let's Encrypt or a
# reverse proxy.
nginx['ssl_certificate'] = '/run/secrets/tls_cert'
nginx['ssl_certificate_key'] = '/run/secrets/tls_key'
letsencrypt['enable'] = false
# HSTS would make the browser insist on HTTPS for *every* site on "localhost", whatever the
# port, which breaks other local development servers. Turn it back on in production.
nginx['hsts_max_age'] = 0
