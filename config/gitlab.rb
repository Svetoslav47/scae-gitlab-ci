# GitLab Omnibus settings, applied on every container start: the basics, then the tuning.
from_file '/scae-config/base.rb'

# Sign-in through Keycloak, only when the optional SSO example is on (compose.sso.yaml).
if ENV['SCAE_SSO_ISSUER']
  from_file '/scae-config/sso.rb'
else
  File.delete('/etc/gitlab/trusted-certs/scae-local-ca.crt') if File.exist?('/etc/gitlab/trusted-certs/scae-local-ca.crt')
end

# ---------------------------------------------------------------------------------------
# Memory: tuned for a small team on a host with 8 GB RAM shared with other services.
# Based on GitLab's "Running GitLab in a memory-constrained environment" guide.
# Measurements before and after: docs/memory/. Raise the first two on a bigger host.
# ---------------------------------------------------------------------------------------

# Puma serves the web UI and API. By default it runs a master plus several worker
# processes (GitLab picks the number from the CPUs and memory: 2 on the 4-CPU, 8 GB test VM),
# each a full copy of the Rails app (~0.5-1 GB). 0 = "single mode": one process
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
