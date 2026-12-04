# Self-hosted GitLab CE + GitLab Runner

A self-hosted GitLab CE instance and a GitLab Runner, defined with Docker Compose, plus a demo project whose CI pipeline runs on that Runner.

> **Status: proof of concept (phase 1).** It works end to end, but the Runner is registered by hand and nothing is tuned or hardened yet. Next: one-command setup, memory tuning for an 8 GB host, security hardening.

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Versions are pinned in `.env`, never `latest`, so every machine runs the same thing and upgrades are deliberate.

## Requirements

- Docker Engine with the Compose v2 plugin (`docker compose version`).
- About 5 GB of RAM free for Docker. Untuned, GitLab uses about 4.1 GB.
- About 7 GB of disk for images, plus room for data.
- Ports `8929` (web) and `2424` (Git over SSH) free on `127.0.0.1`.

Tested on macOS (Apple Silicon) with Colima. Both images are published for `amd64` and `arm64`.

## Setup

### 1. Configure

```sh
cp .env.example .env
# Set GITLAB_ROOT_PASSWORD; for example, paste the output of:
openssl rand -base64 24
```

### 2. Start

```sh
docker compose up -d
```

The first start takes a few minutes while GitLab configures itself. Compose waits until GitLab's container health check passes before it starts the Runner. That check passes slightly before the web app is ready, so wait until the sign-in page loads:

```sh
until curl -sf -o /dev/null http://localhost:8929/users/sign_in; do sleep 5; done
```

Open <http://localhost:8929> and sign in as `root` with the password from `.env`.

### 3. Register the Runner

1. In GitLab, go to **Admin → CI/CD → Runners → Create instance runner**.
2. Tick **Run untagged jobs**, then select **Create runner**.
3. Copy the token, which starts with `glrt-`, and run:

```sh
docker compose exec runner gitlab-runner register --non-interactive \
  --url http://gitlab:8929 --clone-url http://gitlab:8929 \
  --token glrt-REPLACE_ME \
  --executor docker --docker-image alpine:3 \
  --docker-network-mode scae-gitlab
```

Within a few seconds the Runner shows as **Online** under **Admin → CI/CD → Runners**.

### 4. Push the demo project

1. In GitLab, create a blank project named `scae-demo` under `root`, without a README.
2. Push the demo code to it:

```sh
cd demo-project
git init -b main && git add -A && git commit -m "Demo app with CI pipeline"
git push http://localhost:8929/root/scae-demo.git main   # user root, password from .env
```

The push starts a pipeline: `test` runs the unit tests, and `build` produces `dist/report.txt` as an artifact. Follow it under **Build → Pipelines**.

## Where the data lives

Everything that has to survive lives in named Docker volumes, so `docker compose down` followed by `docker compose up -d` keeps all of it:

| Volume | Holds |
|---|---|
| `scae-gitlab_gitlab-config` | `/etc/gitlab`, including **`gitlab-secrets.json`**, which decrypts CI variables and tokens in the database. Losing it while keeping the data makes those unreadable. |
| `scae-gitlab_gitlab-data` | Repositories, the PostgreSQL database (users, pipeline history), uploads, artifacts |
| `scae-gitlab_gitlab-logs` | Logs |
| `scae-gitlab_runner-config` | The Runner's `config.toml` and its authentication token |

## Teardown

Everything this project creates is either labelled with the Compose project `scae-gitlab` or, for the Runner's CI job caches, `com.gitlab.gitlab-runner.managed=true`.

```sh
# Stop. Keeps all data; `docker compose up -d` brings it back.
docker compose down

# Delete all data: GitLab, the Runner registration and CI caches.
docker compose down -v
docker container rm -f $(docker container ls -aq --filter label=com.gitlab.gitlab-runner.managed=true) 2>/dev/null
docker volume rm $(docker volume ls -q --filter label=com.gitlab.gitlab-runner.managed=true) 2>/dev/null

# Also remove the images (about 6 GB).
docker image rm gitlab/gitlab-ce:19.6.2-ce.0 gitlab/gitlab-runner:alpine-v19.6.2 \
  registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:$(uname -m | sed 's/aarch64/arm64/')-v19.6.2 \
  node:26-alpine
```

`docker image ls` shows the exact helper image tag if the one above doesn't match your machine.

## Decisions so far

- **The Runner and CI jobs reach GitLab as `http://gitlab:8929`; your browser uses `http://localhost:8929`.** Inside a container, `localhost` is the container itself. The Runner's `url` and `clone_url` therefore use the Compose service name, and jobs join the fixed `scae-gitlab` network (`network_mode`) so that name resolves for them too.
- **GitLab listens inside the container on the same port it advertises (`8929`).** GitLab derives its listening port from `external_url`. Publishing `8929:80` would leave the advertised and real ports out of step, which breaks clone URLs and redirects.
- **GitLab settings live in `config/gitlab.rb` in git**, loaded through `GITLAB_OMNIBUS_CONFIG` on every start, rather than in a long environment string or by editing files inside the volume.
- **Ports are bound to `127.0.0.1`**, so the instance isn't reachable from the network.
- **`/home/gitlab-runner` is a tmpfs.** The Runner image declares it as a volume. Nothing in it needs to persist, and without the tmpfs every re-creation of the container leaves an orphaned anonymous volume behind.
