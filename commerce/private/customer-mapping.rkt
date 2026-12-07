#lang racket/base

;; Internal domain boundary. Call only after a trusted identity adapter has
;; validated the issuer, subject, audience, signature and session. This module
;; does not authenticate tokens or accept browser-provided identity claims.
(require db racket/random openssl/sha1)
(provide initialize-customer-mapping!
         lookup-customer-id
         resolve-customer-id!
         bind-product-account!
         product-account-owner
         customer-product-accounts
         issue-recovery-grant!
         issue-key-delivery!
         claim-account-binding-attempt!
         redeem-recovery-grant!
         recover-redemption-status
         recovery-operation-status
         complete-recovery-operation!)

(define (check-identity who issuer subject)
  (unless (and (string? issuer) (<= 1 (string-length issuer) 2048)
               (string? subject) (<= 1 (string-length subject) 255))
    (error who "invalid authenticated identity")))

(define (initialize-customer-mapping! conn)
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_customer_identity_v1 (
       issuer TEXT NOT NULL COLLATE BINARY,
       subject TEXT NOT NULL COLLATE BINARY,
       customer_id TEXT NOT NULL UNIQUE,
       PRIMARY KEY (issuer, subject)
     )")
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_customer_product_account_v1 (
       product_id TEXT NOT NULL COLLATE BINARY,
       account_id TEXT NOT NULL COLLATE BINARY,
       customer_id TEXT NOT NULL,
       PRIMARY KEY (product_id, account_id),
       FOREIGN KEY (customer_id) REFERENCES commerce_customer_identity_v1(customer_id)
     )")
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_customer_web_session_v1 (
       digest BLOB PRIMARY KEY NOT NULL,
       csrf_digest BLOB NOT NULL,
       customer_id TEXT NOT NULL,
       authenticated_at INTEGER NOT NULL,
       created_at INTEGER NOT NULL,
       expires_at INTEGER NOT NULL,
       revoked_at INTEGER,
       FOREIGN KEY (customer_id) REFERENCES commerce_customer_identity_v1(customer_id)
     )")
  (unless (member "email_verified"
                  (for/list ([row (in-list (query-rows conn "PRAGMA table_info(commerce_customer_web_session_v1)"))])
                    (vector-ref row 1)))
    (query-exec conn "ALTER TABLE commerce_customer_web_session_v1 ADD COLUMN email_verified INTEGER NOT NULL DEFAULT 0"))
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_recovery_grant_v1 (
       digest BLOB PRIMARY KEY NOT NULL,
       customer_id TEXT NOT NULL,
       product_id TEXT NOT NULL,
       account_id TEXT NOT NULL,
       expires_at INTEGER NOT NULL,
       redeemed_at INTEGER,
       operation_id TEXT UNIQUE,
       completed_at INTEGER,
       FOREIGN KEY (product_id, account_id)
         REFERENCES commerce_customer_product_account_v1(product_id, account_id)
     )")
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_customer_key_delivery_v1 (
       product_id TEXT NOT NULL COLLATE BINARY,
       account_id TEXT NOT NULL COLLATE BINARY,
       authenticated_at INTEGER NOT NULL,
       PRIMARY KEY (product_id, account_id),
       FOREIGN KEY (product_id, account_id)
         REFERENCES commerce_customer_product_account_v1(product_id, account_id)
     )")
  (query-exec conn
    "CREATE TABLE IF NOT EXISTS commerce_customer_binding_attempt_v1 (
       customer_id TEXT PRIMARY KEY NOT NULL,
       minute INTEGER NOT NULL,
       attempts INTEGER NOT NULL,
       FOREIGN KEY (customer_id) REFERENCES commerce_customer_identity_v1(customer_id)
     )"))

(define (lookup-customer-id conn issuer subject)
  (check-identity 'lookup-customer-id issuer subject)
  (query-maybe-value conn
    "SELECT customer_id FROM commerce_customer_identity_v1
     WHERE issuer = ? AND subject = ?" issuer subject))

(define (fresh-customer-id)
  (define alphabet "0123456789abcdef")
  (string-append "cus_"
    (list->string
      (for*/list ([b (in-bytes (crypto-random-bytes 32))]
                  [n (in-list (list (quotient b 16) (remainder b 16)))])
        (string-ref alphabet n)))))

;; SQLite's unique constraint is the concurrency boundary. The INSERT and
;; read are separate statements; the mapping is immutable through this API.
;; No automatic linking by email and no reassignment of existing identities.
(define (resolve-customer-id! conn issuer subject)
  (check-identity 'resolve-customer-id! issuer subject)
  (or (lookup-customer-id conn issuer subject)
      (begin
        (query-exec conn
          "INSERT INTO commerce_customer_identity_v1
             (issuer, subject, customer_id) VALUES (?, ?, ?)
           ON CONFLICT(issuer, subject) DO NOTHING"
          issuer subject (fresh-customer-id))
        (or (lookup-customer-id conn issuer subject)
            (error 'resolve-customer-id! "customer mapping not found")))))

;; The caller MUST have independently verified both the customer session
;; and control of the product account. This is not an authentication API.
;; Do not derive ownership from an email address or an order number.
(define (check-product-account who product account)
  (unless (and (string? product) (<= 1 (string-length product) 256)
               (string? account) (<= 1 (string-length account) 256))
    (error who "invalid product account scope")))

(define (product-account-owner conn product account)
  (check-product-account 'product-account-owner product account)
  (query-maybe-value conn
    "SELECT customer_id FROM commerce_customer_product_account_v1
     WHERE product_id = ? AND account_id = ?" product account))

(define (bind-product-account! conn customer product account)
  (check-product-account 'bind-product-account! product account)
  (unless (and (string? customer)
               (regexp-match? #px"^cus_[0-9a-f]{64}$" customer))
    (error 'bind-product-account! "invalid customer identifier"))
  ;; INSERT SELECT prevents orphan bindings even on a connection that has
  ;; not enabled foreign-key enforcement. Conflict never transfers ownership.
  (query-exec conn
    "INSERT INTO commerce_customer_product_account_v1
       (product_id, account_id, customer_id)
     SELECT ?, ?, customer_id FROM commerce_customer_identity_v1
     WHERE customer_id = ?
     ON CONFLICT(product_id, account_id) DO NOTHING"
    product account customer)
  (equal? (product-account-owner conn product account) customer))

(define (customer-product-accounts conn customer product)
  (check-product-account 'customer-product-accounts product customer)
  (query-list conn
    "SELECT account_id FROM commerce_customer_product_account_v1
     WHERE customer_id = ? AND product_id = ? ORDER BY account_id"
    customer product))

;; Internal prototype: caller must establish recent authenticated customer
;; identity on issuance and authenticated product-service identity on redemption.
;; Consuming a grant reserves a durable operation, not a rotated credential.
;; The product must persist the operation ID with its rotation atomically.
;; A trusted product adapter may inspect or acknowledge the operation.
(define (valid-time? now)
  (and (exact-nonnegative-integer? now) (<= now (- 9223372036854775807 300))))

(define (grant-digest token)
  (sha256-bytes (open-input-bytes (string->bytes/utf-8 token))))

(define (insert-recovery-grant! conn customer product account now)
  (define token (string-append "rec_" (substring (fresh-customer-id) 4)))
  (query-exec conn
    "INSERT INTO commerce_recovery_grant_v1
     (digest, customer_id, product_id, account_id, expires_at)
     VALUES (?, ?, ?, ?, ?)"
    (grant-digest token) customer product account (+ now 300))
  token)

(define (issue-recovery-grant! conn customer product account now)
  (check-product-account 'issue-recovery-grant! product account)
  (unless (valid-time? now) (error 'issue-recovery-grant! "invalid trusted time"))
  (unless (and (string? customer)
               (regexp-match? #px"^cus_[0-9a-f]{64}$" customer))
    (error 'issue-recovery-grant! "invalid customer identifier"))
  (call-with-transaction conn
    (lambda ()
      (and (equal? (product-account-owner conn product account) customer)
           (insert-recovery-grant! conn customer product account now)))
    #:option 'immediate))

;; Reserve at most one delivery per newer provider authentication. Persist the
;; fence and grant together before any network call. Lost responses require a
;; fresh login and a new grant, never redelivery of a prior plaintext key.
(define (issue-key-delivery! conn customer product account authenticated-at now)
  (check-product-account 'issue-key-delivery! product account)
  (unless (and (valid-time? now) (valid-time? authenticated-at)
               (<= 0 (- now authenticated-at) 300))
    (error 'issue-key-delivery! "invalid authentication time"))
  (call-with-transaction conn
    (lambda ()
      (cond
        [(not (equal? (product-account-owner conn product account) customer)) 'denied]
        [else
         (query-exec conn
           "INSERT INTO commerce_customer_key_delivery_v1 VALUES (?, ?, ?)
            ON CONFLICT (product_id, account_id) DO UPDATE SET
              authenticated_at = excluded.authenticated_at
            WHERE excluded.authenticated_at > authenticated_at"
           product account authenticated-at)
         (if (= 1 (query-value conn "SELECT changes()"))
             (cons (insert-recovery-grant! conn customer product account now)
                   (string-append "op_" (substring (fresh-customer-id) 4)))
             'fresh-sign-in-required)]))
    #:option 'immediate))

(define (claim-account-binding-attempt! conn customer now)
  (define minute (quotient now 60))
  (call-with-transaction conn
    (lambda ()
      (query-exec conn
        "INSERT INTO commerce_customer_binding_attempt_v1 VALUES (?, ?, 1)
         ON CONFLICT(customer_id) DO UPDATE SET
           minute = excluded.minute,
           attempts = CASE WHEN excluded.minute > minute THEN 1 ELSE attempts + 1 END
         WHERE excluded.minute > minute OR (excluded.minute = minute AND attempts < 8)"
        customer minute)
      (= 1 (query-value conn "SELECT changes()")))
    #:option 'immediate))

(define (redeem-recovery-grant! conn product account token now #:operation-id [operation-id #f])
  (check-product-account 'redeem-recovery-grant! product account)
  (unless (valid-time? now) (error 'redeem-recovery-grant! "invalid trusted time"))
  (when (and operation-id (not (valid-operation-id? operation-id)))
    (error 'redeem-recovery-grant! "invalid operation identifier"))
  (define actual-operation-id
    (or operation-id (string-append "op_" (substring (fresh-customer-id) 4))))
  (and (string? token)
       (regexp-match? #px"^rec_[0-9a-f]{64}$" token)
       (call-with-transaction conn
         (lambda ()
           (query-exec conn
             "UPDATE commerce_recovery_grant_v1 SET redeemed_at = ?, operation_id = ?
              WHERE digest = ? AND product_id = ? AND account_id = ?
                AND redeemed_at IS NULL AND expires_at > ?
                AND NOT EXISTS (SELECT 1 FROM commerce_recovery_grant_v1 AS other
                  WHERE other.operation_id = ?)
                AND NOT EXISTS (
                  SELECT 1 FROM commerce_recovery_grant_v1 AS pending
                  WHERE pending.product_id = commerce_recovery_grant_v1.product_id
                    AND pending.account_id = commerce_recovery_grant_v1.account_id
                    AND pending.redeemed_at IS NOT NULL
                    AND pending.completed_at IS NULL)
                AND EXISTS (
                  SELECT 1 FROM commerce_customer_product_account_v1 AS b
                  WHERE b.product_id = commerce_recovery_grant_v1.product_id
                    AND b.account_id = commerce_recovery_grant_v1.account_id
                    AND b.customer_id = commerce_recovery_grant_v1.customer_id)"
             now actual-operation-id
             (grant-digest token) product account now actual-operation-id)
           (= (query-value conn "SELECT changes()") 1))
         #:option 'immediate)))

;; Operation IDs are non-secret correlation identifiers, NOT authorization.
;; Only an authenticated and product-scoped service may call these functions.
(define (valid-operation-id? value)
  (and (string? value) (regexp-match? #px"^op_[0-9a-f]{64}$" value)))

(define (recovery-operation-status conn product account operation-id)
  (check-product-account 'recovery-operation-status product account)
  (unless (valid-operation-id? operation-id)
    (error 'recovery-operation-status "invalid operation identifier"))
  (define row
    (query-maybe-row conn
      "SELECT completed_at FROM commerce_recovery_grant_v1
       WHERE operation_id = ? AND product_id = ? AND account_id = ?
         AND redeemed_at IS NOT NULL"
      operation-id product account))
  (and row (if (sql-null? (vector-ref row 0)) 'pending 'completed)))

(define (complete-recovery-operation! conn product account operation-id now)
  (check-product-account 'complete-recovery-operation! product account)
  (unless (and (valid-operation-id? operation-id) (valid-time? now))
    (error 'complete-recovery-operation! "invalid operation identifier or trusted time"))
  (call-with-transaction conn
    (lambda ()
      (query-exec conn
        "UPDATE commerce_recovery_grant_v1 SET completed_at = ?
         WHERE operation_id = ? AND product_id = ? AND account_id = ?
           AND redeemed_at IS NOT NULL AND redeemed_at <= ?
           AND completed_at IS NULL"
        now operation-id product account now)
      (eq? 'completed (recovery-operation-status conn product account operation-id)))
    #:option 'immediate))

;; Reconcile an ambiguous redemption response using the exact original
;; grant and caller-persisted operation ID. Never authorize a new rotation
;; from this lookup: the product must resume the same durable operation.
;; The authenticated service adapter must enforce product/account scope.
(define (recover-redemption-status conn product account token operation-id)
  (check-product-account 'recover-redemption-status product account)
  (unless (valid-operation-id? operation-id)
    (error 'recover-redemption-status "invalid operation identifier"))
  (and (string? token)
       (regexp-match? #px"^rec_[0-9a-f]{64}$" token)
       (let ([row (query-maybe-row conn
                    "SELECT g.completed_at
                     FROM commerce_recovery_grant_v1 AS g
                     JOIN commerce_customer_product_account_v1 AS b
                       ON b.product_id = g.product_id AND b.account_id = g.account_id
                      AND b.customer_id = g.customer_id
                     WHERE g.digest = ? AND g.operation_id = ?
                       AND g.product_id = ? AND g.account_id = ?
                       AND g.redeemed_at IS NOT NULL"
                    (grant-digest token) operation-id product account)])
         (and row (if (sql-null? (vector-ref row 0)) 'pending 'completed)))))
