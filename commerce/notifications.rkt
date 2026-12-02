#lang racket/base

(provide order-notification-key order-notification-provider order-notification-order-id
         run-order-notification! order-notification-exceptions reconcile-order-notification!)

(require "private/notification-store.rkt"
         (submod "storage/sqlite.rkt" notification-connection))

(define (checked-time who now)
  (unless (and (exact-nonnegative-integer? now) (<= now (- (expt 2 63) 1801)))
    (raise-argument-error who "a non-negative SQLite epoch second within range" now))
  now)

;; The dispatch adapter receives a stable operation key and the minimum order
;; references for private routing. It must return delivered, retryable (proven
;; non-delivery), permanent (proven non-delivery), or ambiguous. It owns the
;; transport deadline and must not perform hidden transport retries.
(define (run-order-notification! database dispatch
                                 #:clock [clock current-seconds]
                                 #:lease-seconds [lease 30])
  (unless (and (exact-positive-integer? lease) (<= lease 1800))
    (raise-argument-error 'run-order-notification! "an integer from 1 to 1800" lease))
  (unless (and (procedure? dispatch) (procedure-arity-includes? dispatch 1))
    (raise-argument-error 'run-order-notification! "a one-argument dispatch procedure" dispatch))
  (define (now) (checked-time 'run-order-notification! (clock)))
  (define claimed-at (now))
  (call-with-notification-db
   database
   (lambda (db)
     (define job (claim-notification! db claimed-at (+ claimed-at lease)))
     (and job (begin-notification-send! db job (now))
          (let ([outcome (with-handlers ([exn:fail? (lambda (_) 'ambiguous)])
                           (dispatch job))])
            (record-notification-result! db job outcome (now)))))))

(define (order-notification-exceptions database #:now [now (current-seconds)])
  (call-with-notification-db
   database
   (lambda (db) (notification-exceptions db (checked-time 'order-notification-exceptions now)))
   #:read-only? #t))

(define (reconcile-order-notification! database key decision operator
                                       #:now [now (current-seconds)])
  (unless (and (string? key) (regexp-match? #px"^order-paid-v1-[a-f0-9]{64}$" key)
               (memq decision '(confirmed-delivered confirmed-not-sent redrive))
               (string? operator) (regexp-match? #px"^[A-Za-z0-9._-]{1,64}$" operator))
    (error 'reconcile-order-notification! "invalid operation key, decision or operator identifier"))
  (call-with-notification-db
   database
   (lambda (db)
     (reconcile-notification! db key decision operator
                              (checked-time 'reconcile-order-notification! now)))))
