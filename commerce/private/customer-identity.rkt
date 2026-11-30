#lang racket/base
;; Trusted identity adapter boundary. This module is not a JWT verifier.
;; The deployment must provide a mature OIDC implementation that verifies
;; signature, issuer, audience, nonce, expiry and authorization-code/PKCE.
;; Only server-side verified claims may enter the adapter.
(provide make-customer-identity-adapter
         authenticate-customer
         customer-session?
         customer-session-id
         customer-session-authenticated-at
         customer-session-active?
         customer-session-recent?)
(require "customer-mapping.rkt")

(struct identity-adapter (issuer audience verify clock) )
(struct customer-session (id authenticated-at expires-at))

(define (bounded? x n)
  (and (string? x) (<= 1 (string-length x) n)))
(define (timestamp? x)
  (and (exact-nonnegative-integer? x) (<= x 9223372036854775807)))

(define (make-customer-identity-adapter
         #:issuer issuer #:audience audience #:verify verify
         #:clock [clock current-seconds])
  (unless (and (bounded? issuer 2048) (bounded? audience 256)
               (procedure? verify) (procedure-arity-includes? verify 1)
               (procedure? clock) (procedure-arity-includes? clock 0))
    (error 'make-customer-identity-adapter "invalid identity adapter configuration"))
  (identity-adapter issuer audience verify clock))

;; verify receives an opaque server-side authentication artifact, not
;; browser-provided claims. Its result is a normalized verified claims hash.
;; Failure is closed; no customer row is created on invalid claims.
(define (authenticate-customer adapter conn artifact)
  (unless (identity-adapter? adapter)
    (raise-argument-error 'authenticate-customer "identity adapter" adapter))
  (define now ((identity-adapter-clock adapter)))
  (define claims
    (with-handlers ([exn:fail? (lambda (_) #f)])
      ((identity-adapter-verify adapter) artifact)))
  (and (hash? claims) (timestamp? now)
       (let ([iss (hash-ref claims 'iss #f)]
             [aud (hash-ref claims 'aud #f)]
             [sub (hash-ref claims 'sub #f)]
             [auth-time (hash-ref claims 'auth_time #f)]
             [exp (hash-ref claims 'exp #f)])
         (and (equal? iss (identity-adapter-issuer adapter))
              ;; Normalized audience is a single validated client ID.
              (equal? aud (identity-adapter-audience adapter))
              (bounded? sub 255)
              (timestamp? auth-time) (timestamp? exp)
              (<= auth-time now) (< now exp)
              (customer-session
               (resolve-customer-id! conn iss sub) auth-time exp)))))

(define (customer-session-recent? session now #:max-age [max-age 300])
  (and (customer-session? session) (timestamp? now)
       (exact-positive-integer? max-age) (<= max-age 300)
       (<= (customer-session-authenticated-at session) now)
       (< now (customer-session-expires-at session))
       (<= (- now (customer-session-authenticated-at session)) max-age)))

(define (customer-session-active? session now)
  (and (customer-session? session) (timestamp? now)
       (<= (customer-session-authenticated-at session) now)
       (< now (customer-session-expires-at session))))
