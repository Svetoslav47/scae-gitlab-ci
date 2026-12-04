# GitLab Omnibus settings, applied on every container start.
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

# ---------------------------------------------------------------------------------------
# Memory: tuned for a small team on a host with 8 GB RAM shared with other services.
# Based on GitLab's "Running GitLab in a memory-constrained environment" guide.
# Measurements before and after: docs/memory/. Raise the first two on a bigger host.
# ---------------------------------------------------------------------------------------

# Puma serves the web UI and API. By default it runs a master plus one worker process per
# CPU, each a full copy of the Rails app (~0.6-1 GB). 0 = "single mode": one process
# serving requests on threads. Costs: no parallelism across CPUs for Ruby code, and no
# zero-downtime restarts. Fine for a handful of users.
puma['worker_processes'] = ENV.fetch('PUMA_WORKER_PROCESSES', '0').to_i

# Sidekiq runs background jobs (pipeline processing, mail, housekeeping). Fewer threads
# mean fewer jobs in parallel and fewer database connections. The default is 20.
sidekiq['concurrency'] = ENV.fetch('SIDEKIQ_CONCURRENCY', '10').to_i

# Built-in monitoring: Prometheus plus exporters for the node, Redis, PostgreSQL and GitLab
# itself, and Sidekiq's metrics server. Useful at scale, but a cost a small instance
# shouldn't pay by default. In production, scrape GitLab from an external Prometheus.
prometheus_monitoring['enable'] = false
sidekiq['metrics_enabled'] = false

# The Kubernetes agent server. Nothing here deploys to Kubernetes.
gitlab_kas['enable'] = false

# jemalloc returns freed memory to the OS after 1 s instead of holding it for reuse.
# Slightly more CPU for allocation; noticeably lower steady-state memory for Ruby and Gitaly.
gitlab_rails['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000'
}
gitaly['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000',
  # At most 2 git processes started at the same time.
  'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'
}

# Cap concurrent pushes and SSH clones per repository, so a burst of Git traffic can't
# start an unbounded number of git processes.
gitaly['configuration'] = {
  concurrency: [
    { 'rpc' => '/gitaly.SmartHTTPService/PostReceivePack', 'max_per_repo' => 3 },
    { 'rpc' => '/gitaly.SSHService/SSHUploadPack', 'max_per_repo' => 3 }
  ]
}
