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
         customer-session-email-verified?
         persist-customer-session!
         lookup-web-session
         revoke-web-session!
         web-session-csrf-valid?
         refresh-web-session-csrf!
         customer-session-recent?)
(require db racket/random openssl/sha1 "customer-mapping.rkt")

(struct identity-adapter (issuer audience verify clock) )
(struct customer-session (id authenticated-at expires-at email-verified?))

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
               (resolve-customer-id! conn iss sub) auth-time exp
               (eq? (hash-ref claims 'email_verified #f) #t))))))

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

;; Opaque browser tokens: persist only digests. Absolute expiration is
;; bounded by both the verified identity expiration and eight hours.
;; Callers must set a Secure, HttpOnly, SameSite cookie and check Origin.
(define (random-token prefix)
  (define alphabet "0123456789abcdef")
  (string-append prefix
    (list->string
      (for*/list ([b (in-bytes (crypto-random-bytes 32))]
                  [n (in-list (list (quotient b 16) (remainder b 16)))])
        (string-ref alphabet n)))))
(define (token-digest token)
  (sha256-bytes (open-input-bytes (string->bytes/utf-8 token))))
(define (session-token? token)
  (and (string? token) (regexp-match? #px"^ses_[0-9a-f]{64}$" token)))
(define (csrf-token? token)
  (and (string? token) (regexp-match? #px"^csrf_[0-9a-f]{64}$" token)))

(define (persist-customer-session! conn session now)
  (unless (and (customer-session-active? session now)
               (<= now (- 9223372036854775807 28800)))
    (error 'persist-customer-session! "inactive customer context"))
  (define token (random-token "ses_"))
  (define csrf (random-token "csrf_"))
  (query-exec conn
    "INSERT INTO commerce_customer_web_session_v1
       (digest, csrf_digest, customer_id, authenticated_at, created_at, expires_at, email_verified)
     VALUES (?, ?, ?, ?, ?, ?, ?)"
    (token-digest token) (token-digest csrf)
    (customer-session-id session) (customer-session-authenticated-at session)
    now (min (+ now 28800) (customer-session-expires-at session))
    (if (customer-session-email-verified? session) 1 0))
  (values token csrf))

(define (lookup-web-session conn token now)
  (and (session-token? token) (timestamp? now)
       (let ([row (query-maybe-row conn
                    "SELECT customer_id, authenticated_at, expires_at, email_verified
                     FROM commerce_customer_web_session_v1
                     WHERE digest = ? AND revoked_at IS NULL
                       AND created_at <= ? AND expires_at > ?"
                    (token-digest token) now now)])
         (and row (customer-session (vector-ref row 0)
                                    (vector-ref row 1) (vector-ref row 2)
                                    (= 1 (vector-ref row 3)))))))

(define (web-session-csrf-valid? conn token csrf now)
  (and (session-token? token) (csrf-token? csrf) (timestamp? now)
       (let ([stored (query-maybe-value conn
                       "SELECT csrf_digest FROM commerce_customer_web_session_v1
                        WHERE digest = ? AND revoked_at IS NULL
                          AND created_at <= ? AND expires_at > ?"
                       (token-digest token) now now)])
         (and (bytes? stored) (= (bytes-length stored) 32)
              (zero? (for/fold ([difference 0])
                               ([a (in-bytes stored)]
                                [b (in-bytes (token-digest csrf))])
                       (bitwise-ior difference (bitwise-xor a b))))))))

(define (revoke-web-session! conn token now)
  (and (session-token? token) (timestamp? now)
       (call-with-transaction conn
         (lambda ()
           (query-exec conn
             "UPDATE commerce_customer_web_session_v1 SET revoked_at = ?
              WHERE digest = ? AND revoked_at IS NULL AND created_at <= ?"
             now (token-digest token) now)
           (= (query-value conn "SELECT changes()") 1))
         #:option 'immediate)))

;; Same-origin bootstrap only. Rotate the CSRF proof without extending
;; the session lifetime. A reload invalidates previous tabs' proofs.
(define (refresh-web-session-csrf! conn token now)
  (and (session-token? token) (timestamp? now)
       (call-with-transaction conn
         (lambda ()
           (define csrf (random-token "csrf_"))
           (query-exec conn
             "UPDATE commerce_customer_web_session_v1 SET csrf_digest = ?
              WHERE digest = ? AND revoked_at IS NULL
                AND created_at <= ? AND expires_at > ?"
             (token-digest csrf) (token-digest token) now now)
           (and (= (query-value conn "SELECT changes()") 1) csrf))
         #:option 'immediate)))
