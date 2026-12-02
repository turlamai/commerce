#lang racket/base

(provide initialize-notification-store! enqueue-order-paid!
         order-notification-key order-notification-provider order-notification-order-id
         claim-notification! begin-notification-send! record-notification-result!
         notification-exceptions reconcile-notification!)

(require db file/sha1 json racket/match racket/random)

(struct order-notification (key provider order-id lease-token))

(define (initialize-notification-store! db)
  (query-exec
   db
   #<<SQL
CREATE TABLE IF NOT EXISTS commerce_order_notification (
  operation_key TEXT PRIMARY KEY,
  journal_sequence INTEGER NOT NULL UNIQUE REFERENCES commerce_event_journal(sequence),
  status TEXT NOT NULL CHECK (status IN ('pending','leased','sending','delivered','review','dead')),
  attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  cycle_attempts INTEGER NOT NULL DEFAULT 0 CHECK (cycle_attempts BETWEEN 0 AND 3),
  available_at INTEGER NOT NULL CHECK (available_at >= 0),
  lease_token BLOB,
  lease_expires_at INTEGER CHECK (lease_expires_at >= 0),
  failure_code TEXT CHECK (failure_code IN ('retryable','retry-exhausted','permanent',
                                            'ambiguous','dispatch-lease-expired')),
  CHECK ((status IN ('leased','sending') AND lease_token IS NOT NULL AND lease_expires_at IS NOT NULL)
         OR (status NOT IN ('leased','sending') AND lease_token IS NULL AND lease_expires_at IS NULL))
)
SQL
   )
  (query-exec db "CREATE INDEX IF NOT EXISTS commerce_order_notification_ready
                  ON commerce_order_notification(status, available_at, journal_sequence)")
  (query-exec db "CREATE INDEX IF NOT EXISTS commerce_order_notification_lease
                  ON commerce_order_notification(status, lease_expires_at)"))

(define (enqueue-order-paid! db provider order-id sequence now)
  (define digest
    (bytes->hex-string
     (sha256-bytes (jsexpr->bytes (list "order-paid-v1" provider order-id)))))
  (query-exec db "INSERT INTO commerce_order_notification
                  (operation_key, journal_sequence, status, available_at)
                  VALUES (?, ?, 'pending', ?)
                  ON CONFLICT(operation_key) DO NOTHING"
              (string-append "order-paid-v1-" digest) sequence now))

(define (expire-sends! db now)
  (query-exec db "UPDATE commerce_order_notification
                  SET status = 'review', failure_code = 'dispatch-lease-expired',
                      lease_token = NULL, lease_expires_at = NULL
                  WHERE status = 'sending' AND lease_expires_at <= ?" now))

(define (claim-notification! db now lease-expires)
  (call-with-transaction
   db
   (lambda ()
     (expire-sends! db now)
     (define due
       (query-maybe-row
        db
        #<<SQL
SELECT n.operation_key, j.provider, j.order_id
FROM commerce_order_notification AS n
JOIN commerce_event_journal AS j ON j.sequence = n.journal_sequence
WHERE (n.status = 'pending' AND n.available_at <= ?1)
   OR (n.status = 'leased' AND n.lease_expires_at <= ?1)
ORDER BY n.available_at, n.journal_sequence
LIMIT 1
SQL
        now))
     (match due
       [#f #f]
       [(vector key provider order-id)
        (define token (crypto-random-bytes 32))
        (query-exec db "UPDATE commerce_order_notification
                        SET status = 'leased', lease_token = ?, lease_expires_at = ?
                        WHERE operation_key = ?" token lease-expires key)
        (order-notification key provider order-id token)]))
   #:option 'immediate))

(define (begin-notification-send! db job now)
  (and (query-maybe-value db
                #<<SQL
UPDATE commerce_order_notification
SET status = 'sending', attempts = attempts + 1, cycle_attempts = cycle_attempts + 1
WHERE operation_key = ? AND lease_token = ? AND status = 'leased' AND lease_expires_at > ?
RETURNING attempts
SQL
                (order-notification-key job) (order-notification-lease-token job) now)
       #t))

(define (record-notification-result! db job outcome now)
  (call-with-transaction
   db
   (lambda ()
     (expire-sends! db now)
     (define key (order-notification-key job))
     (define cycle
       (query-maybe-value db "SELECT cycle_attempts FROM commerce_order_notification
                              WHERE operation_key = ? AND status = 'sending' AND lease_token = ?"
                          key (order-notification-lease-token job)))
     (cond
       [(not cycle) #f]
       [else
        (define-values (status available failure)
          (case outcome
            [(delivered) (values 'delivered now sql-null)]
            [(permanent) (values 'dead now "permanent")]
            [(retryable)
             (if (= cycle 3)
                 (values 'dead now "retry-exhausted")
                 (values 'pending (+ now (* cycle 30)) "retryable"))]
            [else (values 'review now "ambiguous")]))
        (query-exec db "UPDATE commerce_order_notification
                        SET status = ?, available_at = ?, failure_code = ?,
                            lease_token = NULL, lease_expires_at = NULL
                        WHERE operation_key = ?"
                    (symbol->string status) available failure key)
        status]))
   #:option 'immediate))

(define (notification-exceptions db now)
  (for/list
      ([(key status attempts failure)
        (in-query db
                  #<<SQL
SELECT operation_key,
       CASE WHEN status = 'sending' THEN 'review' ELSE status END,
       attempts,
       CASE WHEN status = 'sending' THEN 'dispatch-lease-expired' ELSE failure_code END
FROM commerce_order_notification
WHERE status IN ('review','dead') OR (status = 'sending' AND lease_expires_at <= ?)
ORDER BY journal_sequence
SQL
                  now)])
    (hasheq 'operation_key key 'status status 'attempts attempts 'failure failure)))

(define (reconcile-notification! db key decision operator now)
  (define-values (expected next)
    (case decision
      [(confirmed-delivered) (values "review" 'delivered)]
      [(confirmed-not-sent) (values "review" 'pending)]
      [(redrive) (values "dead" 'pending)]))
  (call-with-transaction
   db
   (lambda ()
     (expire-sends! db now)
     (and (query-maybe-value
           db
           #<<SQL
UPDATE commerce_order_notification
SET status = ?1, available_at = ?2, failure_code = NULL,
    cycle_attempts = CASE WHEN ?1 = 'pending' THEN 0 ELSE cycle_attempts END
WHERE operation_key = ?3 AND status = ?4
RETURNING operation_key
SQL
           (symbol->string next) now key expected)
          (begin
            (query-exec db "INSERT INTO commerce_operator_audit
                            (action, operator, reason, subject, created_at)
                            VALUES ('notification-reconcile', ?, ?, ?, ?)"
                        operator (symbol->string decision) key now)
            next)))
   #:option 'immediate))
