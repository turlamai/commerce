#lang racket/base
(require rackunit db json
         commerce/private/customer-mapping
         commerce/private/customer-identity
         commerce/private/customer-http)

(test-case "customer HTTP rejects forged origins, sessions, CSRF and account scopes"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter
         #:issuer "https://id.example" #:audience "commerce"
         #:clock (lambda () 200)
         #:verify (lambda (sub)
                    (hasheq 'iss "https://id.example" 'aud "commerce"
                            'sub sub 'auth_time 100 'exp 1000))))
      (define alice (authenticate-customer adapter conn "alice"))
      (define bob (authenticate-customer adapter conn "bob"))
      (check-true (bind-product-account! conn (customer-session-id alice) "publy" "account-a"))
      (check-true (bind-product-account! conn (customer-session-id bob) "publy" "account-b"))
      (define-values (session csrf) (persist-customer-session! conn alice 200))
      (define-values (other-session other-csrf) (persist-customer-session! conn bob 200))
      (define (request action body #:origin [origin "https://customer.example"]
                       #:token [token session] #:csrf [proof csrf]
                       #:now [now 200] #:method [method "POST"])
        (define-values (status headers response)
          (handle-customer-http conn #:method method
            #:path (string-append "/v1/customer/" action)
            #:body body #:session-token token #:csrf-token proof
            #:origin origin #:expected-origin "https://customer.example" #:now now))
        (check-equal? (cdr (assoc "Cache-Control" headers)) "no-store")
        (cons status (bytes->jsexpr response)))
      (define accounts #"{\"product_id\":\"publy\"}")
      (define recovery #"{\"product_id\":\"publy\",\"account_id\":\"account-a\"}")
      (check-equal? (car (request "accounts" accounts #:method "GET")) 404)
      (check-equal? (car (request "accounts" accounts #:origin "https://evil.example")) 403)
      (check-equal? (car (request "accounts" accounts #:token "forged")) 401)
      (check-equal? (car (request "accounts" accounts #:csrf other-csrf)) 403)
      (check-equal? (car (request "accounts" accounts #:now 1000)) 401)
      (check-equal? (request "accounts" accounts) (cons 200 (hasheq 'accounts '("account-a"))))
      (check-equal? (car (request "accounts" #"{\"product_id\":\"publy\",\"product_id\":\"other\"}")) 400)
      (check-equal? (car (request "recovery" recovery #:token other-session #:csrf other-csrf)) 403)
      (check-equal? (car (request "recovery" recovery #:now 401)) 403)
      (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_recovery_grant_v1") 0)
      (define result (request "recovery" recovery))
      (check-equal? (car result) 200)
      (check-true (string? (hash-ref (cdr result) 'token)))
      (check-equal? (request "logout" #"{}") (cons 200 (hasheq 'status "logged-out")))
      (check-equal? (car (request "accounts" accounts)) 401)
      (check-equal? (request "accounts" accounts #:token other-session #:csrf other-csrf)
                    (cons 200 (hasheq 'accounts '("account-b")))))
    (lambda () (disconnect conn))))

(test-case "verified email enrollment and checkout do not need a product key"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter
         #:issuer "https://id.example" #:audience "commerce"
         #:clock (lambda () 200)
         #:verify (lambda (sub)
                    (hasheq 'iss "https://id.example" 'aud "commerce"
                            'sub sub 'auth_time 100 'exp 1000 'email_verified (not (equal? sub "legacy"))))))
      (define account (string-append "publy_account_" (make-string 64 #\a)))
      (define alice (authenticate-customer adapter conn "alice"))
      (define bob (authenticate-customer adapter conn "bob"))
      (define legacy (authenticate-customer adapter conn "legacy"))
      (define-values (token csrf) (persist-customer-session! conn alice 200))
      (define-values (bob-token bob-csrf) (persist-customer-session! conn bob 200))
      (define-values (legacy-token legacy-csrf) (persist-customer-session! conn legacy 200))
      (define enrollments 0)
      (define consultations 0)
      (define (call action data [session token] [proof csrf] [now 200])
        (define-values (status _headers body)
          (handle-customer-http conn #:method "POST" #:path (string-append "/v1/customer/" action)
            #:body (jsexpr->bytes data) #:session-token session #:csrf-token proof
            #:origin "https://customer.example" #:expected-origin "https://customer.example" #:now now
            #:enroll-product (lambda (customer)
                               (check-equal? customer (customer-session-id alice))
                               (set! enrollments (add1 enrollments))
                               account)
            #:hosted-status (lambda (id)
                              (check-equal? id account)
                              (set! consultations (add1 consultations))
                              (hasheq 'status "purchase-required"))))
        (cons status (bytes->jsexpr body)))
      (check-equal? (car (call "enroll" (hasheq) legacy-token legacy-csrf)) 401)
      (check-equal? (car (call "enroll" (hasheq 'customer "alice"))) 400)
      (check-equal? (car (call "enroll" (hasheq) token "csrf_invalid")) 403)
      (check-equal? (car (call "enroll" (hasheq) token csrf 401)) 403)
      (check-equal? (car (call "hosted-status" (hasheq 'account_id account))) 403)
      (define enrolled (cons 200 (hasheq 'accounts (list account))))
      (check-equal? (call "enroll" (hasheq)) enrolled)
      (check-equal? (call "enroll" (hasheq)) enrolled)
      (check-equal? enrollments 1)
      (check-equal? (car (call "hosted-status" (hasheq 'account_id account) bob-token bob-csrf)) 403)
      (check-equal? (call "hosted-status" (hasheq 'account_id account))
                    (cons 200 (hasheq 'status "purchase-required")))
      (check-equal? consultations 1))
    (lambda () (disconnect conn))))
