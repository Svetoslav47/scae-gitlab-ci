# How this was tested

Back to the [README](../README.md).

**On an empty machine.** A new Colima VM (8 GB, 4 CPUs, Ubuntu 24.04, no images or volumes) and a fresh `git clone`, following only the README. Last run on the final version:

| Step | Result |
|---|---|
| `make up`, including the image download | 6 minutes, first pipeline passed |
| `make verify-restart` | all checks passed, data survived `down`/`up`, 2 minutes |
| `make up` again | nothing changed: Runner kept, nothing pushed |
| OOM kills | 0 |
| `make purge` | 0 containers, 0 volumes, 0 networks, 0 images left |

`make verify-backup` was run separately on the main setup: all data restored, in about 5 minutes.

The first such run found one problem, now fixed. With the clone outside the home folder, the run failed late with a confusing error, because Colima's VM couldn't see that folder. `make up` now checks this first and says what to do.

**On a bare Ubuntu VM.** A new Ubuntu 24.04 VM (8 GB, 4 CPUs) with no Docker and no `make`, and the README's one-paste snippet for bare Ubuntu, unchanged. It installed the tools and Docker 29.10.1 with Compose v5.8.1, then ran `make up && make verify`: all checks passed, in 9½ minutes including every download, with 0 OOM kills.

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
