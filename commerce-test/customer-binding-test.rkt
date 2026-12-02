#lang racket/base
(require rackunit db json commerce/private/customer-mapping
         commerce/private/customer-identity commerce/private/customer-http)

(test-case "legacy binding requires recent session, CSRF and trusted proof and never transfers ownership"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter #:issuer "https://id.example"
          #:audience "commerce" #:clock (lambda () 200)
          #:verify (lambda (sub) (hasheq 'iss "https://id.example"
            'aud "commerce" 'sub sub 'auth_time 100 'exp 1000))))
      (define alice (authenticate-customer adapter conn "alice"))
      (define bob (authenticate-customer adapter conn "bob"))
      (define-values (a-token a-csrf) (persist-customer-session! conn alice 200))
      (define-values (b-token b-csrf) (persist-customer-session! conn bob 200))
      (define account (string-append "publy_account_" (make-string 64 #\a)))
      (define calls 0)
      (define (verify product credential)
        (set! calls (add1 calls))
        (and (equal? product "publy") (equal? credential "fixture-key") account))
      (define (call token csrf body #:now [now 200] #:verifier [verifier verify]
                    #:origin [origin "https://customer.example"])
        (define-values (status headers raw)
          (handle-customer-http conn #:method "POST" #:path "/v1/customer/bind"
            #:body (jsexpr->bytes body) #:session-token token #:csrf-token csrf
            #:origin origin #:expected-origin "https://customer.example"
            #:now now #:verify-product verifier))
        (check-equal? (cdr (assoc "Cache-Control" headers)) "no-store")
        (cons status (bytes->jsexpr raw)))
      (define good (hasheq 'product_id "publy" 'credential "fixture-key"))
      (check-equal? (car (call a-token a-csrf good #:verifier #f)) 404)
      (check-equal? (car (call "forged" a-csrf good)) 401)
      (check-equal? (car (call a-token b-csrf good)) 403)
      (check-equal? (car (call a-token a-csrf good #:now 401)) 403)
      (check-equal? (car (call a-token a-csrf good #:origin "https://evil.example")) 403)
      (check-equal? (car (call a-token a-csrf (hash-set good 'account_id account))) 400)
      (check-equal? calls 0)
      (check-equal? (car (call a-token a-csrf (hash-set good 'credential "wrong"))) 403)
      (check-false (product-account-owner conn "publy" account))
      (check-equal? (call a-token a-csrf good) (cons 200 (hasheq 'status "bound")))
      (check-equal? (call a-token a-csrf good) (cons 200 (hasheq 'status "bound")))
      (check-equal? (car (call b-token b-csrf good)) 403)
      (check-equal? (product-account-owner conn "publy" account) (customer-session-id alice))
      (check-equal? (customer-product-accounts conn (customer-session-id bob) "publy") '()))
    (lambda () (disconnect conn))))
