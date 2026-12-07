# Self-hosted GitLab CE + GitLab Runner

A self-hosted GitLab CE instance and a GitLab Runner, defined with Docker Compose, plus a demo project whose CI pipeline runs on that Runner. One command builds it all from nothing (`make up`); another proves that it works (`make verify`).

![make up, then make verify, on an empty machine](docs/demo.gif)

<sub>Recorded in a fresh VM after an earlier run there had been removed with `make purge`, so no GitLab data existed. `.env` (which `purge` keeps) and the images were already there. Waiting time is shortened and playback is 1.5× speed; the real run took 3½ minutes. Replay it in a terminal: `asciinema play docs/demo.cast`.</sub>

| Component | Version | Image |
|---|---|---|
| GitLab CE | 19.6.2 | `gitlab/gitlab-ce:19.6.2-ce.0` |
| GitLab Runner | 19.6.2 | `gitlab/gitlab-runner:alpine-v19.6.2` |

Both were the latest releases when this was written. Versions are pinned in `compose.yaml`, never `latest`, so every machine runs the same thing, upgrades are deliberate, and a `git pull` brings them along. Renovate proposes updates; see [Upgrades](#upgrades).

## At a glance

| Requirement | How it's met | Proof |
|---|---|---|
| Latest versions, kept up to date | Pinned tags, Renovate pull requests, an upgrade runbook | [Upgrades](#upgrades) |
| Docker Compose | One `compose.yaml`; everything per-machine is in `.env` | [`compose.yaml`](compose.yaml), [`.env.example`](.env.example) |
| Tuned for a shared 8 GB host | GitLab idles at 2.2 GiB instead of 3.4 GiB (−37%); every container and CI job has a hard memory cap | [Memory](#memory-tuned-for-an-8-gb-host), [`docs/memory/`](docs/memory/) |
| Security | HTTPS, tokens-only Git, no sign-up, sandboxed CI jobs, allowed images only | 12 security checks in `make verify`, including a probe that runs inside a real CI job |
| CI pipelines | Demo project with a two-stage pipeline, run on the Runner | `make verify` runs a fresh pipeline |
| Reproducible | `git clone` + `make up`, no manual steps | Done on an empty machine; see [How this was tested](#how-this-was-tested) |
| Persistent | Named volumes | `make verify-restart` (down/up) and `make verify-backup` (delete everything, restore) |
| SSO (optional extra) | Keycloak and "Sign in with Keycloak" over OpenID Connect, off by default | `make verify-sso`: a real sign-in, and a disabled user locked out; see [SSO example](#sso-example-keycloak) |

## Requirements

- **Docker** with the **Compose v2 plugin** (`docker compose version`).
  - **Linux:** Docker Engine and the `docker-compose-plugin` package. Add your user to the `docker` group. Don't run the commands with `sudo`: the files `make up` creates would then belong to root.
  - **macOS:** Docker Desktop, or Colima (`brew install colima docker docker-compose`). With Homebrew's `docker-compose`, add `"cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]` to `~/.docker/config.json`, as `brew` explains when installing.
- **Memory and CPU for Docker:** 8 GB and 4 CPUs, which is what this was tuned and tested on. The memory caps add up to 6.25 GiB: GitLab 4 GiB, two CI jobs at 1 GiB each, and the Runner 0.25 GiB. With the OS that's about 6.7 GiB (see [Hard limits](#hard-limits)). With less than 8 GB, see [Running it elsewhere](#running-it-elsewhere). Colima's default VM (2 CPUs, 2 GB) is too small: `colima start --cpu 4 --memory 8`. In Docker Desktop: Settings → Resources.
- **Disk:** about 6 GB for the images, plus room for data.
- **Tools:** `make`, `curl`, `git`, `jq`, `openssl`, `ssh`.
  - **Ubuntu:** `sudo apt install make curl git jq openssl openssh-client`.
  - **macOS:** `xcode-select --install` provides `make` and `git`. The rest ship with macOS 15 and later; on older versions, `brew install jq`.
- **Free ports** `8929` (HTTPS) and `2424` (Git over SSH) on `127.0.0.1`, or on the address set as `GITLAB_BIND_ADDRESS`.
- **cgroup v2**, which every current Linux distribution, Docker Desktop and Colima use. The memory checks and the CI jobs' limit report read it. Check with `docker info --format '{{.CgroupVersion}}'`, which must print `2`.
- **On macOS, the repository in a folder Docker's VM can see.** Colima shares only your home folder. Docker Desktop shares `/Users`, `/Volumes`, `/private` and `/tmp` by default. `make up` checks this first and tells you if it can't see the folder.

Both images are published for `amd64` and `arm64`. Tested on macOS (Apple Silicon) with Colima, whose VM runs Ubuntu 24.04.

## Quick start

```sh
git clone https://github.com/Svetoslav47/scae-gitlab-ci.git && cd scae-gitlab-ci
make up
```

Run every command in this README from the repository's folder. The examples use the default address, `localhost:8929`; if you changed `GITLAB_HOST` or the ports in `.env`, adjust them.

The first run takes about 6 minutes on an empty machine, about half of it downloading 6 GB of images. When it finishes:

- GitLab is at <https://localhost:8929>. Sign in as `root` with the password in `.secrets/root-password`.
- The Runner is registered and online (**Admin → CI/CD → Runners**).
- The project `root/scae-demo` exists, and its first pipeline has passed.

The browser warns about the certificate the first time, because it comes from a local certificate authority that `make up` created. Accept the warning, or trust the CA once (see [HTTPS in the browser](#https-in-the-browser)).

To check everything at any time:

```sh
make verify           # definition of done, security checks, and a fresh pipeline
make verify-restart   # the same, around a docker compose down + up
```

Optional: `make sso` adds sign-in through Keycloak; see [SSO example](#sso-example-keycloak).

## Using it

### Clone and push

Git over HTTPS accepts **tokens only**: an account password is refused, even the correct one.

1. In GitLab, create a personal access token: avatar → **Edit profile → Access tokens**, with the scopes `read_repository` and `write_repository`.
2. Tell Git to trust the local CA for this GitLab only. Run this in the repository's folder:
   ```sh
   git config --global http.https://localhost:8929/.sslCAInfo "$PWD/.secrets/tls/ca.crt"
   ```
3. Clone. Use your GitLab username, and the token as the password:
   ```sh
   git clone https://localhost:8929/root/scae-demo.git
   ```
   On macOS, Git saves the token in the keychain, so it asks only once.

Over SSH, add your public key under **Edit profile → SSH keys**, then:

```sh
git clone ssh://git@localhost:2424/root/scae-demo.git
```

The first connection asks you to confirm GitLab's host key. Compare it with:

```sh
docker compose exec gitlab ssh-keygen -lf /etc/gitlab/ssh_host_ed25519_key.pub
```

The SSH server accepts public keys only.

### Add users

Public sign-up is off, so an admin creates accounts: **Admin → Users → New user**. No mail server is set up, so GitLab can't send the "set your password" email. Instead, after creating the user, open **Edit**, set a temporary password and give it to them. GitLab makes them choose a new one when they first sign in. In production, configure SMTP, or sign-in through an identity provider: the optional [SSO example](#sso-example-keycloak) shows that with Keycloak.

### Your own projects and pipelines

New projects are private. Any project's pipeline runs on the instance Runner, under the same limits as the demo: 1 GiB of memory and 1.5 CPUs per job, at most 2 jobs at once, at most 1 hour each.

Jobs may only use images matching `JOB_ALLOWED_IMAGES` (`alpine:*` and `node:*`). A job asking for another image fails with "not present on list of allowed images". To allow one, for example Python, change this line in `.env`:

```ini
JOB_ALLOWED_IMAGES=alpine:*,node:*,python:*
```

Then run `make up`, which registers the Runner again with the new list.

### Settings

Everything that can differ between machines is in `.env`, created from [`.env.example`](.env.example) by the first `make up`. Each setting is explained there: the address and ports, the memory tuning, and the limits for CI jobs. After changing `.env`, run `make up`; it applies the change, restarting GitLab or registering the Runner again only when needed. When a later `git pull` adds a setting to `.env.example`, `make up` adds it to your `.env` with its default.

## Commands

| Command | What it does |
|---|---|
| `make up` | Starts everything, registers the Runner, creates and pushes the demo project, waits for its pipeline. Safe to run again: it skips what already exists and repairs what is broken. |
| `make verify` | Checks every definition-of-done item and the security settings, including a probe pipeline that tests the CI job sandbox from inside a job and a clone over SSH. Then runs a new pipeline and waits for it to pass. Exits non-zero on any failure. |
| `make verify-restart` | Like `verify`, but also runs `docker compose down` and `up` in between, and checks that users, the repository, pipeline history, the Runner, the latest artifact and the SSH host key are unchanged. |
| `make backup` / `make restore` | Back up GitLab's data, secrets and the Runner registration to `backups/`, or restore the newest backup (asks first). See [Backup and restore](#backup-and-restore). |
| `make verify-backup` | Backs up, **deletes all data**, restores, and checks that nothing was lost (asks first). About 5 minutes. |
| `make measure LABEL=…` | Measures memory the same way every time and writes `docs/memory/LABEL.md`. Restarts GitLab; takes about 8 minutes. |
| `make measure-baseline` | The same measurement with GitLab's default memory settings, for comparison. Writes `docs/memory/1-default.md`. |
| `make sso` / `make sso-off` | Turn the optional [SSO example](#sso-example-keycloak) (Keycloak) on or off. |
| `make verify-sso` | Checks the SSO example: Keycloak over HTTPS, a real sign-in through it, and a disabled user locked out. It uses a throwaway user, which it removes afterwards. |
| `make status` / `make logs` | Container state and health / follow the logs. |
| `make help` | Lists all commands. |
| `make down` | Stops and removes the containers. **Data is kept.** |
| `make destroy` | Deletes containers **and all data**. Asks for confirmation. |
| `make purge` | `destroy`, plus removes the images this setup pulled (about 6 GB): GitLab, the Runner and its helper, and the CI job images `node:26-alpine` and `alpine:3`. |

## What `make up` does

[`scripts/bootstrap.sh`](scripts/bootstrap.sh), step by step:

1. **Settings and secrets:** creates `.env` from `.env.example` if it's missing, and adds any setting that's new in `.env.example`. Generates a random root password in `.secrets/root-password` (mode 600, git-ignored). It's the only secret a person needs, and it never leaves this machine.
2. **HTTPS:** creates a local certificate authority and GitLab's certificate in `.secrets/tls/` ([`scripts/tls.sh`](scripts/tls.sh)). On later runs, it renews the certificate within 30 days of expiry, or when `GITLAB_HOST` has changed. First it checks that Docker can see the repository folder, which fails on macOS when the folder isn't shared with Docker's VM.
3. **Start:** `docker compose up -d --wait`, then waits until GitLab's sign-in page loads. If anything in `config/` has changed since GitLab started, it restarts GitLab to apply it. GitLab records a fingerprint of `config/*.rb` each time it starts and reads them, so `make up` can tell.
4. **Admin API token:** creates one with `gitlab-rails runner` inside the container, so no password or clicking is involved. It's stored in `.secrets/admin-token` (git-ignored, mode 600), expires after 7 days, and is replaced automatically when it stops working.
5. **Instance settings:** turns off public sign-up, the old runner registration tokens and passwords for Git over HTTPS, and keeps projects private by default. These live in GitLab's database, so they're enforced through the API on every run.
6. **Runner:** if the Runner already has a registration that GitLab still accepts, and it was made with the current settings (job limits and sandbox settings from `.env`), it's kept. Otherwise, a new instance runner is created through the API (`POST /user/runners`) and registered with its `glrt-` authentication token. That's GitLab's current registration flow. The old shared registration tokens are deprecated; a self-hosted instance still accepts them until step 5 turns them off. Then it checks that the Runner can reach GitLab right now (`gitlab-runner verify`), and removes any leftover runner from earlier registrations.
7. **Demo project:** creates `root/scae-demo` if needed. If the files in `demo-project/` differ from `main` in GitLab, it pushes them as a new commit, which starts a pipeline.
8. **Pipeline:** waits for the pipeline of the pushed commit (or the latest one, if nothing was pushed) and fails if it doesn't pass.

The demo pipeline ([`demo-project/.gitlab-ci.yml`](demo-project/.gitlab-ci.yml)) has two stages:
- `test` runs the unit tests with Node's built-in test runner. It also prints the memory and CPU limits of its container, so every job log shows the Runner's caps at work.
- `build` produces `dist/report.txt` as an artifact.

## Memory: tuned for an 8 GB host

The task: the host has 8 GB of RAM, **shared with other services**. So the goal isn't only "GitLab fits", but also "GitLab and its CI jobs can't take memory the other services need".

### Results

Both measured the same way, by `make measure-baseline` (GitLab's defaults) and `make measure` (tuned), in an 8 GB Ubuntu 24.04 VM (Colima on Apple Silicon) with nothing else running. Each run starts GitLab fresh, waits 5 minutes for it to settle, samples for a minute, then samples again while a pipeline runs. Full reports: [`docs/memory/1-default.md`](docs/memory/1-default.md) and [`docs/memory/2-tuned.md`](docs/memory/2-tuned.md).

| GitLab container | Default settings | Tuned | Change |
|---|---:|---:|---:|
| Idle | 3,514 MiB | 2,212 MiB | **−37%** |
| Peak while a pipeline runs | 3,810 MiB | 2,326 MiB | **−39%** |
| Whole Docker host, idle | 3,869 MiB | 2,674 MiB | **−1.2 GiB** for other services |

Where it went, per component inside the GitLab container (PSS, idle):

| Component | Default | Tuned | What changed |
|---|---:|---:|---|
| Puma (web UI and API) | 1,556 MiB, 3 processes | 968 MiB, 1 process | Master + 2 workers → a single process |
| Prometheus + exporters | 318 MiB | 0 | Turned off |
| PostgreSQL | 290 MiB, 44 processes | 140 MiB, 23 processes | Fewer app processes → fewer database connections |
| Sidekiq (background jobs) | 1,099 MiB | 988 MiB | 20 → 10 threads, metrics server off. Still large, because most of it is the Rails app itself. |
| KAS (Kubernetes agent) | 67 MiB | 0 | Turned off |
| Gitaly (Git storage) | 316 MiB | 303 MiB | jemalloc decay, spawn limits |

To reproduce: `make measure-baseline`, then `make measure LABEL=2-tuned`. The baseline runs GitLab with only [`config/base.rb`](config/base.rb), the settings this setup needs to work at all; [`config/gitlab.rb`](config/gitlab.rb) is that plus the tuning.

PSS (proportional set size) splits memory shared between processes fairly. With RSS, PostgreSQL's shared buffers would be counted once for each of its processes.

### What was changed, and what it costs

All in [`config/gitlab.rb`](config/gitlab.rb), following GitLab's guide for memory-constrained environments:

| Setting | Saves | Cost |
|---|---|---|
| Puma in single mode (`PUMA_WORKER_PROCESSES=0`) | ~590 MiB | Ruby code runs on one CPU core, so the UI is slower under many concurrent users. No zero-downtime restarts. |
| Sidekiq concurrency 20 → 10 | ~110 MiB, and fewer DB connections | Background jobs queue up sooner during bursts. |
| Prometheus and exporters off | ~320 MiB | No built-in metrics. In production, scrape GitLab from an external Prometheus. |
| KAS off | ~70 MiB | No GitLab agent for Kubernetes. |
| jemalloc returns freed memory after 1 s | Lower steady state | Slightly more CPU on allocation. |
| Gitaly: at most 2 Git processes started at once; at most 3 concurrent HTTP pushes and 3 concurrent SSH fetches per repository | Bounded spikes | Bursts of Git traffic wait briefly. |

On a bigger host, raise `PUMA_WORKER_PROCESSES`, `SIDEKIQ_CONCURRENCY` and `GITLAB_MEMORY_LIMIT` in `.env`, then run `make up`.

### Hard limits

Tuning lowers typical use; limits guarantee the maximum. Every piece has a cap, so the worst case can be planned for:

| | Typical | Cap | Set by |
|---|---:|---:|---|
| OS and Docker | ~450 MiB | not capped | – |
| GitLab container | ~2.2–2.3 GiB | **4 GiB** | `GITLAB_MEMORY_LIMIT` |
| Runner container | ~20 MiB | **256 MiB** | `compose.yaml` |
| CI jobs | 0 when idle | **2 × 1 GiB** | `RUNNER_CONCURRENT` × `JOB_MEMORY_LIMIT` |
| **Total** | **~2.6 GiB** | **~6.7 GiB** | |
| **Left for other services** (of 7.7 GiB usable) | **~5.1 GiB** | **~1.0 GiB** | |

Swap is turned off beyond each cap (`memswap_limit`, `--docker-memory-swap`), so a capped process can't push the host into swapping instead. If a container reaches its cap, the kernel kills a process inside that container, never one belonging to another service.

The worst case only happens if GitLab is at its cap while two jobs are at theirs. To give other services more guaranteed room, set `RUNNER_CONCURRENT=1` (frees 1 GiB). Jobs also get `JOB_CPUS=1.5` each, so two jobs can't take all 4 cores.

**Why GitLab's cap is 4 GiB and not 3.** Tuned GitLab never went above 2.4 GiB once running. But its first start on empty volumes peaks at 3.2 GiB, because database setup runs extra Rails processes next to Puma and Sidekiq. Under a 3 GiB cap, a process was OOM-killed during that first start and GitLab never became usable. Under 4 GiB, there were no OOM kills. Measurements: [`docs/memory/first-start.md`](docs/memory/first-start.md).

**Why GitLab has no CPU cap.** Memory is what can't be shared: a host out of memory kills processes. CPU contention only slows things down. A CPU cap would also slow GitLab's start and every reconfigure, which are CPU-heavy, and the CPU caps on CI jobs already keep the bursty part in check. On a host where GitLab must never slow other services down, add `cpus:` in `compose.yaml` and accept slower starts.

### Caveats

- Measured with one user and a tiny demo project. Real use, with more users, bigger repositories and many jobs, needs more, which is why the caps leave headroom.
- Job containers aren't in the measurements: the demo's jobs live 1–2 seconds, shorter than a sample. Their memory is bounded by the per-job cap regardless.

## Security

The setup is meant to run on a server, so it's hardened as one would be, even though by default it only listens on `127.0.0.1`. Every item marked ✓ is checked by `make verify`, so it's tested rather than only configured.

### Main risks and what addresses them

| Risk | What could happen | What this setup does |
|---|---|---|
| **GitLab exposed to the network** | Password guessing, exploits against an unpatched instance | Ports bound to `127.0.0.1` by default (`GITLAB_BIND_ADDRESS`) ✓. Public sign-up off ✓. New projects private, public visibility restricted to admins. Pinned versions with Renovate pull requests, so patches arrive as reviewable changes. |
| **Credentials readable in transit** | Passwords and tokens sniffed on the wire | HTTPS only; plain HTTP is refused ✓. The Runner, CI jobs and scripts verify the certificate against the local CA and never skip verification ✓. |
| **Secrets leaking from the setup** | Root password or tokens ending up in git, `docker inspect`, logs or the process list | Everything secret is in `.secrets/` (git-ignored, mode 600). The root password reaches GitLab as a Compose secret file, not an environment variable ✓. Tokens never appear in command-line arguments, which any local user can read with `ps`: `git` gets them through the environment, `curl` reads them from a pipe, and `gitlab-runner register` gets its token through the environment. The automation's admin token expires after 7 days. |
| **Weak ways in** | A leaked account password used for `git clone`; a leaked shared registration token used to register a rogue runner, which then receives other projects' jobs and their CI variables | Git over HTTPS accepts tokens only, not account passwords ✓. SSH accepts public keys only ✓. Shared registration tokens are off ✓; runners are created one by one through the API. |
| **A malicious or compromised CI job** | Anyone who can push can run code on the Runner. A job escaping its container would own the host. | Jobs run in containers that are **unprivileged, have no Docker socket, can't gain privileges (`no-new-privileges`) and can't send raw packets (`NET_RAW` dropped)** ✓, tested from inside a real job by the probe pipeline. |
| **Untrusted images** | A job pulls a typosquatted or backdoored image | Only images matching `JOB_ALLOWED_IMAGES` may run ✓; others fail before starting. Pull policy is fixed to `always`, so a job can't run a private image another job pulled, and tags get their updates. |
| **A job exhausting the host** | Memory, CPU or time eaten by one runaway job, starving GitLab and other services | Memory cap without swap ✓, CPU cap, at most `RUNNER_CONCURRENT` jobs, `RUNNER_MAX_TIMEOUT` per job. |
| **The Runner's Docker socket** | The Runner starts job containers through the host's Docker socket. Whoever controls the Runner process controls Docker, which means root on the host. | Jobs never get the socket (above). The Runner container itself has a read-only filesystem, no Linux capabilities and `no-new-privileges`, and runs the official, pinned image. **The remaining risk is accepted here; see below.** Mounting the socket `:ro` wouldn't help: that only makes the socket file read-only, while the API behind it still accepts every command. |
| **Privilege escalation inside GitLab** | A compromised GitLab process gaining root through a setuid binary | `no-new-privileges` on the GitLab container. (Omnibus GitLab itself needs to start as root to run its services.) |

### What's not covered, and what I'd change for production

- **Runner on its own machine.** The Docker socket risk is acceptable when the people who can push code are trusted. A production Runner belongs on a separate VM, or on autoscaled throwaway VMs (GitLab's docker-autoscaler), so a job escape can't reach GitLab or its data.
- **Process limits for jobs.** The Runner's Docker executor has no setting for the number of processes, so a fork bomb in a job is only limited by its CPU and memory caps. On a dedicated runner host, set `default-ulimits` (`nproc`) in Docker's daemon config.
- **A real certificate** from Let's Encrypt (built into GitLab) or a reverse proxy, with HSTS turned back on.
- **Sign-in:** two-factor authentication required for admins, and SSO through the organisation's identity provider (OIDC or SAML) for everyone; the [SSO example](#sso-example-keycloak) shows the GitLab side working. Also SMTP, so GitLab can send email.
- **Images pinned by digest** as well as by tag, so a re-pushed tag can't change what runs. Renovate can maintain the digests.
- **Scheduled, encrypted, off-site backups**, and a restore test on a spare machine (see [Backup and restore](#backup-and-restore)).
- **A pull-through registry cache** for CI images. With the `always` pull policy, every job asks Docker Hub for the current image, and Docker Hub rate-limits anonymous requests.
- **Network egress rules** for CI jobs. They can currently reach the internet, which most builds need (package downloads).
- **Monitoring and alerts:** GitLab's built-in Prometheus is off to save memory, so scrape it from outside, and alert on OOM kills, disk space and failed backups.

### HTTPS in the browser

The browser warns about the certificate because it doesn't know the local CA. Accepting the warning is fine for a local setup. To trust the CA instead:

```sh
# macOS
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain .secrets/tls/ca.crt
# Ubuntu (system tools; Firefox and Chrome keep their own stores)
sudo cp .secrets/tls/ca.crt /usr/local/share/ca-certificates/scae-gitlab-ca.crt && sudo update-ca-certificates
```

Trusting it is low-risk: the CA is **name-constrained** to `localhost`, `gitlab`, `127.0.0.0/8` and `GITLAB_HOST`. Even if its key leaked, it couldn't be used to impersonate any real website; a browser rejects a certificate for any other name signed by it. HSTS is turned off on purpose: it would make the browser insist on HTTPS for every site on `localhost`, whatever the port, breaking other local development servers.

## SSO example (Keycloak)

An optional extra, off by default: signing in to GitLab through an identity provider, with [Keycloak](https://www.keycloak.org/) 26.8.2 standing in for the organisation's. It shows the GitLab side of SSO working end to end. It isn't a production identity system; the limits are at the end of this section.

```sh
make sso         # adds Keycloak, and a "Keycloak" button on GitLab's sign-in page (~3 min;
                 # runs `make up` too, so it also works as the very first command)
make verify-sso  # 12 checks, including a real sign-in and a disabled user locked out
make sso-off     # removes both again; Keycloak's users are kept for the next `make sso`
```

**Try it.**

1. Get the two passwords:
   ```sh
   cat .secrets/sso/demo-password            # alice, the demo user
   cat .secrets/sso/keycloak-admin-password  # admin, for Keycloak's admin console
   ```
2. Open https://localhost:8929, choose **Keycloak** under the sign-in form, and sign in as `alice`. GitLab creates her account on this first sign-in. The browser warns about the certificate once for each address (GitLab's and Keycloak's); accept it, or trust the local CA once ([HTTPS in the browser](#https-in-the-browser)).
3. Sign out of GitLab. Open https://keycloak.localhost:8443/admin and sign in as `admin`. Switch from the **master** realm to **scae** (the realm menu at the top left, or **Manage realms**), open **Users → alice** and turn **Enabled** off.
4. Try step 2 again: Keycloak answers "Account is disabled" and GitLab never lets her in. That's what SSO is for when someone leaves: one switch, in one place.

**Add your own user** in the **scae** realm, not **master** (master holds Keycloak's own admins, and GitLab doesn't accept its users): **Users → Add user**, with a username, email, first and last name (Keycloak asks for the names at first sign-in otherwise), then **Credentials → Set password** with **Temporary** off.

**How it works**

- **Off means off.** `make sso` adds [`compose.sso.yaml`](compose.sso.yaml) to `COMPOSE_FILE` in `.env`, so every `docker compose` command and `make` target includes it. `compose.yaml` itself is unchanged, and with SSO off none of it runs: no container, no sign-in button, and the local CA is removed from GitLab's trust store.
- **No clicks in Keycloak.** The realm, with the GitLab client and the user alice, is defined in [`sso/realm-scae.json`](sso/realm-scae.json) and imported on Keycloak's first start. The client secret and the passwords are generated into `.secrets/sso/` and filled in at import, so none of them is in git. Keycloak imports a realm only once, so every `make up` applies the file's realm settings again (password policy, theme, title), like GitLab's instance settings; users and clients are left as people changed them in Keycloak.
- **Passwords** need at least 8 characters and can't be the username. Repeated wrong passwords lock the account for a while (brute-force protection).
- **The sign-in page** uses its own theme, [`sso/theme/scae`](sso/theme/scae): Keycloak's standard page with an original background, a rocket's flight from liftoff to the parachute, drawn in code by [`sso/make-background.py`](sso/make-background.py). The font, Space Grotesk (SIL Open Font License), is served by Keycloak itself, so the page loads nothing from other sites. The logo is SCAE's own, from scae-bulgaria.com.
- **The OpenID Connect settings** are in [`config/sso.rb`](config/sso.rb):
  - The authorization code flow, with a client secret and PKCE, so a stolen code can't be redeemed elsewhere.
  - GitLab accounts are keyed by Keycloak's user ID (`sub`), not the username, so renaming someone in Keycloak doesn't give them a second account.
  - The GitLab client can't trade a password for tokens (direct access grants are off), so passwords are typed into Keycloak and nowhere else.
- **One address for the browser and GitLab:** https://keycloak.localhost:8443. Every token Keycloak signs names that address, so both sides must use the same one. Browsers and macOS resolve `*.localhost` to this machine. Inside the Compose network, the same name is an alias of the Keycloak container.
- **HTTPS from the same local CA.** `keycloak.localhost` falls under the CA's `localhost` name constraint, so the CA didn't change and nothing needs trusting again. GitLab trusts the CA through `/etc/gitlab/trusted-certs`, and only while SSO is on.
- **Locked down like the other containers.** Only the HTTPS port is published, on 127.0.0.1. Plain HTTP is off, and the health and metrics port isn't published. No Linux capabilities, `no-new-privileges`, and a memory cap without swap.

**Memory, measured here.** Keycloak idles at about 410 MiB and was at about 500 MiB after nine sign-ins. Its peak was 667 MiB, at start, when Keycloak rebuilds itself. The cap is 768 MiB, with Java's heap limited to half of it; there were 0 OOM kills. With tuned GitLab (2.2–2.4 GiB), everything together is about 3 GiB, which still leaves room for two 1 GiB CI jobs on an 8 GB host.

**Limits, and what production would change**

- **This machine only.** `keycloak.localhost` can't be reached from other machines, so `make sso` requires `GITLAB_HOST=localhost` and `GITLAB_BIND_ADDRESS=127.0.0.1`.
- **Keycloak itself is set up for a demo:**
  - It uses its built-in file database, where production would use PostgreSQL.
  - It rebuilds itself on every start, where production would run a pre-built image (`kc.sh build`, then `--optimized`) on a read-only filesystem.
  - Its admin is the temporary bootstrap admin, where production would have personal admin accounts with two-factor authentication.
- **Groups don't carry over in GitLab CE.** Making Keycloak groups GitLab admins, or requiring a group to sign in at all (`admin_groups`, `required_groups`), needs GitLab Premium. In CE, people get their roles in GitLab's groups and projects.
- **Disabling a user stops the next sign-in, not an open session.** A GitLab session already open stays open until it expires. For an immediate lockout, also block the user in GitLab; SCIM, a Premium feature, does that automatically.
- **Not in backups.** `make backup` covers GitLab and the Runner, not Keycloak. A Keycloak started from scratch imports alice again, with a new user ID. Her existing GitLab account is linked to the old ID, so she can't sign in until an admin puts the new ID into it (**Admin → Users → alice → Identities**). Back up Keycloak's own database in production.
- **Git still needs a token or an SSH key.** Git over HTTPS refuses passwords (see [Security](#security)), and SSO users have no GitLab password anyway, so they use personal access tokens or SSH keys.

## Where the data lives

Everything that has to survive lives in named Docker volumes, so `make down` followed by `make up` keeps all of it:

| Volume | Holds |
|---|---|
| `scae-gitlab_gitlab-config` | `/etc/gitlab`, including **`gitlab-secrets.json`**, which decrypts CI variables and tokens in the database, and the SSH host keys. Losing it while keeping the data makes those unreadable. |
| `scae-gitlab_gitlab-data` | Repositories, the PostgreSQL database (users, pipeline history), uploads, artifacts |
| `scae-gitlab_gitlab-logs` | GitLab's logs, rotated by GitLab |
| `scae-gitlab_runner-config` | The Runner's `config.toml` and its authentication token |
| `scae-gitlab_keycloak-data` | Only with the [SSO example](#sso-example-keycloak): Keycloak's realm and users |

On the host:
- `.secrets/` (git-ignored, mode 600): the root password, the local CA and GitLab's certificate, and the automation's admin token. With the SSO example, also `.secrets/sso/` (Keycloak's passwords and the client secret) and Keycloak's certificate.
- `backups/` (git-ignored, mode 700): backups.

Plain `docker compose down` keeps the volumes. Only `down -v`, which `make destroy` runs, deletes them. Docker keeps at most 30 MB of each container's console output (`logging` in `compose.yaml`).

## Backup and restore

```sh
make backup                                  # while GitLab runs
make restore                                 # the newest backup (asks first)
make restore BACKUP=backups/20261206-185049  # a specific one
make verify-backup                           # proves it: backup, delete everything, restore, compare
```

A backup is a folder in `backups/` with:

| File | Holds |
|---|---|
| `gitlab_backup.tar` | Database, repositories, uploads, CI artifacts and job logs, from `gitlab-backup create` |
| `gitlab_config.tar` | `gitlab-secrets.json` and the SSH host keys from `/etc/gitlab`. `gitlab-backup` leaves these out on purpose. Without the secrets, a restored GitLab can't decrypt CI variables, runner tokens or 2FA secrets. Without the host keys, every Git client warns that the server's key changed. |
| `runner_config.tar` | The Runner's `config.toml`, so the restored Runner is the same registered runner |
| `VERSION` | The GitLab version. A backup restores only into the same version. |

`make restore` follows GitLab's restore steps for Docker:
1. restores the secrets;
2. stops Puma and Sidekiq;
3. runs `gitlab-backup restore`, then restarts GitLab;
4. runs `gitlab-rake gitlab:doctor:secrets` to check that every encrypted value in the database decrypts;
5. restores the Runner's registration and restarts the Runner;
6. finishes with `make up`.

To move to a new machine: clone the repository, `make up`, copy the backup folder over, `make restore`. Afterwards root's password is the one from the backed-up instance, not the one in `.secrets/root-password`.

`make verify-backup` deletes all data on purpose (`docker compose down -v`), so it asks first. Before backing up, it stores a CI/CD variable with a random value. After the restore it reads it back, along with everything the restart test compares. CI variables are encrypted with `gitlab-secrets.json`, so this catches the most common way GitLab restores go wrong. Measured here: a backup takes about 15 s, and `make verify-backup` about 5 minutes. With the secrets left out of a restore on purpose, the check fails and names what can't be decrypted (users, instance settings, CI variables, runners).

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

Keycloak, in `compose.sso.yaml`, gets its own Renovate pull requests. The CI job images (`node:26-alpine` in the demo) are tracked by Renovate too, and the `always` pull policy means each job gets the newest build of its tag.

## Running it elsewhere

- **Another Linux server:** the same `git clone` and `make up`. Nothing in `compose.yaml` is specific to a machine. Two cases need changes:
  - **SELinux** (Fedora, RHEL), not tested here: the bind mounts (`config/`, the files in `.secrets/` and the Docker socket) need SELinux labels (`:z`) or `security_opt: label=disable`, so expect to adjust `compose.yaml`.
  - **Rootless Docker:** its socket isn't `/var/run/docker.sock`. Change the Runner's socket mount to the path `docker context inspect` shows.
- **Running for a long time:** the HTTPS certificate is valid for 397 days, and only `make up` renews it, when it has less than 30 days left. On a long-running server, run `make up` from a monthly cron job. It's safe to run any time.
- **Reachable from other machines:** set `GITLAB_BIND_ADDRESS` to the server's LAN address (or `0.0.0.0`) and `GITLAB_HOST` to the name or IP address people will use, then `make up`. The certificate is issued for the new name, by a new local CA, so clients need to trust `.secrets/tls/ca.crt` again. For anything beyond a lab network, use a real certificate (see [production changes](#whats-not-covered-and-what-id-change-for-production)).
- **A bigger host:** raise `PUMA_WORKER_PROCESSES`, `SIDEKIQ_CONCURRENCY` and `GITLAB_MEMORY_LIMIT` together, and `RUNNER_CONCURRENT`, `JOB_MEMORY_LIMIT`, `JOB_CPUS` for CI. Then `make up`, and `make measure` to see the effect.
- **A smaller one:** with 6 GB, set `RUNNER_CONCURRENT=1`, which brings the caps down to 5.25 GiB, about 5.7 GiB with the OS. Below that, GitLab itself doesn't fit comfortably.

## Troubleshooting

| Symptom | What to check |
|---|---|
| `make up` says Docker can't see the folder | macOS only: move the repository under your home folder, or share its folder with Docker's VM. |
| "port is already allocated" | Something else uses 8929 or 2424. Change `GITLAB_HTTP_PORT` / `GITLAB_SSH_PORT` in `.env`. |
| HTTP 502 in the browser | GitLab is still starting; it takes a few minutes after every (re)start. `make status` shows `healthy` when it's done. |
| GitLab won't become healthy | `docker compose logs gitlab --tail 100`, then `docker compose exec gitlab gitlab-ctl status` for the individual services. A failed config change shows in the newest file in `/var/log/gitlab/reconfigure/`. |
| Processes being killed, or very slow | Look at the `oom_kill` count from `docker compose exec gitlab cat /sys/fs/cgroup/memory.events`. If it's above 0, GitLab hit its memory cap: raise `GITLAB_MEMORY_LIMIT`, or lower the tuning settings. |
| A job is stuck in "pending" | `docker compose exec runner gitlab-runner verify` must say `is valid`. `make up` repairs the registration. |
| A job fails with "not present on list of allowed images" | Add the image to `JOB_ALLOWED_IMAGES` in `.env` and run `make up`. |
| `git clone` over HTTPS fails with "SSL certificate problem" | Step 2 of [Clone and push](#clone-and-push), the `http.sslCAInfo` setting, is missing. |
| `git clone` over HTTPS fails authentication with the right password | Expected: use a personal access token, not the password. |
| Something else | `make verify` shows which part is broken. `make up` repairs everything it manages, and is safe to run any time. |

## Teardown

```sh
make down      # stop; all data kept
make destroy   # delete all data (asks first); .env and backups/ are kept
make purge     # destroy + remove the images
rm .env        # also forget your settings
rm -r backups  # also delete the backups
```

`make destroy` also deletes `.secrets/`, including the local CA. If you trusted the CA in the browser, or added it to Git, remove it too:

```sh
# macOS
sudo security delete-certificate -c "scae-gitlab local CA" /Library/Keychains/System.keychain
# Ubuntu
sudo rm /usr/local/share/ca-certificates/scae-gitlab-ca.crt && sudo update-ca-certificates --fresh
# Git
git config --global --unset http.https://localhost:8929/.sslCAInfo
```

Everything this setup creates can be found by label. Compose resources carry the project name `scae-gitlab`. Containers and cache volumes created by CI jobs carry `com.gitlab.gitlab-runner.managed=true`, which is how `destroy` finds them; they aren't part of the Compose project.

## Design decisions and trade-offs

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

## How this was tested

**On an empty machine.** A new Colima VM (8 GB, 4 CPUs, Ubuntu 24.04, no images or volumes) and a fresh `git clone`, following only this README. Last run on the final version:

| Step | Result |
|---|---|
| `make up`, including the image download | 6 minutes, first pipeline passed |
| `make verify-restart` | all checks passed, data survived `down`/`up`, 2 minutes |
| `make up` again | nothing changed: Runner kept, nothing pushed |
| OOM kills | 0 |
| `make purge` | 0 containers, 0 volumes, 0 networks, 0 images left |

`make verify-backup` was run separately on the main setup: all data restored, in about 5 minutes.

The first such run found one problem, now fixed. With the clone outside the home folder, the run failed late with a confusing error, because Colima's VM couldn't see that folder. `make up` now checks this first and says what to do.

**The SSO example.** On an empty machine (a new 8 GB, 4-CPU Colima VM with no images or volumes, and a fresh `git clone`), `make sso` as the very first command built everything in 8½ minutes, including the image downloads. Then `make verify-sso` passed 12 of 12 and `make verify` passed all checks. Peak memory during that first start: GitLab 3.2 GiB, Keycloak 0.5 GiB, with 0 OOM kills. On the main setup also: `make sso-off` and `make sso` again (alice kept her single account), and `make verify-restart` with SSO on.

**Checks that were shown to fail when they should.** A check that can't fail proves nothing, so each was also run against a broken setup:

- **The CI probe**
  - Fails for a privileged job, a job with default capabilities, a job without `no-new-privileges`, one with the Docker socket mounted, and one without a memory cap.
  - Passes only for the hardened job.
- **The restore check**
  - With `gitlab-secrets.json` left out, `make restore` fails and lists what can't be decrypted.
- **The CA's name constraint**
  - A certificate for `www.google.com` signed by the local CA is rejected with "permitted subtree violation".
- **Git over HTTPS**
  - The root account's correct password is refused (HTTP 401), and a token is accepted.
- **Tokens and the process list**
  - Sampled every 0.2 s during a full `make verify`: no token ever appeared in any command line.
- **A change to `gitlab.rb` saved by replacing the file** (`sed -i`)
  - `make up` noticed and applied it.
