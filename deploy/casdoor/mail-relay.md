# Casdoor staging email

Use a separate application on the loopback-only Casdoor staging instance to
validate registration and password reset through Resend. The relay accepts only
the configured test recipient and does not store message bodies, verification
codes, or the SMTP credential in the Casdoor database. Production needs its own
configuration and delivery drill.

Install `resend-mail-relay.py` as
`/opt/commerce-casdoor-staging/mail-relay.py`. Install
`commerce-casdoor-mail-staging.service` in the systemd unit directory. Replace
`CASDOOR_UID` in `mail-relay.nft.example` with the numeric UID of the
`commerce-casdoor` service account and install it as
`/etc/commerce-casdoor-staging/mail-relay.nft`. Validate the rules using
`nft -c -f` before starting the service. This dedicated nftables table restricts
the loopback port to the Casdoor service UID while the relay is running.

In the root-owned `/etc/commerce-casdoor-staging/mail-relay.env`, set
`CASDOOR_TEST_MAIL_RECIPIENT` to the authorized test address. Install a
systemd-encrypted credential named `resend-key` in
`/etc/credstore.encrypted/commerce-staging-resend`. Use a Resend key scoped to
sending from `notify.jrtx.site`, and feed it to `systemd-creds encrypt` over
standard input. Reload systemd and enable the staging relay. A GET request to
`http://127.0.0.1:18754/health` should return 204 under the Casdoor service UID
and be rejected under other local UIDs.

In the staging Casdoor console, assign two Custom HTTP Email providers to an
isolated application. Use the `signup` and `forget` application provider rules,
separate email subjects, and `%s` in each body for the code. Both providers POST
JSON to `http://127.0.0.1:18754/send` and use
`no-reply@notify.jrtx.site` as their sender. Set the Email signup item to require
verification. Verify the registration code, the password change, and the new
password login. Check both delivery events in Resend and remove the test user.

To disable this staging integration, disable the relay unit and remove the two
provider references from the isolated test application. The unit removes its
dedicated nftables table when it stops. Leave the shared staging application
and the public identity route outside this rollout.

## Production mail

Use a separate Casdoor service identity, SQLite database, and canonical HTTPS
issuer. Initialize the administrator on loopback, disable the built-in self-signup,
generate a fresh OIDC signing certificate, and allow only the exact customer portal
callback. Independently back up and restore the identity database before making the
public routes live.

Install the same relay as `/opt/commerce-casdoor/resend-mail-relay.py` and use
`commerce-casdoor-mail.service`. Put the encrypted `resend-key` credential at
`/etc/credstore.encrypted/commerce-resend`. Use the production nftables example with
the production Casdoor service UID and install it at
`/etc/commerce-casdoor/mail-relay.nft`. The staging policy remains restricted to
its configured address. The production unit accepts one destination per
request, enforces a short global send interval, and counts attempts against
the UTC daily limit in a private SQLite state directory. Set the daily limit
below the provider quota when that quota is shared with staging.

Point the production Email providers to `http://127.0.0.1:18854/send`. Keep the
port private and confirm that other local UIDs cannot reach it. Verify Casdoor's
canonical issuer and JWKS, verify that signup requires a valid email code, and
check that the production proxy blocks recovery callbacks defined for private
service-to-service use. Keep the production account-recovery and payment
configurations independent.
