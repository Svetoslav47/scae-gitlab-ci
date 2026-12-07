# Self-hosted GitLab CE + GitLab Runner

GitLab CE and a GitLab Runner on Docker Compose, tuned for a shared 8 GB host, with a demo project whose pipeline runs on that Runner. One command builds it all from nothing (`make up`); another proves that it works (`make verify`).

![make up, then make verify, on an empty machine](docs/demo.gif)

<sub>A real run on an empty machine, shortened and at 1.5× speed; it took 3½ minutes with the images already downloaded. Replay it in a terminal: `asciinema play docs/demo.cast`.</sub>

| The demo pipeline, run on the Runner | The Runner, online |
|---|---|
| ![The demo project's pipeline: test and build passed](docs/screenshots/pipeline.png) | ![Admin → Runners: the instance runner, online](docs/screenshots/runner.png) |

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Both were the latest releases when this was written. They're pinned in `compose.yaml`, never `latest`, and Renovate proposes updates ([Upgrades](#upgrades)).

## Quick start

You need Docker with Compose (8 GB of memory and 4 CPUs for Docker), and `make`, `git`, `curl`, `jq`, `openssl` and `ssh`. Details per OS: [Requirements](docs/operations.md#requirements).

```sh
git clone https://github.com/Svetoslav47/scae-gitlab-ci.git ~/scae-gitlab-ci
cd ~/scae-gitlab-ci
make up && make verify
```

About 6 minutes on an empty machine, half of it downloading images. Then:

- GitLab is at <https://localhost:8929>. Sign in as `root`, with the password from `cat .secrets/root-password`.
- The Runner is registered and online, and the project `root/scae-demo` has a passed pipeline.
- `make verify` has checked the definition of done and the security settings, and run a fresh pipeline.

The browser warns about the certificate once, because it comes from a local CA that `make up` created. Accept it, or [trust the CA](docs/security.md#https-in-the-browser). On macOS with Colima, keep the clone under your home folder: Colima's VM can't see other folders, and `make up` says so if it can't.

**From a bare Ubuntu VM**, with nothing installed, this one paste installs Docker and the tools, then runs it:

```sh
sudo apt-get update && sudo apt-get install -y make curl git jq openssl openssh-client \
  && curl -fsSL https://get.docker.com | sudo sh \
  && sudo usermod -aG docker "$USER" \
  && git clone https://github.com/Svetoslav47/scae-gitlab-ci.git ~/scae-gitlab-ci \
  && cd ~/scae-gitlab-ci \
  && sg docker -c "make up && make verify"
```

## At a glance

| Requirement | How it's met | Proof |
|---|---|---|
| Latest versions, kept up to date | Pinned tags, Renovate pull requests, an upgrade runbook | [Upgrades](#upgrades) |
| Docker Compose | One `compose.yaml`; everything per machine is in `.env` | [`compose.yaml`](compose.yaml), [`.env.example`](.env.example) |
| Tuned for a shared 8 GB host | GitLab idles at 2.2 GiB instead of 3.4 GiB (−37%); every container and CI job has a hard memory cap | [Memory](#memory), measured in [`docs/memory/`](docs/memory/) |
| Security | HTTPS, tokens-only Git, no sign-up, sandboxed CI jobs, allowed images only | 12 security checks in `make verify`, one of them inside a real CI job |
| CI pipelines | A demo project with a two-stage pipeline, run on the Runner | `make verify` runs a fresh pipeline |
| Reproducible | `git clone` + `make up`, no manual steps | Run on an empty machine ([testing](docs/testing.md)) |
| Persistent | Named volumes | `make verify-restart` (down/up) and `make verify-backup` (delete everything, restore) |
| SSO (optional extra) | Keycloak, "Sign in with Keycloak" over OpenID Connect | `make verify-sso`, a real sign-in and a disabled user locked out ([SSO](#sso-optional)) |

## Commands

| Command | What it does |
|---|---|
| `make up` | Builds or repairs everything: containers, the Runner, the demo project and its pipeline. Safe to run any time. |
| `make verify` | Checks the definition of done and the security settings, and runs a fresh pipeline. |
| `make verify-restart` | The same around `docker compose down` + `up`, comparing users, repository, pipelines, Runner and artifacts. |
| `make backup` / `make restore` | Back up to `backups/`, or restore the newest backup (asks first). |
| `make verify-backup` | Backs up, **deletes all data**, restores, and checks nothing was lost (asks first). |
| `make measure LABEL=…` / `make measure-baseline` | Measures memory, tuned or with GitLab's defaults, into `docs/memory/`. |
| `make sso` / `make verify-sso` / `make sso-off` | The optional [SSO example](#sso-optional). |
| `make status` / `make logs` | Container state / follow the logs. |
| `make down` / `make destroy` / `make purge` | Stop (data kept) / delete all data / also remove the images. |

Settings that differ between machines (address, ports, memory tuning, CI job limits) are in `.env`, created from [`.env.example`](.env.example), where each one is explained. After a change, `make up` applies it. How to clone, push, add users and allow more CI images: [Using it](docs/operations.md#using-it).

## Memory

The host has 8 GB **shared with other services**, so the goal is both "GitLab fits" and "GitLab and its jobs can't take the memory other services need". Measured with `make measure-baseline` (GitLab's defaults) and `make measure` (tuned), in the same 8 GB VM:

| GitLab container | Default settings | Tuned | Change |
|---|---:|---:|---:|
| Idle | 3,514 MiB | 2,212 MiB | **−37%** |
| Peak while a pipeline runs | 3,810 MiB | 2,326 MiB | **−39%** |
| Whole Docker host, idle | 3,869 MiB | 2,674 MiB | **1.2 GiB** freed for other services |

What changed, in [`config/gitlab.rb`](config/gitlab.rb), following GitLab's guide for memory-constrained environments:

| Setting | Saves | Cost |
|---|---|---|
| Puma in single mode | ~590 MiB | The UI is slower under many concurrent users; no zero-downtime restarts |
| Prometheus and exporters off | ~320 MiB | No built-in metrics; scrape from outside in production |
| Sidekiq 20 → 10 threads | ~110 MiB | Background jobs queue sooner in bursts |
| KAS off | ~70 MiB | No GitLab agent for Kubernetes |
| jemalloc decay, Gitaly limits | Bounded spikes | Slightly more CPU; Git bursts wait briefly |

**Hard caps** guarantee the worst case: GitLab 4 GiB, the Runner 256 MiB, and 2 CI jobs at 1 GiB and 1.5 CPUs each, none of them allowed to swap. That's at most about 6.7 GiB with the OS, and about 5 GiB left for other services in normal use. GitLab's cap is 4 GiB, not 3, because its very first start peaks at 3.2 GiB; under 3 GiB it was OOM-killed ([measurement](docs/memory/first-start.md)). Per-component numbers, all caps, and why GitLab has no CPU cap: [docs/memory](docs/memory/README.md).

## Security

Hardened as a real server would be, though it only listens on `127.0.0.1` by default. Each ✓ is checked by `make verify`.

| Risk | What this setup does |
|---|---|
| GitLab exposed to the network | Ports on `127.0.0.1` by default ✓, public sign-up off ✓, projects private by default, patches arrive as Renovate pull requests |
| Credentials sniffed in transit | HTTPS only, plain HTTP refused ✓; the Runner, jobs and scripts verify the certificate ✓ |
| Secrets leaking | Kept in `.secrets/` (git-ignored, mode 600); the root password as a Compose secret, not an environment variable ✓; tokens never in command-line arguments |
| Weak ways in | Git over HTTPS takes tokens only ✓, SSH keys only ✓, no shared runner registration tokens ✓ |
| A malicious CI job | Unprivileged, no Docker socket, `no-new-privileges`, no `NET_RAW` ✓, tested from inside a real job |
| Untrusted images | Only images on an allow-list run ✓; pull policy fixed to `always` |
| A job exhausting the host | Memory cap without swap ✓, CPU cap, job count and time limits |
| The Runner's Docker socket | Root-equivalent; the Runner container is read-only with no capabilities. **Accepted here**: in production the Runner gets its own VM |

**Before production:**
- the Runner on its own (or autoscaled) VMs;
- a real certificate with HSTS;
- two-factor authentication and SSO;
- SMTP;
- images pinned by digest;
- scheduled, encrypted, off-site backups;
- a registry pull-through cache;
- egress rules for jobs;
- external monitoring.

The full risk analysis, and how to trust the local CA in a browser: [docs/security.md](docs/security.md).

## Data, backups and upgrades

**Persistence.** Repositories, the database (users, pipeline history), GitLab's secrets and the Runner's registration live in named volumes, so `make down` + `make up` keeps everything; `make verify-restart` proves it. Only `make destroy` deletes them. Details: [Where the data lives](docs/operations.md#where-the-data-lives).

**Backups.** `make backup` saves GitLab's data together with what `gitlab-backup` leaves out, `gitlab-secrets.json` and the SSH host keys, plus the Runner's registration. Without the secrets, a restored GitLab can't decrypt CI variables or tokens. `make verify-backup` deletes everything, restores, and checks an encrypted CI variable decrypts. Details: [Backup and restore](docs/operations.md#backup-and-restore).

### Upgrades

[Renovate](renovate.json) opens one pull request that bumps GitLab and the Runner together, and holds major versions for approval. Nothing merges automatically: GitLab's database migrations can't be undone. To upgrade:

1. `make backup`.
2. Check GitLab's [upgrade path](https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/) for required stops.
3. Merge the pull request.
4. `make up`, then `make verify`.

The full runbook, including background migrations between stops: [Upgrades](docs/operations.md#upgrades).

## SSO (optional)

An optional extra, for teams planning SSO: `make sso` adds Keycloak and a **Keycloak** button on GitLab's sign-in page. It's off by default and `compose.yaml` doesn't change; `make sso-off` removes it again.

```sh
make sso         # ~3 minutes; also works as the very first command
make verify-sso  # 12 checks, including a real sign-in and a disabled user locked out
```

![Keycloak's sign-in page, with SCAE's logo and a rocket's flight at dusk](docs/screenshots/sso.png)

Sign in as `alice` with the password from `cat .secrets/sso/demo-password`; GitLab creates her account on first sign-in. Disable her in Keycloak and she can't sign in to GitLab any more. It uses OpenID Connect with PKCE, accounts are linked to Keycloak's user ID, the realm is defined in code, and Keycloak adds about 0.5 GiB. Walkthrough, how it works and its limits (group mapping needs GitLab Premium): [docs/sso.md](docs/sso.md).

## Design decisions

- **The official Omnibus image**, one container for all of GitLab: GitLab's documented way, and splitting out PostgreSQL and Redis gains nothing on one 8 GB host.
- **Docker executor**: every job in a fresh, capped container, unlike a shell executor.
- **HTTPS with a local, name-constrained CA, even on localhost**: certificate checks are on everywhere, as in production. The CA can only sign for this setup's names, so trusting it is low-risk.
- **The repository is the source of truth**: GitLab's settings live in `config/` in git, and instance settings are enforced through the API on every `make up`.
- **Pull policy `always`**: otherwise a job could run a private image another job pulled.
- **`make verify` runs a real pipeline** instead of trusting the Runner's "online" badge.
- **Bash, `curl` and `jq`, wrapped in `make`**: enough for one host, and readable without extra tooling.

Each with its trade-offs: [docs/decisions.md](docs/decisions.md).

## Teardown

```sh
make down      # stop; all data kept
make destroy   # delete all data (asks first); .env and backups/ are kept
make purge     # destroy, and also remove the images (about 6 GB)
```

If you trusted the local CA, remove it too: [Teardown in docs/operations.md](docs/operations.md#teardown).

## How this was tested

On an empty machine, with a new 8 GB VM and a fresh clone: `make up` in 6 minutes, `make verify` and `make verify-restart` passing, and 0 OOM kills. On a bare Ubuntu VM without Docker, the one-paste snippet above passed in 9½ minutes. `make sso` as the first command took 8½ minutes, and its checks passed. The key checks were also run against a deliberately broken setup, to show they fail when they should. Details: [docs/testing.md](docs/testing.md).
