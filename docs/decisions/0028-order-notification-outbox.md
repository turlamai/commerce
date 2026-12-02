# ADR-0028 Order payment notification outbox

The first notification records a one-time order's transition to paid and
unrefunded. Projected subscription renewals and a payment for an order already
known to be refunded do not enqueue it. Commit the order, issuance work,
notification and projection marker in one SQLite transaction. Schema v11
adds the notification queue without backfilling previously projected orders.
The operation key is the SHA-256 of a versioned JSON tuple of operation,
provider and order. Backups retain that key and the queue's recovery state.

Workers claim one due row under an expiring, fresh lease token. An expired
claim can be reclaimed if dispatch has not begun. Before calling the external
adapter, commit a sending marker and count the attempt. An expired sending
lease or an uncertain outcome enters review. A different worker never sends
a reviewed operation automatically. A definite, retryable non-delivery
schedules the next attempt after 30 or 60 seconds. A third such failure or a
permanent non-delivery enters the dead-letter queue.

Only the live lease can record a dispatch result. Reconciliation records
one of three explicit dispositions in the same transaction as its audit
entry. Confirmed delivery finishes an ambiguous row. Confirmed non-delivery
redrives an ambiguous row. An explicit redrive can reopen a dead letter. Each
redrive gets a fresh retry budget and preserves the operation key and lifetime
attempt count. An adapter exception or unrecognized result is ambiguous.
The adapter owns timeouts and any provider-specific lookup or deduplication.

The queue stores the journal sequence, operation key and typed status only.
The worker obtains routing identifiers from the accepted journal, while
operator listings omit order and customer identifiers, payloads and errors
from the provider. Notification recovery cannot create or alter payment
evidence, issuance work or entitlements.
