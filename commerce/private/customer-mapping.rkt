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
         redeem-recovery-grant!)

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
    "CREATE TABLE IF NOT EXISTS commerce_recovery_grant_v1 (
       digest BLOB PRIMARY KEY NOT NULL,
       customer_id TEXT NOT NULL,
       product_id TEXT NOT NULL,
       account_id TEXT NOT NULL,
       expires_at INTEGER NOT NULL,
       redeemed_at INTEGER,
       FOREIGN KEY (product_id, account_id)
         REFERENCES commerce_customer_product_account_v1(product_id, account_id)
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
;; Consuming a grant does NOT itself rotate a product credential. A later
;; durable product-side operation protocol must handle ambiguous delivery.
(define (valid-time? now)
  (and (exact-nonnegative-integer? now) (<= now (- 9223372036854775807 300))))

(define (grant-digest token)
  (sha256-bytes (open-input-bytes (string->bytes/utf-8 token))))

(define (issue-recovery-grant! conn customer product account now)
  (check-product-account 'issue-recovery-grant! product account)
  (unless (valid-time? now) (error 'issue-recovery-grant! "invalid trusted time"))
  (unless (and (string? customer)
               (regexp-match? #px"^cus_[0-9a-f]{64}$" customer))
    (error 'issue-recovery-grant! "invalid customer identifier"))
  (define token (string-append "rec_" (substring (fresh-customer-id) 4)))
  (call-with-transaction conn
    (lambda ()
      (if (equal? (product-account-owner conn product account) customer)
          (begin
            (query-exec conn
              "INSERT INTO commerce_recovery_grant_v1
               (digest, customer_id, product_id, account_id, expires_at)
               VALUES (?, ?, ?, ?, ?)"
              (grant-digest token) customer product account (+ now 300))
            token)
          #f))
    #:option 'immediate))

(define (redeem-recovery-grant! conn product account token now)
  (check-product-account 'redeem-recovery-grant! product account)
  (unless (valid-time? now) (error 'redeem-recovery-grant! "invalid trusted time"))
  (and (string? token)
       (regexp-match? #px"^rec_[0-9a-f]{64}$" token)
       (call-with-transaction conn
         (lambda ()
           (query-exec conn
             "UPDATE commerce_recovery_grant_v1 SET redeemed_at = ?
              WHERE digest = ? AND product_id = ? AND account_id = ?
                AND redeemed_at IS NULL AND expires_at > ?
                AND EXISTS (
                  SELECT 1 FROM commerce_customer_product_account_v1 AS b
                  WHERE b.product_id = commerce_recovery_grant_v1.product_id
                    AND b.account_id = commerce_recovery_grant_v1.account_id
                    AND b.customer_id = commerce_recovery_grant_v1.customer_id)"
             now (grant-digest token) product account now)
           (= (query-value conn "SELECT changes()") 1))
         #:option 'immediate)))
