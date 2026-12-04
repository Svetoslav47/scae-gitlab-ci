# Self-hosted GitLab CE + GitLab Runner

A self-hosted GitLab CE instance and a GitLab Runner, defined with Docker Compose, plus a demo project whose CI pipeline runs on that Runner. One command builds it all from nothing; another checks that it works.

> **Status: phase 2 of the plan.** Setup and checks are fully automated. Not done yet: memory tuning for an 8 GB host and security hardening.

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Versions are pinned in `.env`, never `latest`, so every machine runs the same thing and upgrades are deliberate.

## Requirements

- Docker Engine with the Compose v2 plugin (`docker compose version`).
- `make`, `curl`, `git`, `jq`, `openssl`. On Ubuntu: `sudo apt install make curl git jq openssl`. macOS ships all of them.
- About 5 GB of RAM free for Docker. Untuned, GitLab uses about 4.1 GB.
- About 7 GB of disk for images, plus room for data.
- Ports `8929` (web) and `2424` (Git over SSH) free on `127.0.0.1`.

Tested on macOS (Apple Silicon) with Colima. Both images are published for `amd64` and `arm64`.

## Quick start

```sh
git clone <this repo> && cd scae-gitlab-ci
make up
```

On a clean machine this takes about 2 to 3 minutes after the images are downloaded. When it finishes:

- GitLab is at <http://localhost:8929>. Sign in as `root` with `GITLAB_ROOT_PASSWORD` from `.env`.
- The Runner is registered and online (**Admin → CI/CD → Runners**).
- The project `root/scae-demo` exists, and its first pipeline has passed.

To check everything at any time:

```sh
make verify           # definition of done, plus a fresh pipeline
make verify-restart   # the same, around a docker compose down + up
```

## Commands

| Command | What it does |
|---|---|
| `make up` | Starts everything, registers the Runner, creates and pushes the demo project, waits for its pipeline. Safe to run again: it skips what already exists and repairs what is broken. |
| `make verify` | Checks every definition-of-done item, then runs a new pipeline and waits for it to pass. Exits non-zero on any failure. |
| `make verify-restart` | Like `verify`, but also runs `docker compose down` and `up` in between. Checks that users, the repository, pipeline history and the Runner are unchanged. |
| `make status` / `make logs` | Container state and health / follow the logs. |
| `make down` | Stops and removes the containers. **Data is kept.** |
| `make destroy` | Deletes containers **and all data**. Asks for confirmation. |
| `make purge` | `destroy`, plus removes the images this setup pulled (about 6 GB). |

## What `make up` does

[`scripts/bootstrap.sh`](scripts/bootstrap.sh), step by step:

1. **`.env`:** if it's missing, copies `.env.example` and fills in a random root password. That's the only secret a person needs, and it never leaves this machine.
2. **Start:** `docker compose up -d --wait`, then waits until GitLab's sign-in page loads.
3. **Admin API token:** creates one through the Rails console inside the container, so no password or clicking is involved. It's stored in `.secrets/admin-token` (git-ignored, mode 600), expires after 7 days, and is replaced automatically when it stops working.
4. **Runner:** if the Runner already has a registration that GitLab still accepts, it's kept. Otherwise, a new instance runner is created through the API (`POST /user/runners`) and registered with its `glrt-` authentication token. That's the current registration flow. The old shared registration tokens are deprecated, though a self-hosted instance still accepts them by default.
5. **Demo project:** if `root/scae-demo` doesn't exist, it's created and the contents of `demo-project/` are pushed. The token goes to `git` through environment variables, not the URL, so it never appears in the process list or a saved remote.
6. **Pipeline:** waits for the project's latest pipeline and fails if it doesn't pass.

The demo pipeline ([`demo-project/.gitlab-ci.yml`](demo-project/.gitlab-ci.yml)) has two stages: `test` runs the unit tests with Node's built-in test runner, and `build` produces `dist/report.txt` as an artifact.

## Where the data lives

Everything that has to survive lives in named Docker volumes, so `make down` followed by `make up` keeps all of it:

| Volume | Holds |
|---|---|
| `scae-gitlab_gitlab-config` | `/etc/gitlab`, including **`gitlab-secrets.json`**, which decrypts CI variables and tokens in the database. Losing it while keeping the data makes those unreadable. |
| `scae-gitlab_gitlab-data` | Repositories, the PostgreSQL database (users, pipeline history), uploads, artifacts |
| `scae-gitlab_gitlab-logs` | Logs |
| `scae-gitlab_runner-config` | The Runner's `config.toml` and its authentication token |

Plain `docker compose down` keeps these volumes. Only `down -v`, which `make destroy` runs, deletes them.

## Teardown

```sh
make down      # stop; all data kept
make destroy   # delete all data (asks first); .env is kept
make purge     # destroy + remove the images
rm .env        # forget the root password too
```

Everything this setup creates can be found by label. Compose resources carry the project name `scae-gitlab`. Containers and cache volumes created by CI jobs carry `com.gitlab.gitlab-runner.managed=true`, which is how `destroy` finds them; they aren't part of the Compose project.

## Decisions so far

- **The Runner and CI jobs reach GitLab as `http://gitlab:8929`; your browser uses `http://localhost:8929`.** Inside a container, `localhost` is the container itself. The Runner's `url` and `clone_url` therefore use the Compose service name, and jobs join the fixed `scae-gitlab` network (`network_mode`) so that name resolves for them too.
- **GitLab listens inside the container on the same port it advertises (`8929`).** GitLab derives its listening port from `external_url`. Publishing `8929:80` would leave the advertised and real ports out of step, which breaks clone URLs and redirects.
- **GitLab settings live in `config/gitlab.rb` in git**, loaded through `GITLAB_OMNIBUS_CONFIG` on every start, rather than in a long environment string or by editing files inside the volume.
- **Ports are bound to `127.0.0.1`**, so the instance isn't reachable from the network.
- **Readiness means the sign-in page loads, not that the container is "healthy".** GitLab's built-in health check turns green slightly before the web app answers, so the scripts wait for the page itself.
- **`verify` runs a new pipeline instead of trusting the "online" badge.** GitLab marks a runner online if it checked in recently, so a runner stopped a minute ago still shows as online. A pipeline that actually passes is the only proof the Runner works now.
- **Bash, `curl` and `jq`, wrapped in `make`.** For one host, this is enough and easy to read. Ansible or Terraform would add tooling for a newcomer without adding anything here.
- **`/home/gitlab-runner` is a tmpfs.** The Runner image declares it as a volume. Nothing in it needs to persist, and without the tmpfs every re-creation of the container leaves an orphaned anonymous volume behind.
