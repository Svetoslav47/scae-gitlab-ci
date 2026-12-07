# SSO example (Keycloak)

Back to the [README](../README.md).

An optional extra, off by default: signing in to GitLab through an identity provider, with [Keycloak](https://www.keycloak.org/) 26.8.2 standing in for the organisation's. It shows the GitLab side of SSO working end to end. It isn't a production identity system; the limits are at the end of this page.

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
2. Open https://localhost:8929, choose **Keycloak** under the sign-in form, and sign in as `alice`. GitLab creates her account on this first sign-in. The browser warns about the certificate once for each address (GitLab's and Keycloak's); accept it, or trust the local CA once ([HTTPS in the browser](security.md#https-in-the-browser)).
3. Sign out of GitLab. Open https://keycloak.localhost:8443/admin and sign in as `admin`. Switch from the **master** realm to **scae** (the realm menu at the top left, or **Manage realms**), open **Users → alice** and turn **Enabled** off.
4. Try step 2 again: Keycloak answers "Account is disabled" and GitLab never lets her in. That's what SSO is for when someone leaves: one switch, in one place.

**Add your own user** in the **scae** realm, not **master** (master holds Keycloak's own admins, and GitLab doesn't accept its users): **Users → Add user**, with a username, email, first and last name (Keycloak asks for the names at first sign-in otherwise), then **Credentials → Set password** with **Temporary** off.

**How it works**

- **Off means off.** `make sso` adds [`compose.sso.yaml`](../compose.sso.yaml) to `COMPOSE_FILE` in `.env`, so every `docker compose` command and `make` target includes it. `compose.yaml` itself is unchanged, and with SSO off none of it runs: no container, no sign-in button, and the local CA is removed from GitLab's trust store.
- **No clicks in Keycloak.** The realm, with the GitLab client and the user alice, is defined in [`sso/realm-scae.json`](../sso/realm-scae.json) and imported on Keycloak's first start. The client secret and the passwords are generated into `.secrets/sso/` and filled in at import, so none of them is in git. Keycloak imports a realm only once, so every `make up` applies the file's realm settings again (password policy, theme, title), like GitLab's instance settings; users and clients are left as people changed them in Keycloak.
- **Passwords** need at least 8 characters and can't be the username. Repeated wrong passwords lock the account for a while (brute-force protection).
- **The sign-in page** uses its own theme, [`sso/theme/scae`](../sso/theme/scae): Keycloak's standard page with an original background, a rocket's flight from liftoff to the parachute, drawn in code by [`sso/make-background.py`](../sso/make-background.py). The font, Space Grotesk (SIL Open Font License), is served by Keycloak itself, so the page loads nothing from other sites. The logo is SCAE's own, from scae-bulgaria.com.
- **The OpenID Connect settings** are in [`config/sso.rb`](../config/sso.rb):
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
- **Git still needs a token or an SSH key.** Git over HTTPS refuses passwords (see [Security](security.md)), and SSO users have no GitLab password anyway, so they use personal access tokens or SSH keys.
