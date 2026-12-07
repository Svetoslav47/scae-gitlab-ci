# Operations

Requirements in detail, everyday use, what `make up` does, data, backups, upgrades, other hosts, teardown and troubleshooting. Back to the [README](../README.md).

## Requirements

- **Docker** with the **Compose v2 plugin** (`docker compose version`).
  - **Linux:** Docker Engine and the `docker-compose-plugin` package. Add your user to the `docker` group. Don't run the commands with `sudo`: the files `make up` creates would then belong to root.
  - **macOS:** Docker Desktop, or Colima (`brew install colima docker docker-compose`). With Homebrew's `docker-compose`, add `"cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]` to `~/.docker/config.json`, as `brew` explains when installing.
- **Memory and CPU for Docker:** 8 GB and 4 CPUs, which is what this was tuned and tested on. The memory caps add up to 6.25 GiB: GitLab 4 GiB, two CI jobs at 1 GiB each, and the Runner 0.25 GiB. With the OS that's about 6.7 GiB (see [Hard limits](memory/README.md#hard-limits)). With less than 8 GB, see [Running it elsewhere](#running-it-elsewhere). Colima's default VM (2 CPUs, 2 GB) is too small: `colima start --cpu 4 --memory 8`. In Docker Desktop: Settings → Resources.
- **Disk:** about 6 GB for the images, plus room for data.
- **Tools:** `make`, `curl`, `git`, `jq`, `openssl`, `ssh`.
  - **Ubuntu:** `sudo apt install make curl git jq openssl openssh-client`.
  - **macOS:** `xcode-select --install` provides `make` and `git`. The rest ship with macOS 15 and later; on older versions, `brew install jq`.
- **Free ports** `8929` (HTTPS) and `2424` (Git over SSH) on `127.0.0.1`, or on the address set as `GITLAB_BIND_ADDRESS`.
- **cgroup v2**, which every current Linux distribution, Docker Desktop and Colima use. The memory checks and the CI jobs' limit report read it. Check with `docker info --format '{{.CgroupVersion}}'`, which must print `2`.
- **On macOS, the repository in a folder Docker's VM can see.** Colima shares only your home folder. Docker Desktop shares `/Users`, `/Volumes`, `/private` and `/tmp` by default. `make up` checks this first and tells you if it can't see the folder.

Both images are published for `amd64` and `arm64`. Tested on macOS (Apple Silicon) with Colima, whose VM runs Ubuntu 24.04.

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

Public sign-up is off, so an admin creates accounts: **Admin → Users → New user**. No mail server is set up, so GitLab can't send the "set your password" email. Instead, after creating the user, open **Edit**, set a temporary password and give it to them. GitLab makes them choose a new one when they first sign in. In production, configure SMTP, or sign-in through an identity provider: the optional [SSO example](sso.md) shows that with Keycloak.

### Your own projects and pipelines

New projects are private. Any project's pipeline runs on the instance Runner, under the same limits as the demo: 1 GiB of memory and 1.5 CPUs per job, at most 2 jobs at once, at most 1 hour each.

Jobs may only use images matching `JOB_ALLOWED_IMAGES` (`alpine:*` and `node:*`). A job asking for another image fails with "not present on list of allowed images". To allow one, for example Python, change this line in `.env`:

```ini
JOB_ALLOWED_IMAGES=alpine:*,node:*,python:*
```

Then run `make up`, which registers the Runner again with the new list.

### Settings

Everything that can differ between machines is in `.env`, created from [`.env.example`](../.env.example) by the first `make up`. Each setting is explained there: the address and ports, the memory tuning, and the limits for CI jobs. After changing `.env`, run `make up`; it applies the change, restarting GitLab or registering the Runner again only when needed. When a later `git pull` adds a setting to `.env.example`, `make up` adds it to your `.env` with its default.

## What `make up` does

[`scripts/bootstrap.sh`](../scripts/bootstrap.sh), step by step:

1. **Settings and secrets:** creates `.env` from `.env.example` if it's missing, and adds any setting that's new in `.env.example`. Generates a random root password in `.secrets/root-password` (mode 600, git-ignored). It's the only secret a person needs, and it never leaves this machine.
2. **HTTPS:** creates a local certificate authority and GitLab's certificate in `.secrets/tls/` ([`scripts/tls.sh`](../scripts/tls.sh)). On later runs, it renews the certificate within 30 days of expiry, or when `GITLAB_HOST` has changed. First it checks that Docker can see the repository folder, which fails on macOS when the folder isn't shared with Docker's VM.
3. **Start:** `docker compose up -d --wait`, then waits until GitLab's sign-in page loads. If anything in `config/` has changed since GitLab started, it restarts GitLab to apply it. GitLab records a fingerprint of `config/*.rb` each time it starts and reads them, so `make up` can tell.
4. **Admin API token:** creates one with `gitlab-rails runner` inside the container, so no password or clicking is involved. It's stored in `.secrets/admin-token` (git-ignored, mode 600), expires after 7 days, and is replaced automatically when it stops working.
5. **Instance settings:** turns off public sign-up, the old runner registration tokens and passwords for Git over HTTPS, keeps projects private by default, and turns off the Web IDE's same-origin fallback, which GitLab flags as a security risk. These live in GitLab's database, so they're enforced through the API on every run.
6. **Runner:** if the Runner already has a registration that GitLab still accepts, and it was made with the current settings (job limits and sandbox settings from `.env`), it's kept. Otherwise, a new instance runner is created through the API (`POST /user/runners`) and registered with its `glrt-` authentication token. That's GitLab's current registration flow. The old shared registration tokens are deprecated; a self-hosted instance still accepts them until step 5 turns them off. Then it checks that the Runner can reach GitLab right now (`gitlab-runner verify`), and removes any leftover runner from earlier registrations.
7. **Demo project:** creates `root/scae-demo` if needed. If the files in `demo-project/` differ from `main` in GitLab, it pushes them as a new commit, which starts a pipeline.
8. **Pipeline:** waits for the pipeline of the pushed commit (or the latest one, if nothing was pushed) and fails if it doesn't pass.

The demo pipeline ([`demo-project/.gitlab-ci.yml`](../demo-project/.gitlab-ci.yml)) has two stages:
- `test` runs the unit tests with Node's built-in test runner. It also prints the memory and CPU limits of its container, so every job log shows the Runner's caps at work.
- `build` produces `dist/report.txt` as an artifact.

## Where the data lives

Everything that has to survive lives in named Docker volumes, so `make down` followed by `make up` keeps all of it:

| Volume | Holds |
|---|---|
| `scae-gitlab_gitlab-config` | `/etc/gitlab`, including **`gitlab-secrets.json`**, which decrypts CI variables and tokens in the database, and the SSH host keys. Losing it while keeping the data makes those unreadable. |
| `scae-gitlab_gitlab-data` | Repositories, the PostgreSQL database (users, pipeline history), uploads, artifacts |
| `scae-gitlab_gitlab-logs` | GitLab's logs, rotated by GitLab |
| `scae-gitlab_runner-config` | The Runner's `config.toml` and its authentication token |
| `scae-gitlab_keycloak-data` | Only with the [SSO example](sso.md): Keycloak's realm and users |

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

Versions are pinned in `compose.yaml`. [Renovate](../renovate.json) checks Docker Hub every Monday and opens one pull request that bumps GitLab and the Runner together, so the Runner stays on GitLab's major.minor. Major versions wait for approval on Renovate's dashboard. Nothing is merged automatically: a GitLab upgrade runs database migrations and can't be undone by changing the tag back. Renovate runs once the [Renovate GitHub App](https://github.com/apps/renovate) is installed on the repository. On a self-hosted GitLab it would run as a scheduled pipeline instead.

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
- **Reachable from other machines:** set `GITLAB_BIND_ADDRESS` to the server's LAN address (or `0.0.0.0`) and `GITLAB_HOST` to the name or IP address people will use, then `make up`. The certificate is issued for the new name, by a new local CA, so clients need to trust `.secrets/tls/ca.crt` again. For anything beyond a lab network, use a real certificate (see [production changes](security.md#whats-not-covered-and-what-id-change-for-production)).
- **A bigger host:** raise `PUMA_WORKER_PROCESSES`, `SIDEKIQ_CONCURRENCY` and `GITLAB_MEMORY_LIMIT` together, and `RUNNER_CONCURRENT`, `JOB_MEMORY_LIMIT`, `JOB_CPUS` for CI. Then `make up`, and `make measure` to see the effect.
- **A smaller one:** with 6 GB, set `RUNNER_CONCURRENT=1`, which brings the caps down to 5.25 GiB, about 5.7 GiB with the OS. Below that, GitLab itself doesn't fit comfortably.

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
