#lang racket/base

;; Internal domain boundary. Call only after a trusted identity adapter has
;; validated the issuer, subject, audience, signature and session. This module
;; does not authenticate tokens or accept browser-provided identity claims.
(require db racket/random)
(provide initialize-customer-mapping!
         lookup-customer-id
         resolve-customer-id!)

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
