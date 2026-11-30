#lang racket/base
;; Opt-in transport handler. No listener or public route is installed here.
;; The caller supplies a dedicated recovery-only service key resolver, a
;; product/account authorizer and durable nonce admission. Never reuse a
;; checkout or proof authorization policy for credential recovery.
(provide handle-recovery-service-post)
(require json racket/list permit/json
         "../hosted-auth.rkt" "customer-mapping.rkt")

(define (reply status value) (values status (jsexpr->bytes value)))
(define (failure status code) (reply status (hasheq 'error code)))
(define (bounded? x) (and (string? x) (<= 1 (string-length x) 256)))
(define (parse-body raw action)
  (define fields
    (if (member action '("redeem" "reconcile"))
        '(account_id operation_id product_id token)
        '(account_id operation_id product_id)))
  (and (bytes? raw) (<= (bytes-length raw) 8192)
       (let ([v (read-json-bytes/strict 'recovery-request raw)])
         (and (hash? v)
              (equal? (sort (hash-keys v) symbol<?) fields)
              (andmap bounded? (hash-values v))
              (regexp-match? #px"^op_[0-9a-f]{64}$" (hash-ref v 'operation_id))
              (or (not (hash-has-key? v 'token))
                  (regexp-match? #px"^rec_[0-9a-f]{64}$" (hash-ref v 'token)))
              v))))

(define (handle-recovery-service-post conn
         #:method method #:path path #:body raw
         #:service-id service #:timestamp timestamp #:nonce nonce #:mac mac
         #:issuer issuer #:resolve-key resolve-key
         #:allow-recovery-scope allow-recovery-scope
         #:claim-once! claim-once! #:now now)
  (define action
    (and (equal? method "POST")
         (cond [(equal? path "/v1/recovery/redeem") "redeem"]
               [(equal? path "/v1/recovery/reconcile") "reconcile"]
               [(equal? path "/v1/recovery/complete") "complete"]
               [else #f])))
  (cond
    [(not action) (failure 404 "not-found")]
    [else
     (define request
       (with-handlers ([exn:fail? (lambda (_) #f)]) (parse-body raw action)))
     (cond
       [(not request) (failure 400 "invalid-request")]
       [else
        (define product (hash-ref request 'product_id))
        (define account (hash-ref request 'account_id))
        (define op (hash-ref request 'operation_id))
        ;; Reuse the signed framing with a distinct recovery purpose in the
        ;; offer slot; the trusted issuer is configured, not read from JSON.
        (define authenticated?
          (verify-hosted-service-request
           #:service-id service #:method method #:path path
           #:timestamp timestamp #:nonce nonce #:mac mac #:body raw
           #:issuer issuer #:subject-type "account" #:subject-id account
           #:offer-id "credential-recovery" #:product-id product
           #:resolve-key resolve-key #:claim-once! claim-once! #:now now
           #:allow-scope
           (lambda (s i t a o p)
             (and (equal? i issuer) (equal? t "account")
                  (equal? o "credential-recovery")
                  (eq? #t (allow-recovery-scope s p a action))))))
        (if (not authenticated?)
            (failure 401 "unauthenticated")
            (with-handlers ([exn:fail? (lambda (_) (failure 503 "recovery-unavailable"))])
              (define result
                (cond
                  [(equal? action "redeem")
                   (and (redeem-recovery-grant! conn product account
                         (hash-ref request 'token) now #:operation-id op)
                        'pending)]
                  [(equal? action "reconcile")
                   (recover-redemption-status conn product account
                                              (hash-ref request 'token) op)]
                  [else
                   (and (complete-recovery-operation! conn product account op now)
                        'completed)]))
              (if result
                  (reply 200 (hasheq 'status (symbol->string result)))
                  (failure 409 "recovery-not-admitted"))))])]))
