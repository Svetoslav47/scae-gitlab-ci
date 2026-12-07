# Design decisions and trade-offs

The reasoning behind each choice, in full. Back to the [README](../README.md).

**Architecture**

- **The official Omnibus image, one container for all of GitLab.** It's GitLab's documented way to run in Docker. Splitting PostgreSQL and Redis into their own containers adds moving parts and memory overhead without any benefit on one 8 GB host. It becomes worth it with high availability or managed databases.
- **Docker executor, not shell.** Every job gets a fresh container with its own limits and nothing left over from the last job. A shell executor would run jobs directly in the Runner's environment, with no isolation between them.
- **Bash, `curl` and `jq`, wrapped in `make`.** For one host, this is enough and easy to read. Ansible or Terraform would add tooling for a newcomer without adding anything here.

**Networking**

- **The Runner and CI jobs reach GitLab as `https://gitlab:8929`; your browser uses `https://localhost:8929`.** The certificate covers both names. Inside a container, `localhost` is the container itself. The Runner's `url` and `clone_url` therefore use the Compose service name, and jobs join the fixed `scae-gitlab` network (`network_mode`) so that name resolves for them too.
- **GitLab listens inside the container on the same port it advertises (`8929`).** GitLab derives its listening port from `external_url`. Publishing `8929:80` would leave the advertised and real ports out of step, which breaks clone URLs and redirects.
- **Ports are bound to `127.0.0.1`** by default, so the instance isn't reachable from the network until `GITLAB_BIND_ADDRESS` says so.

**HTTPS**

- **HTTPS with a local CA, even on localhost.** The task asks for the practices of a real server, and a real server doesn't send passwords and tokens in plain text. HTTPS on localhost also means the Runner, CI jobs and Git all run with certificate checks on, exactly as in production, so nothing has to be switched on later. The cost is a browser warning, or trusting the CA once.
- **The CA is name-constrained.** Asking people to trust a self-made CA is normally risky, because it could sign a certificate for any website. This one can only sign for the names this setup uses, which is what makes trusting it reasonable. The cost: a new `GITLAB_HOST` needs a new CA.
- **OpenSSL runs inside the GitLab image.** `tls.sh` reads certificates back with `openssl x509 -ext`, which macOS's LibreSSL doesn't have, and OpenSSL versions differ between Linux distributions. The GitLab image is already on every machine running this setup and bundles OpenSSL 3, so the certificates come out the same everywhere.

**Configuration**

- **GitLab settings live in `config/` in git**: `base.rb` has what the setup needs to work, `gitlab.rb` loads it and adds the tuning. They're loaded through `GITLAB_OMNIBUS_CONFIG` on every start. The alternatives are a long environment string, or editing files inside the volume where changes aren't reviewable. The `config/` folder is mounted, not the file: a single-file mount keeps showing the old file after an editor saves by replacing it.
- **Versions in `compose.yaml`, per-machine settings in `.env`.** Versions are the same for everyone and change through git, which a `git pull` delivers and Renovate can update. `.env` holds only what legitimately differs between machines.
- **Settings that live inside a volume are reconciled by fingerprint.** GitLab reads `config/*.rb` only when it starts. The Runner's `config.toml` is written once by `register`; it holds the token, so it can't be in git. Both record a fingerprint of the settings they were made with, so `make up` can tell when `.env` or the config files have changed, and restart or re-register only then. The trade-off: GitLab writes the fingerprint when it reads the files at start, before applying them. If applying fails, GitLab doesn't become healthy, `make up` stops there, and the logs say why. Nothing is silently half-applied.
- **Instance settings are enforced through the API on every `make up`.** They live in GitLab's database, not in `gitlab.rb`. Enforcing them each run means a change made by hand in the Admin area is put back. That's deliberate: the repository is the source of truth.
- **`/home/gitlab-runner` is a tmpfs.** The Runner image declares it as a volume. Nothing in it needs to persist, and without the tmpfs every re-creation of the container leaves an orphaned anonymous volume behind.

**CI jobs**

- **Pull policy `always`.** `if-not-present` is faster, but on a shared runner it lets a job run a private image another job pulled, without having the credentials. It also means a tag like `node:26-alpine` never gets updates. The cost is one registry request per job; a pull-through cache removes it in production.

**Checking it**

- **Readiness means the sign-in page loads, not that the container is "healthy".** GitLab's built-in health check turns green slightly before the web app answers, so the scripts wait for the page itself.
- **`verify` runs a new pipeline instead of trusting the "online" badge.** GitLab marks a runner online if it checked in recently, so a runner stopped a minute ago still shows as online. A pipeline that actually passes is the only proof the Runner works now. For the same reason, `make up` asks the Runner to contact GitLab (`gitlab-runner verify`) rather than reading the badge.
