# Self-hosted GitLab CE + GitLab Runner

A self-hosted GitLab CE instance and a GitLab Runner, defined with Docker Compose, plus a demo project whose CI pipeline runs on that Runner. One command builds it all from nothing; another checks that it works.

> **Status: phase 3 of the plan.** Setup and checks are fully automated, and the stack is tuned and capped for an 8 GB host. Not done yet: security hardening.

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Versions are pinned in `.env`, never `latest`, so every machine runs the same thing and upgrades are deliberate.

## Requirements

- Docker Engine with the Compose v2 plugin (`docker compose version`).
- `make`, `curl`, `git`, `jq`, `openssl`. On Ubuntu: `sudo apt install make curl git jq openssl`. macOS ships all of them.
- About 4 GB of RAM free for Docker. Tuned GitLab runs at about 2.2 GB and is capped at 4 GB; see [Memory](#memory-tuned-for-an-8-gb-host).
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
| `make measure LABEL=…` | Measures memory the same way every time and writes `docs/memory/LABEL.md`. Restarts GitLab; takes about 8 minutes. |
| `make status` / `make logs` | Container state and health / follow the logs. |
| `make down` | Stops and removes the containers. **Data is kept.** |
| `make destroy` | Deletes containers **and all data**. Asks for confirmation. |
| `make purge` | `destroy`, plus removes the images this setup pulled (about 6 GB). |

## What `make up` does

[`scripts/bootstrap.sh`](scripts/bootstrap.sh), step by step:

1. **`.env`:** if it's missing, copies `.env.example` and fills in a random root password. That's the only secret a person needs, and it never leaves this machine.
2. **Start:** `docker compose up -d --wait`, then waits until GitLab's sign-in page loads. If `config/gitlab.rb` has changed since GitLab started, restarts GitLab to apply it. GitLab records a fingerprint of the file each time it applies it, so `make up` can tell.
3. **Admin API token:** creates one through the Rails console inside the container, so no password or clicking is involved. It's stored in `.secrets/admin-token` (git-ignored, mode 600), expires after 7 days, and is replaced automatically when it stops working.
4. **Runner:** if the Runner already has a registration that GitLab still accepts, and it was made with the current settings (job limits from `.env`), it's kept. Otherwise, a new instance runner is created through the API (`POST /user/runners`) and registered with its `glrt-` authentication token. That's the current registration flow. The old shared registration tokens are deprecated, though a self-hosted instance still accepts them by default.
5. **Demo project:** creates `root/scae-demo` if needed. If the files in `demo-project/` differ from `main` in GitLab, it pushes them as a new commit, which starts a pipeline. The token goes to `git` through environment variables, not the URL, so it never appears in the process list or a saved remote.
6. **Pipeline:** waits for the pipeline of the pushed commit (or the latest one, if nothing was pushed) and fails if it doesn't pass.

The demo pipeline ([`demo-project/.gitlab-ci.yml`](demo-project/.gitlab-ci.yml)) has two stages: `test` runs the unit tests with Node's built-in test runner, and `build` produces `dist/report.txt` as an artifact. The `test` job also prints the memory and CPU limits its container runs under, so every job log shows the Runner's caps at work.

## Memory: tuned for an 8 GB host

The task: the host has 8 GB of RAM, **shared with other services**. So the goal isn't only "GitLab fits", but also "GitLab and its CI jobs can't take memory the other services need".

### Results

Measured with `make measure` in an 8 GB Ubuntu 24.04 VM (Colima on Apple Silicon), 5 minutes after GitLab became ready, then while a pipeline ran. Full reports: [`docs/memory/1-default.md`](docs/memory/1-default.md) and [`docs/memory/2-tuned.md`](docs/memory/2-tuned.md).

| GitLab container | Default settings | Tuned | Change |
|---|---:|---:|---:|
| Idle | 3,599 MiB | 2,210 MiB | **−39%** |
| Peak while a pipeline runs | 3,838 MiB | 2,400 MiB | **−37%** |

Where it went, per component inside the GitLab container (PSS, idle):

| Component | Default | Tuned | What changed |
|---|---:|---:|---|
| Puma (web UI and API) | 1,630 MiB | 975 MiB | Master + 2 workers → one process |
| Prometheus + exporters | 399 MiB | 0 | Turned off |
| PostgreSQL | 317 MiB | 155 MiB | Fewer app processes → fewer connections (48 → 27 processes) |
| KAS (Kubernetes agent) | 68 MiB | 0 | Turned off |
| Sidekiq (background jobs) | 1,022 MiB | 987 MiB | 20 → 10 threads; barely smaller, because most of it is the Rails app itself |
| Gitaly (Git storage) | 321 MiB | 303 MiB | jemalloc decay, spawn limits |

PSS (proportional set size) splits memory shared between processes fairly. With RSS, PostgreSQL's shared buffers would be counted once for each of its processes.

### What was changed, and what it costs

All in [`config/gitlab.rb`](config/gitlab.rb), following GitLab's guide for memory-constrained environments:

| Setting | Saves | Cost |
|---|---|---|
| Puma in single mode (`PUMA_WORKER_PROCESSES=0`) | ~650 MiB | Ruby code runs on one CPU core, so the UI is slower under many concurrent users. No zero-downtime restarts. |
| Sidekiq concurrency 20 → 10 | Fewer DB connections | Background jobs queue up sooner during bursts. |
| Prometheus and exporters off | ~400 MiB | No built-in metrics. In production, scrape GitLab from an external Prometheus. |
| KAS off | ~70 MiB | No GitLab agent for Kubernetes. |
| jemalloc returns freed memory after 1 s | Lower steady state | Slightly more CPU on allocation. |
| Gitaly: at most 2 git processes spawned at once, 3 concurrent pushes/clones per repo | Bounded spikes | Bursts of Git traffic wait briefly. |

On a bigger host, raise `PUMA_WORKER_PROCESSES`, `SIDEKIQ_CONCURRENCY` and `GITLAB_MEMORY_LIMIT` in `.env`, then run `make up`.

### Hard limits

Tuning lowers typical use; limits guarantee the maximum. Every piece has a cap, so the worst case can be planned for:

| | Typical | Cap | Set by |
|---|---:|---:|---|
| OS and Docker | ~350 MiB | not capped | – |
| GitLab container | ~2.2–2.4 GiB | **4 GiB** | `GITLAB_MEMORY_LIMIT` |
| Runner container | ~20 MiB | **256 MiB** | `compose.yaml` |
| CI jobs | 0 when idle | **2 × 1 GiB** | `RUNNER_CONCURRENT` × `JOB_MEMORY_LIMIT` |
| **Total** | **~2.6 GiB** | **~6.6 GiB** | |
| **Left for other services** (of 7.7 GiB usable) | **~5.1 GiB** | **~1.1 GiB** | |

Swap is turned off beyond each cap (`memswap_limit`, `--docker-memory-swap`), so a capped process can't push the host into swapping instead. If a container reaches its cap, the kernel kills a process inside that container, never one belonging to another service.

The worst case only happens if GitLab is at its cap while two jobs are at theirs. To give other services more guaranteed room, set `RUNNER_CONCURRENT=1` (frees 1 GiB). Jobs also get `JOB_CPUS=1.5` each, so two jobs can't take all 4 cores.

**Why GitLab's cap is 4 GiB and not 3.** Tuned GitLab never went above 2.4 GiB while running. But its first start on an empty volume (database setup, with extra Rails processes running next to Puma and Sidekiq) peaked at 3.2 GiB. Under a 3 GiB cap, that first start got two processes OOM-killed and setup failed. With 4 GiB, a rebuild from nothing peaked at 3.1 GiB with no OOM kills, and so did the restart test.

### Caveats

- Measured with one user and a tiny demo project. Real use, with more users, bigger repositories and many jobs, needs more, which is why the caps leave headroom.
- Job containers aren't in the measurements: the demo's jobs live 1–2 seconds, shorter than a sample. Their memory is bounded by the per-job cap regardless.
- During the tuned run, two unrelated containers were running on the same host. They are noted in the report and don't affect the per-container numbers.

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
- **Settings that live inside a volume are reconciled by fingerprint.** GitLab reads `config/gitlab.rb` only at start, and the Runner's `config.toml` is written once by `register` (it holds the token, so it can't be in git). Both record a fingerprint of the settings they were made with, so `make up` can tell when `.env` or the config file has changed, and restart or re-register only then.
- **`/home/gitlab-runner` is a tmpfs.** The Runner image declares it as a volume. Nothing in it needs to persist, and without the tmpfs every re-creation of the container leaves an orphaned anonymous volume behind.
