# Self-hosted GitLab CE + GitLab Runner

A self-hosted GitLab CE instance and a GitLab Runner, defined with Docker Compose, plus a demo project whose CI pipeline runs on that Runner. One command builds it all from nothing; another checks that it works.

> **Status: phase 5 of the plan.** Setup and checks are fully automated; the stack is tuned and capped for an 8 GB host and hardened, with the hardening checked by `make verify`. Tested from a fresh clone on an empty machine.

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Versions are pinned in `compose.yaml`, never `latest`, so every machine runs the same thing, upgrades are deliberate, and a `git pull` brings them along.

## Requirements

- Docker Engine with the Compose v2 plugin (`docker compose version`).
- `make`, `curl`, `git`, `jq`, `openssl`. On Ubuntu: `sudo apt install make curl git jq openssl`. macOS ships all of them.
- About 4 GB of RAM free for Docker. Tuned GitLab runs at about 2.2 GB and is capped at 4 GB; see [Memory](#memory-tuned-for-an-8-gb-host).
- About 7 GB of disk for images, plus room for data.
- Ports `8929` (web) and `2424` (Git over SSH) free on `127.0.0.1` (or the address set as `GITLAB_BIND_ADDRESS`).
- On macOS, the repository somewhere Docker's VM can see. Colima shares only your home folder, and Docker Desktop shares `/Users`, `/Volumes`, `/private` and `/tmp` by default. `make up` checks this first and says so if it can't.

Tested on macOS (Apple Silicon) with Colima. Both images are published for `amd64` and `arm64`.

**Clean-machine test.** A new, empty Colima VM (8 GB, Ubuntu 24.04, no images or volumes) and a fresh `git clone`, following only this README:

| Step | Result |
|---|---|
| Image download (first attempt) | about 2 minutes |
| `make up` | 2 min 25 s, first pipeline passed |
| `make verify-restart` | all checks passed, data survived `down`/`up` |
| `make up` again | nothing changed: runner kept, nothing pushed |
| OOM kills | 0 |
| `make purge` | 0 containers, 0 volumes, 0 networks, 0 images left |

It found one problem, now fixed: cloned outside the home folder, the run failed late with a confusing error, because Colima's VM can't see that folder. `make up` now checks this first and says what to do.

## Quick start

```sh
git clone <this repo> && cd scae-gitlab-ci
make up
```

On a clean machine this takes about 2 to 3 minutes after the images are downloaded. When it finishes:

- GitLab is at <https://localhost:8929>. Sign in as `root` with the password in `.secrets/root-password`.
- The Runner is registered and online (**Admin → CI/CD → Runners**).
- The project `root/scae-demo` exists, and its first pipeline has passed.

The certificate comes from a local certificate authority that `make up` creates, so the browser warns about it the first time. Accept the warning, or trust the CA once (see [HTTPS in the browser](#https-in-the-browser)).

To check everything at any time:

```sh
make verify           # definition of done, plus a fresh pipeline
make verify-restart   # the same, around a docker compose down + up
```

## Commands

| Command | What it does |
|---|---|
| `make up` | Starts everything, registers the Runner, creates and pushes the demo project, waits for its pipeline. Safe to run again: it skips what already exists and repairs what is broken. |
| `make verify` | Checks every definition-of-done item and the security settings (including a probe pipeline that tests the CI job sandbox from inside a job), then runs a new pipeline and waits for it to pass. Exits non-zero on any failure. |
| `make verify-restart` | Like `verify`, but also runs `docker compose down` and `up` in between. Checks that users, the repository, pipeline history and the Runner are unchanged. |
| `make backup` / `make restore` | Back up GitLab's data, secrets and the Runner registration to `backups/`; restore the newest backup (asks first). See [Backup and restore](#backup-and-restore). |
| `make verify-backup` | Backs up, **deletes all data**, restores, and checks that nothing was lost (asks first). About 5 minutes. |
| `make measure LABEL=…` | Measures memory the same way every time and writes `docs/memory/LABEL.md`. Restarts GitLab; takes about 8 minutes. |
| `make status` / `make logs` | Container state and health / follow the logs. |
| `make down` | Stops and removes the containers. **Data is kept.** |
| `make destroy` | Deletes containers **and all data**. Asks for confirmation. |
| `make purge` | `destroy`, plus removes the images this setup pulled (about 6 GB): GitLab, the Runner and its helper, and the CI job images `node:26-alpine` and `alpine:3`. |

## What `make up` does

[`scripts/bootstrap.sh`](scripts/bootstrap.sh), step by step:

1. **Secrets and config:** copies `.env.example` to `.env` if it's missing, and generates a random root password in `.secrets/root-password` (mode 600, git-ignored). It's the only secret a person needs, and it never leaves this machine.
2. **HTTPS:** creates a local certificate authority and GitLab's certificate in `.secrets/tls/` ([`scripts/tls.sh`](scripts/tls.sh)), and renews the certificate 30 days before it expires.
3. **Start:** `docker compose up -d --wait`, then waits until GitLab's sign-in page loads. If `config/gitlab.rb` has changed since GitLab started, restarts GitLab to apply it. GitLab records a fingerprint of the file each time it applies it, so `make up` can tell.
4. **Admin API token:** creates one with `gitlab-rails runner` inside the container, so no password or clicking is involved. It's stored in `.secrets/admin-token` (git-ignored, mode 600), expires after 7 days, and is replaced automatically when it stops working.
5. **Instance settings:** turns off public sign-up, the old runner registration tokens and passwords for Git over HTTPS, and keeps projects private by default. These live in GitLab's database, so they're enforced through the API on every run.
6. **Runner:** if the Runner already has a registration that GitLab still accepts, and it was made with the current settings (job limits and sandbox settings from `.env`), it's kept. Otherwise, a new instance runner is created through the API (`POST /user/runners`) and registered with its `glrt-` authentication token. That's the current registration flow. The old shared registration tokens are deprecated, though a self-hosted instance accepts them by default until step 5 turns them off. Then it checks that the Runner can reach GitLab right now (`gitlab-runner verify`), and removes any leftover runner from earlier registrations.
7. **Demo project:** creates `root/scae-demo` if needed. If the files in `demo-project/` differ from `main` in GitLab, it pushes them as a new commit, which starts a pipeline. The token goes to `git` through environment variables, not the URL, so it never appears in the process list or a saved remote.
8. **Pipeline:** waits for the pipeline of the pushed commit (or the latest one, if nothing was pushed) and fails if it doesn't pass.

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

## Security

The setup is meant to run on a server, so it's hardened as one would be, even though by default it only listens on `127.0.0.1`. Every item marked ✓ is checked by `make verify`, so it's tested rather than only configured.

### Main risks and what addresses them

| Risk | What could happen | What this setup does |
|---|---|---|
| **GitLab exposed to the network** | Password guessing, exploits against an unpatched instance | Ports bound to `127.0.0.1` by default (`GITLAB_BIND_ADDRESS`) ✓. Public sign-up off ✓. New projects private, public visibility restricted to admins. |
| **Credentials readable in transit** | Passwords and tokens sniffed on the wire | HTTPS only; plain HTTP is refused ✓. The Runner, CI jobs and scripts verify the certificate against the local CA and never skip verification ✓. |
| **Secrets leaking from the setup** | Root password or tokens ending up in git, `docker inspect`, logs or the process list | Everything secret is in `.secrets/` (git-ignored, mode 600). The root password reaches GitLab as a Compose secret file, not an environment variable ✓. Tokens never appear in command-line arguments, which any local user can read with `ps`: `git` gets them through the environment, `curl` reads them from a pipe, and `gitlab-runner register` gets its token through the environment. The automation's admin token expires after 7 days. |
| **Weak ways in** | A leaked account password used for `git clone`; a leaked shared registration token used to register a rogue runner, which then receives other projects' jobs and their CI variables | Git over HTTPS accepts tokens only, not account passwords ✓. Shared registration tokens are off ✓; runners are created one by one through the API. |
| **A malicious or compromised CI job** | Anyone who can push can run code on the Runner. A job escaping its container would own the host | Jobs run in containers that are **unprivileged, have no Docker socket, can't gain privileges (`no-new-privileges`) and can't send raw packets (`NET_RAW` dropped)** ✓, tested from inside a real job by the probe pipeline. |
| **Untrusted images** | A job pulls a typosquatted or backdoored image | Only images matching `JOB_ALLOWED_IMAGES` may run ✓; others fail before starting. Pull policy is fixed to `always`, so a job can't run a private image another job pulled, and tags get their updates. |
| **A job exhausting the host** | Memory, CPU or time eaten by one runaway job, starving GitLab and other services | Memory cap without swap ✓, CPU cap, at most `RUNNER_CONCURRENT` jobs, `RUNNER_MAX_TIMEOUT` per job. |
| **The Runner's Docker socket** | The Runner starts job containers through the host's Docker socket. Whoever controls the Runner process controls Docker, which means root on the host. | Jobs never get the socket (above). The Runner container itself has a read-only filesystem, no Linux capabilities and `no-new-privileges`, and runs the official, pinned image. **The remaining risk is accepted here; see below.** Mounting the socket `:ro` wouldn't help: that only makes the socket file read-only, while the API behind it still accepts every command. |
| **Privilege escalation inside GitLab** | A compromised GitLab process gaining root through a setuid binary | `no-new-privileges` on the GitLab container. (Omnibus GitLab itself needs to start as root to run its services.) |

### What's not covered, and what I'd change for production

- **Runner on its own machine.** The Docker socket risk is acceptable when the people who can push code are trusted, but a production Runner belongs on a separate VM, or on autoscaled throwaway VMs (GitLab's docker-autoscaler), so a job escape can't reach GitLab or its data.
- **Process limits for jobs.** The Runner's Docker executor has no setting for the number of processes, so a fork bomb in a job is only limited by its CPU and memory caps. On a dedicated runner host, set `default-ulimits` (`nproc`) in Docker's daemon config.
- **A real certificate** from Let's Encrypt (built into GitLab) or a reverse proxy, with HSTS turned back on.
- **Two-factor authentication** required for admins, and SSO for everyone (planned as an optional extra).
- **Images pinned by digest** as well as by tag, so a re-pushed tag can't change what runs.
- **Scheduled, encrypted, off-site backups**, and a restore test on a spare machine (see [Backup and restore](#backup-and-restore)).
- **A pull-through registry cache** for CI images. With the `always` pull policy, every job asks Docker Hub for the current image, and Docker Hub rate-limits anonymous requests.
- **Network egress rules** for CI jobs. They can currently reach the internet, which most builds need (package downloads).

### HTTPS in the browser

The browser warns about the certificate because it doesn't know the local CA. Accepting the warning is fine for a local setup. To trust the CA instead:

```sh
# macOS
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain .secrets/tls/ca.crt
# Ubuntu (system tools; Firefox and Chrome keep their own stores)
sudo cp .secrets/tls/ca.crt /usr/local/share/ca-certificates/scae-gitlab-ca.crt && sudo update-ca-certificates
```

Trusting it is low-risk: the CA is **name-constrained** to `localhost`, `gitlab` and `127.0.0.0/8`, so even if its key leaked, it couldn't be used to impersonate any real website. HSTS is turned off on purpose: it would make the browser insist on HTTPS for every site on `localhost`, whatever the port, breaking other local development servers.

## Where the data lives

Everything that has to survive lives in named Docker volumes, so `make down` followed by `make up` keeps all of it:

| Volume | Holds |
|---|---|
| `scae-gitlab_gitlab-config` | `/etc/gitlab`, including **`gitlab-secrets.json`**, which decrypts CI variables and tokens in the database. Losing it while keeping the data makes those unreadable. |
| `scae-gitlab_gitlab-data` | Repositories, the PostgreSQL database (users, pipeline history), uploads, artifacts |
| `scae-gitlab_gitlab-logs` | Logs |
| `scae-gitlab_runner-config` | The Runner's `config.toml` and its authentication token |

Secrets live on the host, in `.secrets/` (git-ignored, mode 600): the root password, the local CA and GitLab's certificate, and the automation's admin token.

Plain `docker compose down` keeps these volumes. Only `down -v`, which `make destroy` runs, deletes them.

## Backup and restore

```sh
make backup                                  # while GitLab runs
make restore                                 # the newest backup (asks first)
make restore BACKUP=backups/20261206-185049  # a specific one
make verify-backup                           # proves it: backup, delete everything, restore, compare
```

Measured here: a backup takes about 15 s, and `make verify-backup` about 5 minutes. With the secrets left out of a restore on purpose, the check fails and names what can't be decrypted (users, instance settings, CI variables, runners).

A backup is a folder in `backups/` (git-ignored, mode 700) with:

| File | Holds |
|---|---|
| `gitlab_backup.tar` | Database, repositories, uploads, CI artifacts and job logs, from `gitlab-backup create` |
| `gitlab_config.tar` | `gitlab-secrets.json` and the SSH host keys from `/etc/gitlab`. `gitlab-backup` leaves these out on purpose. Without the secrets, a restored GitLab can't decrypt CI variables, runner tokens or 2FA secrets. Without the host keys, every Git client warns that the server's key changed. |
| `runner_config.tar` | The Runner's `config.toml`, so the restored Runner is the same registered runner |
| `VERSION` | The GitLab version. A backup restores only into the same version. |

`make restore` follows GitLab's restore steps for Docker: it restores the secrets first, stops Puma and Sidekiq, runs `gitlab-backup restore`, and restarts. Then it runs `gitlab-rake gitlab:doctor:secrets` to check that every encrypted value in the database decrypts, and finishes with `make up`. To move to a new machine: clone the repository, `make up`, copy the backup folder over, `make restore`. Afterwards root's password is the one from the backed-up instance, not the one in `.secrets/root-password`.

`make verify-backup` deletes all data on purpose (`docker compose down -v`), so it asks first. Before backing up, it stores a CI/CD variable with a random value. After the restore it reads it back, along with everything the restart test compares, plus the latest build artifact and the SSH host key. CI variables are encrypted with `gitlab-secrets.json`, so this catches the most common way GitLab restores go wrong.

A backup contains secrets. Here it stays on the same machine as the data, which doesn't protect against losing that machine. In production: a scheduled `make backup`, encrypted, copied off the host, with old backups pruned, and `make verify-backup` run regularly on a spare machine.

## Upgrades

Versions are pinned in `compose.yaml`. [Renovate](renovate.json) checks Docker Hub every Monday and opens one pull request that bumps GitLab and the Runner together, so the Runner stays on GitLab's major.minor. Major versions wait for approval on Renovate's dashboard. Nothing is merged automatically: a GitLab upgrade runs database migrations and can't be undone by changing the tag back. Renovate runs once the [Renovate GitHub App](https://github.com/apps/renovate) is installed on the repository. On a self-hosted GitLab it would run as a scheduled pipeline instead.

To upgrade:

1. `make backup`. A backup is the only way back: migrations can't be reversed.
2. Check the [upgrade path](https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/). GitLab has required upgrade stops, and skipping one can break the database. Patch releases within a minor version are always safe to take directly.
3. Merge the Renovate pull request, or change both `image:` tags in `compose.yaml` yourself.
4. `make up`. It pulls the new images, re-creates the containers, and waits until GitLab has finished its migrations and answers.
5. Before the next stop on the upgrade path, wait until background migrations have finished:
   ```sh
   docker compose exec gitlab gitlab-rails runner -e production \
     'puts Gitlab::Database::BackgroundMigration::BatchedMigration.queued.count'
   ```
   The last line must be `0`; deprecation warnings before it are normal.
6. `make verify`.

If it goes wrong: put the old tags back in `compose.yaml`, run `make destroy` and `make up`, then `make restore` the backup from step 1.

The CI job images (`node:26-alpine` in the demo) are tracked by Renovate too, and the `always` pull policy means each job gets the newest build of its tag.

## Teardown

```sh
make down      # stop; all data kept
make destroy   # delete all data (asks first); .env and backups/ are kept
make purge     # destroy + remove the images
rm .env        # also forget your settings
rm -r backups  # also delete the backups
```

`make destroy` also deletes `.secrets/`, including the local CA. If you trusted the CA in the browser, remove it too:

```sh
# macOS
sudo security delete-certificate -c "scae-gitlab local CA" /Library/Keychains/System.keychain
# Ubuntu
sudo rm /usr/local/share/ca-certificates/scae-gitlab-ca.crt && sudo update-ca-certificates --fresh
```

Everything this setup creates can be found by label. Compose resources carry the project name `scae-gitlab`. Containers and cache volumes created by CI jobs carry `com.gitlab.gitlab-runner.managed=true`, which is how `destroy` finds them; they aren't part of the Compose project.

## Decisions so far

- **The Runner and CI jobs reach GitLab as `https://gitlab:8929`; your browser uses `https://localhost:8929`.** The certificate covers both names. Inside a container, `localhost` is the container itself. The Runner's `url` and `clone_url` therefore use the Compose service name, and jobs join the fixed `scae-gitlab` network (`network_mode`) so that name resolves for them too.
- **GitLab listens inside the container on the same port it advertises (`8929`).** GitLab derives its listening port from `external_url`. Publishing `8929:80` would leave the advertised and real ports out of step, which breaks clone URLs and redirects.
- **GitLab settings live in `config/gitlab.rb` in git**, loaded through `GITLAB_OMNIBUS_CONFIG` on every start, rather than in a long environment string or by editing files inside the volume.
- **Ports are bound to `127.0.0.1`** by default, so the instance isn't reachable from the network until `GITLAB_BIND_ADDRESS` says so.
- **Readiness means the sign-in page loads, not that the container is "healthy".** GitLab's built-in health check turns green slightly before the web app answers, so the scripts wait for the page itself.
- **`verify` runs a new pipeline instead of trusting the "online" badge.** GitLab marks a runner online if it checked in recently, so a runner stopped a minute ago still shows as online. A pipeline that actually passes is the only proof the Runner works now.
- **Bash, `curl` and `jq`, wrapped in `make`.** For one host, this is enough and easy to read. Ansible or Terraform would add tooling for a newcomer without adding anything here.
- **Settings that live inside a volume are reconciled by fingerprint.** GitLab reads `config/gitlab.rb` only at start, and the Runner's `config.toml` is written once by `register` (it holds the token, so it can't be in git). Both record a fingerprint of the settings they were made with, so `make up` can tell when `.env` or the config file has changed, and restart or re-register only then.
- **`/home/gitlab-runner` is a tmpfs.** The Runner image declares it as a volume. Nothing in it needs to persist, and without the tmpfs every re-creation of the container leaves an orphaned anonymous volume behind.
