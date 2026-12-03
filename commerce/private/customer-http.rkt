#lang racket/base
;; Internal browser transport boundary. The outer HTTP adapter must extract
;; a single host-only Secure HttpOnly session cookie and reject duplicates.
;; Never install a permissive CORS policy or trust forwarded Origin headers.
(provide handle-customer-http)
(require json racket/list permit/json
         "customer-identity.rkt" "customer-application.rkt" "customer-binding.rkt" "customer-mapping.rkt")

(define (reply status body)
  (values status
          (list (cons "Cache-Control" "no-store")
                (cons "Content-Type" "application/json")
                (cons "X-Content-Type-Options" "nosniff")
                (cons "Referrer-Policy" "no-referrer"))
          (jsexpr->bytes body)))
(define (deny status code) (reply status (hasheq 'error code)))
(define (bounded? v) (and (string? v) (<= 1 (string-length v) 512)))
(define (parse-input raw fields)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (and (bytes? raw) (<= (bytes-length raw) 4096)
         (let ([v (read-json-bytes/strict 'customer-http raw)])
           (and (hash? v) (equal? (sort (hash-keys v) symbol<?) fields)
                (andmap bounded? (hash-values v)) v)))))

(define (handle-customer-http conn
         #:method method #:path path #:body raw
         #:session-token token #:csrf-token csrf
         #:origin origin #:expected-origin expected-origin #:now now
         #:verify-product [verify-product #f] #:deliver-product [deliver-product #f])
  (define action
    (and (equal? method "POST")
         (cond [(equal? path "/v1/customer/session") 'session]
               [(equal? path "/v1/customer/accounts") 'accounts]
               [(and deliver-product (equal? path "/v1/customer/deliver")) 'deliver]
               [(and (not deliver-product) (equal? path "/v1/customer/recovery")) 'recovery]
               [(and verify-product (equal? path "/v1/customer/bind")) 'bind]
               [(equal? path "/v1/customer/logout") 'logout]
               [else #f])))
  (cond
    [(not action) (deny 404 "not-found")]
    [(not (and (string? expected-origin)
               (regexp-match? #px"^https://[^/?#@ ]+$" expected-origin)
               (equal? origin expected-origin))) (deny 403 "origin-denied")]
    [else
     (with-handlers ([exn:fail? (lambda (_) (deny 503 "customer-unavailable"))])
       (define session (lookup-web-session conn token now))
       (cond
         [(not session) (deny 401 "login-required")]
         [(eq? action 'session)
          (if (parse-input raw '())
              (let ([proof (refresh-web-session-csrf! conn token now)])
                (if proof (reply 200 (if deliver-product
                                   (hasheq 'csrf_token proof 'binding_enabled (and verify-product #t)
                                           'delivery_enabled #t)
                                   (hasheq 'csrf_token proof 'binding_enabled (and verify-product #t))))
                    (deny 401 "login-required")))
              (deny 400 "invalid-request"))]
         [(not (web-session-csrf-valid? conn token csrf now))
          (deny 403 "csrf-denied")]
         [else
          (define fields (case action
                           [(accounts) '(product_id)]
                           [(recovery) '(account_id product_id)]
                           [(deliver) '(account_id product_id recipient)]
                           [(bind) '(credential product_id)]
                           [else '()]))
          (define input (parse-input raw fields))
          (cond
            [(not (and input
                       (for/and ([(key value) (in-hash input)])
                         (or (memq key '(credential recipient)) (<= (string-length value) 256)))))
             (deny 400 "invalid-request")]
            [(eq? action 'logout)
             (revoke-web-session! conn token now)
             (reply 200 (hasheq 'status "logged-out"))]
            [(eq? action 'accounts)
             (define accounts (customer-linked-accounts conn session
                                (hash-ref input 'product_id) #:now now))
             (if accounts (reply 200 (hasheq 'accounts accounts))
                 (deny 401 "login-required"))]
            [(not (customer-session-recent? session now))
             (deny 403 "reauthentication-required")]
            [(and (eq? action 'bind) deliver-product
                  (not (claim-account-binding-attempt! conn (customer-session-id session) now)))
             (deny 429 "binding-rate-limited")]
            [(eq? action 'bind)
             (case (customer-bind-legacy-account! conn session
                     (hash-ref input 'product_id) (hash-ref input 'credential)
                     #:verify-product verify-product #:now now)
               [(bound) (reply 200 (hasheq 'status "bound"))]
               [(reauthentication-required) (deny 403 "reauthentication-required")]
               [else (deny 403 "binding-denied")])]
            [(eq? action 'deliver)
             (define account (hash-ref input 'account_id))
             (define product (hash-ref input 'product_id))
             (define recipient (hash-ref input 'recipient))
             (cond
               [(not (and (equal? product "publy")
                          (regexp-match? #px"^publy_account_[0-9a-f]{64}$" account)
                          (regexp-match? #px"^[A-Za-z0-9_-]{392}$" recipient)))
                (deny 400 "invalid-request")]
               [else
                (define delivery (issue-key-delivery! conn (customer-session-id session) product account
                                   (customer-session-authenticated-at session) now))
                (case delivery
                  [(denied) (deny 403 "recovery-denied")]
                  [(fresh-sign-in-required) (deny 409 "fresh-sign-in-required")]
                  [else
                   (define operation (cdr delivery))
                   (define encrypted (deliver-product product account (car delivery) operation recipient))
                   (if (and (string? encrypted) (regexp-match? #px"^[A-Za-z0-9_-]{342}$" encrypted))
                       (reply 200 (hasheq 'ciphertext encrypted 'operation_id operation))
                       (deny 503 "delivery-unavailable"))])])]
            [else
             (define grant (customer-request-recovery! conn session
                             (hash-ref input 'product_id)
                             (hash-ref input 'account_id) #:now now))
             (if grant (reply 200 (hasheq 'token grant))
                 (deny 403 "recovery-denied"))])]))]))
