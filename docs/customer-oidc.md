# Customer portal and OIDC

[简体中文](customer-oidc.zh-CN.md)

Commerce's opt-in customer portal uses a confidential OIDC client. The identity
provider owns registration and the sign-in experience. Configure an application
with authorization code, PKCE S256, a signing certificate for RS256, a single
client audience, and the exact `https://<customer-host>/customer/callback`
redirect URI. The provider must return a nonce and support `max_age` and
`auth_time` as specified by OIDC. A provider can offer sign-up in its own sign-in UI.

The Racket portal owns a browser-bound, one-use login transaction. It expires
after ten minutes and a process restart invalidates pending transactions. Run
one portal worker until the transaction store is shared. Commerce hands the
authorization code and PKCE verifier to a private process through standard
input. The process uses [go-oidc](https://github.com/coreos/go-oidc) and
[golang.org/x/oauth2](https://pkg.go.dev/golang.org/x/oauth2) for Discovery,
code exchange and JWKS-backed token verification. It returns only normalized
verified identity claims. The provider's `issuer` and `subject` map to a stable
opaque Commerce customer ID. Email is never an account ownership proof.

The portal uses a host-only Secure, HttpOnly, SameSite cookie, a server-side
session, same-origin checks and CSRF protection. Commerce sign-out revokes
the local session. The reauthentication route requests `prompt=login`
and checks that the verified authentication time is at or after the start of
that transaction. Linking and recovery require authentication within 300
seconds and, for legacy linking, a product verifier of the existing credential.

## Run an isolated portal

1. Install Commerce and its pinned runtime dependencies. Build the helper on a
   workstation or CI. Use the target architecture for a server deployment.
2. Copy [the configuration template](../deploy/oidc-client/client.json.example)
   to a service-readable private file. The client secret belongs in this file,
   never in command-line arguments or access logs.
3. Start [the standalone example](../examples/customer-portal-service.rkt) with
   a dedicated customer portal database. The program initializes the schema
   and binds only to loopback. It does not assemble a payment service or connect
   to any product. Product binding and recovery completion require explicit
   product composition.
4. Terminate HTTPS at a reverse proxy. Disable request logging for the portal
   and authorization callback unless the logger omits query strings, cookies,
   credentials and request bodies. Apply normal edge request and rate limits.

```sh
CGO_ENABLED=0 go -C deploy/oidc-client build -trimpath -o /tmp/commerce-oidc-client .
racket examples/customer-portal-service.rkt /path/to/isolated-commerce.db \
  https://customer.example /tmp/commerce-oidc-client /etc/commerce/oidc-client.json 18752
```

The Go test override permits HTTP only for numeric loopback addresses. Use
HTTPS for deployments, including an internal CA scoped to the helper when
testing with a TLS proxy and a private host. Keep the portal and identity
provider on distinct browser hosts so their host-only cookies stay separate.

## Casdoor on one host

Use an official pinned Linux release from
[Casdoor](https://github.com/casdoor/casdoor/releases) and verify the archive
checksum before extraction. Install the release, including the bundled frontend,
under a root-owned directory. The
[systemd example](../deploy/casdoor/commerce-casdoor-staging.service) starts it
as its own non-login user and caps resources. Install
[app.conf](../deploy/casdoor/app.conf.example) with mode 0640 under a private
configuration directory. Link the app config at `conf/app.conf` and the
release's `web` directory under the service working directory. Initialize
SQLite, enable WAL while the isolated instance is stopped, then verify the
listener is strictly loopback. Use a strong random bootstrap password for the
required built-in administrator, disable built-in self-registration and remove
the bootstrap password from the runtime config afterward. Create a separate
customer application and organization. Supply real verification/recovery
providers before opening self-service registrations to customers.

Validate the new [Caddy site blocks](../deploy/casdoor/Caddyfile.example) after
backing up the active config and confirming DNS ownership and certificate
issuance. Set Casdoor's `origin` and `originFrontend` to its canonical HTTPS
origin and restrict the front end to the registered callback. Treat the
issuer URL as part of each customer's durable identity. Do not promote
development mappings to a different issuer by changing the string in place.

## Database backup and recovery drill

The [backup unit](../deploy/casdoor/commerce-casdoor-backup.service) and
[timer](../deploy/casdoor/commerce-casdoor-backup.timer) are for the isolated
installation paths. Install the [backup command](../deploy/casdoor/sqlite-backup)
under `/usr/local/libexec/commerce-casdoor-sqlite-backup`. Create the backup
directory with mode 0700 and a separately managed random passphrase file with
mode 0600. The command calls the SQLite Online Backup API while the service is
running, checks the copy, and publishes a GPG-encrypted archive. Monitor the
timer result and available space.

Exercise decryption and `PRAGMA integrity_check` by restoring to a new private
path. For service recovery, stop only the affected Casdoor instance, preserve
the database and any WAL files together, install the verified copy with the
service owner and mode 0600, and start the service. Confirm Discovery, JWKS
and login. Retain a separate encrypted copy and its recovery key off the host
to cover host failure. Casdoor backup and Commerce backup are separate.

## Publy key delivery

On the same Unix host, provision the access-controlled socket described in
[Publy's deploy guide](https://github.com/turlamai/publy/blob/main/deploy/README.md#optional-customer-key-recovery).
Initialize a private nonce database with `initialize-sqlite-hosted-replay-store!`
from `commerce/hosted-replay/sqlite`. Preserve it across restarts. Pass the
following options to `customer-portal-service.rkt` before its positional
arguments. The flags are atomic as a group.

- `--publy-socket` selects the product-owned socket for ownership proof and
  delivery. Grant its group only to the two service accounts.
- `--recovery-key`, `--recovery-nonce-db`, `--recovery-issuer` and
  `--recovery-service-id` configure Publy's dedicated authenticated callback.
  Keep `/v1/recovery/*` internal at the HTTPS proxy. Continue to disable or
  redact portal request logging.
- Optionally pass `--identity-logout` with a provider logout URL on the issuer
  origin. The portal shows it for users whose provider session persists.

Binding requires the current product key and a recent, verified identity session.
Commerce reserves one delivery per account and newer identity authentication
before contacting Publy. The browser creates a non-exportable key pair and
decrypts the replacement; Commerce receives only the ciphertext. Lost or
interrupted delivery requires a fresh sign-in and a new replacement, which
invalidates the undelivered key. This flow grants no paid rights.

## Verified-email purchase for Publy

On a computer, scan the checkout QR code with the Alipay app on your phone.
On a phone, select **Open the Alipay app to pay**. If the QR code is temporarily unavailable on a computer, reload the payment options or continue on your phone.

For a Publy deployment with NowPay Direct, pass `--publy-hosted` alongside
the complete key delivery configuration and use an OIDC client configured for
email sign-in. The portal requests `openid email` and requires an ID token
with a signed email address and `email_verified: true`. Only the boolean
verification result is persisted in the portal session. Commerce's stable
customer identity is the signed issuer and case-sensitive subject.

In the isolated Casdoor customer application, enable self-signup for its
organization and configure **Magic link → Sign in or sign up**. Associate a
working Email provider with the application's `magicLink` rule. Use
`%link`, `%code` and `%expireTime` in customized mail content so the
customer can use the link in the requesting browser or enter the code there
when reading the mail on another device. Hide the separate **Signup link** sign-in item while keeping self-signup enabled so customers use a single email entry. Configure signup restrictions and
required fields so a new customer can finish with just their email. Verify
sign-in, first signup, the signed email claim and the explicit fresh-email
challenge for reauthentication on the deployed provider before redirecting
Publy's public purchase entry.

The portal obtains the product's opaque account over the private socket.
Requests are bound to the signed-in customer, and the product's Permit
decision controls active access. Existing links take precedence over
enrolling a new account. In-flight enrollment can be retried with the same
customer identity after a service or database failure.

When the portal confirms access, it guides the signed-in customer through saving a
Publy Key, connecting a WeChat Official Account, and sending a first draft from
the browser workbench or the Obsidian plugin. Both use the same account and Key.
The customer reviews and publishes the draft in WeChat.
