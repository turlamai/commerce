#lang racket/base
(require rackunit db json racket/string
         commerce/private/customer-mapping
         commerce/private/customer-identity
         commerce/private/customer-login
         commerce/private/customer-cookie
         commerce/private/customer-http)

(test-case "verified login creates usable browser session without exposing session secret"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter
         #:issuer "https://id.example" #:audience "commerce"
         #:clock (lambda () 200)
         #:verify (lambda (artifact)
                    (and (eq? artifact 'verified)
                         (hasheq 'iss "https://id.example" 'aud "commerce"
                                 'sub "alice" 'auth_time 100 'exp 1000)))))
      (define-values (denied-cookie denied-body)
        (finish-customer-login conn adapter 'unverified #:now 200))
      (check-false denied-cookie)
      (check-false denied-body)
      (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_customer_web_session_v1") 0)
      (define-values (cookie body)
        (finish-customer-login conn adapter 'verified #:now 200))
      (define token (extract-customer-session-cookie (list (car (string-split cookie ";")))))
      (define bootstrap (bytes->jsexpr body))
      (check-equal? (hash-count bootstrap) 1)
      (define csrf (hash-ref bootstrap 'csrf_token))
      (check-false (string-contains? (bytes->string/utf-8 body) token))
      (define session (lookup-web-session conn token 200))
      (check-true (customer-session? session))
      (check-true (bind-product-account! conn (customer-session-id session) "publy" "account-a"))
      (define (call action raw)
        (define-values (status headers response)
          (handle-customer-http conn #:method "POST"
             #:path (string-append "/v1/customer/" action)
             #:body raw #:session-token token #:csrf-token csrf
             #:origin "https://customer.example"
             #:expected-origin "https://customer.example" #:now 200))
        (cons status (bytes->jsexpr response)))
      (check-equal? (call "accounts" #"{\"product_id\":\"publy\"}")
                    (cons 200 (hasheq 'accounts '("account-a"))))
      (check-equal? (car (call "logout" #"{}")) 200)
      (check-equal? (car (call "accounts" #"{\"product_id\":\"publy\"}")) 401))
    (lambda () (disconnect conn))))
