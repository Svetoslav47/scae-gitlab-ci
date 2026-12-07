# Sign-in through Keycloak with OpenID Connect: the optional SSO example. Loaded by gitlab.rb
# only when compose.sso.yaml is in use (`make sso`), which sets SCAE_SSO_ISSUER and provides
# the client secret. GitLab finds Keycloak's endpoints and signing keys through the issuer's
# discovery document.

# GitLab trusts the certificates in /etc/gitlab/trusted-certs in addition to the public ones.
# The local CA is copied there (GitLab changes files in that folder, so it can't be a
# read-only mount), so GitLab accepts Keycloak's certificate. gitlab.rb removes it again when
# the SSO example is turned off.
require 'fileutils'
FileUtils.mkdir_p('/etc/gitlab/trusted-certs')
FileUtils.cp('/run/secrets/gitlab_ca', '/etc/gitlab/trusted-certs/scae-local-ca.crt')

# "Sign in with Keycloak" creates the GitLab account on first sign-in. Public sign-up stays
# off: only people Keycloak lets in can get an account this way.
gitlab_rails['omniauth_enabled'] = true
gitlab_rails['omniauth_allow_single_sign_on'] = ['openid_connect']
gitlab_rails['omniauth_block_auto_created_users'] = false

gitlab_rails['omniauth_providers'] = [
  {
    name: 'openid_connect',
    label: 'Keycloak',
    args: {
      name: 'openid_connect',
      scope: %w[openid profile email],
      response_type: 'code',
      issuer: ENV.fetch('SCAE_SSO_ISSUER'),
      discovery: true,
      # The client authenticates with its secret, and PKCE ties the code to this sign-in, so
      # a stolen authorization code can't be redeemed elsewhere.
      client_auth_method: 'basic',
      pkce: true,
      # Accounts are keyed by Keycloak's stable user ID (sub), so renaming a user in Keycloak
      # doesn't create a second GitLab account.
      uid_field: 'sub',
      client_options: {
        identifier: 'gitlab',
        secret: File.read('/run/secrets/oidc_client_secret').strip,
        redirect_uri: "#{ENV.fetch('GITLAB_EXTERNAL_URL')}/users/auth/openid_connect/callback"
      }
    }
  }
]
