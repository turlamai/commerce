# Security

Commerce crosses money, identity, and product-rights trust boundaries. Secure
defaults are part of the domain model, not deployment polish.

## Threats in scope

- forged, modified, replayed, duplicated, delayed, or reordered webhooks;
- event-id reuse with different content;
- amount, currency, offer, or subject substitution;
- test/live environment confusion;
- leaked provider secrets or Permit signing keys;
- double issuance after retry or worker crash;
- logs/backups exposing personal or payment-adjacent data;
- an operator replaying the wrong event or issuing the wrong entitlement;
- a compromised product client attempting to mint rights.

## Rules

1. Authenticate exact raw input before canonical parsing.
2. Persist the authenticated raw event and its digest before acknowledgement.
3. Use exact minor-unit integers and compare expected amount/currency.
4. Bind provider product/price identifiers to a configured Offer server-side.
5. Treat redirects and client claims as untrusted hints.
6. Make projection and outbox insertion atomic.
7. Make every consumer idempotent and crash-replayable.
8. Keep products unable to construct verified payment facts or sign credentials.
9. Redact secrets and personal data structurally before logging.
10. Separate live/test databases, secrets, keys, provider ids, and hostnames.

For Pancake, `commerce/pancake` copies and authenticates the exact raw bytes
before JSON parsing. Callers must name the environment; the verifier never
tries production and test keys in sequence. Its 45-minute past window covers
provider retries while the one-minute future window limits clock-skew
acceptance. Duplicate signature fields, duplicate top-level JSON fields, and a
signed payload whose `mode` disagrees with the selected environment fail
closed. Durable `(provider, event-id)` journal idempotency remains mandatory.

After webhook authentication, a one-time purchase is actively read through the
signed merchant GraphQL endpoint. Commerce accepts it only when order id,
completed status, environment, store, random checkout-binding reference,
provider product, succeeded payment id, currency, and exact minor-unit amount
all match server-side expectations. The binding resolves to an opaque stable
subject locally; email, redirect parameters, metadata, and provider customer
identities cannot select the entitlement owner. GraphQL responses are size and
time bounded, redirects and implicit transport retries are disabled, and
retryable provider unavailability remains distinct from terminal semantic
rejection.

Pancake authentication and active-order failures expose typed codes and minimal
metadata only.
Raw payloads, signature headers, decoded signatures, key contents, underlying
parser/crypto/transport messages, GraphQL error messages, and customer/order
values are forbidden from ordinary errors and logs. A SHA-256 payload digest
is safe correlation metadata.

SQLite journal rows are protected against application-level `UPDATE` and
`DELETE` by schema triggers. The journal API also recomputes the SHA-256 digest
from a private copy of the authenticated bytes before writing. These controls
do not replace filesystem access control, encrypted backups, or host security.

Schema v2 keeps journal evidence immutable while projections remain rebuildable
views. A projector conflict cannot alter the previous order or create issuance
work: it writes only a typed blocked marker. Order, outbox, and projected marker
writes otherwise commit or roll back together. Pending outbox rows are workflow
state, not credentials or authorization evidence.

Offer-to-Permit mapping resolves an immutable policy id and delegates closed
snapshot validation and serialization to the published `permit/issuer` API.
Commerce rejects unknown/deleted Offers, product-scope mismatch, unsupported
subscription policy, and issuer/subject/entitlement lineage mismatch before a
signer is involved. The returned bytes are the only bytes a future signer may
consume; rebuilding their JSON would violate Permit's exact-byte boundary.

## Customer identity

The opt-in [OIDC portal](customer-oidc.md) puts provider verification behind a
private process boundary. Only the helper's authenticated issuer and opaque
subject can select a customer. A callback needs the browser cookie and an
unexpired transaction. Commerce consumes the transaction atomically before
exchanging the code. Verified authentication time gates sensitive actions.
Operator configuration fixes provider and redirect origins. Query strings,
login state, cookies, ID tokens and product credentials are excluded from
ordinary logs.

The [Casdoor staging mail relay](../deploy/casdoor/mail-relay.md) uses an
encrypted SMTP credential and accepts only the configured test recipient from
the local Casdoor service UID. SMTP failures surface as failed send requests.
The relay keeps message bodies and codes out of its logs.

## Key custody

No production private key or provider secret is committed, bundled, printed, or
stored in ordinary configuration. Environment variables are acceptable only as
a deployment injection mechanism, not as a long-term secret-management design.

Both `issuance-worker` and `issuance-result` are opaque to diagnostic
formatting, preventing accidental printing of a signing-key field or the
one-time claim token returned by a successful issuance. This does not
isolate memory or permissions. The local `all` role combines the edge and
signer and is refused in production. Production uses separate `edge` and
`issuer` roles and OS identities so the HTTP process cannot read the signing
key; effective permissions still require deployment evidence (ADR-0020).
Key identifiers and
rotation state are recorded with every issuance.

Signing authority is bounded by the verified-evidence boundary
(ADR-0020, issue #10), **when the issuance worker is assembled with an
`#:evidence-verifier`**: the issuer role then re-verifies journaled provider
signatures offline with issuer-held public keys and the pinned catalog
price before any grant is signed, so a compromised HTTP edge that forges
journal, projection, or outbox rows cannot obtain or redirect a
credential: the claimed outbox Offer and subject must match the journaled
event, the subject must match the append-only checkout binding the order
was minted for, and the amount must match the pinned catalog price.
Withdrawals re-verify the journaled signed refund-query proof the same
way. Creating new checkouts for arbitrary subjects remains a legitimate
edge operation owned by the product's identity boundary; see ADR-0020
for the full list of residuals.

`make-issuance-worker` defaults `#:evidence-verifier` to `#f` so fixture-only
tests and the mock walkthrough can drive the state machine without provider
keys. That default is **not** a production configuration: every deployed
issuer must pass a verifier built with the provider's pinned public keys. A
worker created without one signs recorded rights intents without offline
re-authentication of the journaled payment evidence.

## Customer identity

Commerce stores an opaque stable subject id established by a verified product
or identity flow. Email, name, and provider customer ids are mappings or
display/contact data. A change of email must not create a new entitlement owner
or grant access to an existing one without a verified recovery flow owned by
the product or identity service.

## Offline limits

Commerce cannot revoke a credential held by a permanently offline, locally
controlled client. Products requiring timely refund enforcement, subscription
expiry, or device reclamation use activation leases or another explicit online
mechanism. Documentation and UI must not promise stronger control than the
system provides.

## Security evidence before production

- captured valid/invalid provider fixtures;
- replay, reordering, amount-conflict, signature-failure, and timeout tests;
- redaction tests against emitted logs and failure artifacts;
- transactional crash tests at every journal/projection/outbox boundary;
- restore rehearsal from encrypted backups;
- staging and production key-rotation drills;
- operator runbooks exercised without direct database editing.


## Signed return reconciliation

ADR-0025 admits an explicit Alipay recovery source only when the original
provider-signed page return and independently signed successful order query
agree with durable checkout state. The raw return alone grants no rights. The
issuer requires its own trusted `#:alipay-app-id` and `#:alipay-seller-id` along
with the provider public key and catalog, re-verifies BOTH raw proofs and the
signed query payment time, and compares the complete canonical event. Proof
inputs cannot choose the expected merchant. Missing query evidence, forged
return/query, wrong merchant/account/amount/time or changed event data refuse
before signing. Store original raw proofs privately; ordinary logs must never
contain the returned query string or query body.

## Opt-in notification diagnosis

The operator observer example preserves bounded original notification bytes in
an AES-256-GCM encrypted private spool before invoking the existing Alipay
handler. Capture is not authentication or payment acceptance. Only the native
signature, immutable binding, signed active query and journal decision may
produce the provider acknowledgement. Ordinary observer metadata is limited
to correlation id, receipt time, body length/digest, content-type class and
status/acknowledgement class; raw parameters, headers, addresses, signatures
and errors are not logged. Provision a distinct capture key and private
spool, monitor its explicit record limit, and remove captures when the case is
closed under the operator's retention policy. Capture/storage failure returns
503 rather than pretending the notification was processed. No public decrypt
or diagnostics endpoint is supplied.


## Prepaid reconciliation

Calendar-duration issuer work re-authenticates all scoped journal facts,
including the provider-signed paid time, against its pinned merchant/catalog.
Order projections cannot select the aggregate expiry. Completion compares the
complete scoped journal inside its write transaction; changed evidence refuses
publication. Schema v9 append-only checkpoints record which refunds the issued
snapshot reflects, including retained grants backed by other orders. Checkpoints
are not payment evidence and do not remove the shared-writable-database residual
risk. See ADR-0026.
