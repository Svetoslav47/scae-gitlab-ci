# GitLab Omnibus settings, applied on every container start.
# Values that differ per machine come from the environment (set in compose.yaml from .env).

external_url ENV.fetch('GITLAB_EXTERNAL_URL')
gitlab_rails['gitlab_shell_ssh_port'] = ENV.fetch('GITLAB_SSH_PORT').to_i
