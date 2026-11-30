#lang racket/base

;; Application boundary for authenticated customer actions. The session must
;; originate from the trusted identity adapter, never from request JSON.
;; The HTTP layer must additionally enforce session revocation and CSRF.
(provide customer-linked-accounts customer-request-recovery!)
(require "customer-identity.rkt" "customer-mapping.rkt")

(define (customer-linked-accounts conn session product #:now now)
  (and (customer-session-active? session now)
       (customer-product-accounts conn (customer-session-id session) product)))

(define (customer-request-recovery! conn session product account #:now now)
  (and (customer-session-recent? session now)
       (issue-recovery-grant! conn (customer-session-id session)
                             product account now)))
