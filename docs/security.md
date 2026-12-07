# Security

The full risk analysis behind the README's security section. Back to the [README](../README.md).

The setup is meant to run on a server, so it's hardened as one would be, even though by default it only listens on `127.0.0.1`. Every item marked ✓ is checked by `make verify`, so it's tested rather than only configured.

## Main risks and what addresses them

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

## What's not covered, and what I'd change for production

- **Runner on its own machine.** The Docker socket risk is acceptable when the people who can push code are trusted. A production Runner belongs on a separate VM, or on autoscaled throwaway VMs (GitLab's docker-autoscaler), so a job escape can't reach GitLab or its data.
- **Process limits for jobs.** The Runner's Docker executor has no setting for the number of processes, so a fork bomb in a job is only limited by its CPU and memory caps. On a dedicated runner host, set `default-ulimits` (`nproc`) in Docker's daemon config.
- **A real certificate** from Let's Encrypt (built into GitLab) or a reverse proxy, with HSTS turned back on.
- **Sign-in:** two-factor authentication required for admins, and SSO through the organisation's identity provider (OIDC or SAML) for everyone; the [SSO example](sso.md) shows the GitLab side working. Also SMTP, so GitLab can send email.
- **Images pinned by digest** as well as by tag, so a re-pushed tag can't change what runs. Renovate can maintain the digests.
- **Scheduled, encrypted, off-site backups**, and a restore test on a spare machine (see [Backup and restore](operations.md#backup-and-restore)).
- **A pull-through registry cache** for CI images. With the `always` pull policy, every job asks Docker Hub for the current image, and Docker Hub rate-limits anonymous requests.
- **Network egress rules** for CI jobs. They can currently reach the internet, which most builds need (package downloads).
- **Monitoring and alerts:** GitLab's built-in Prometheus is off to save memory, so scrape it from outside, and alert on OOM kills, disk space and failed backups.

## HTTPS in the browser

The browser warns about the certificate because it doesn't know the local CA. Accepting the warning is fine for a local setup. To trust the CA instead:

```sh
# macOS
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain .secrets/tls/ca.crt
# Ubuntu (system tools; Firefox and Chrome keep their own stores)
sudo cp .secrets/tls/ca.crt /usr/local/share/ca-certificates/scae-gitlab-ca.crt && sudo update-ca-certificates
```

Trusting it is low-risk: the CA is **name-constrained** to `localhost`, `gitlab`, `127.0.0.0/8` and `GITLAB_HOST`. Even if its key leaked, it couldn't be used to impersonate any real website; a browser rejects a certificate for any other name signed by it. HSTS is turned off on purpose: it would make the browser insist on HTTPS for every site on `localhost`, whatever the port, breaking other local development servers.
