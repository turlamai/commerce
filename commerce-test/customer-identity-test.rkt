#lang racket/base
(require rackunit db commerce/private/customer-mapping
         commerce/private/customer-identity)

(test-case "verified identity creates stable customer and rejects invalid claims"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define valid (hasheq 'iss "https://id.example" 'aud "commerce"
                            'sub "alice" 'auth_time 100 'exp 1000))
      (define adapter
        (make-customer-identity-adapter
         #:issuer "https://id.example" #:audience "commerce"
         #:clock (lambda () 200)
         #:verify (lambda (artifact)
                    (case artifact
                      [(valid) valid]
                      [(issuer) (hash-set valid 'iss "https://other.example")]
                      [(audience) (hash-set valid 'aud "other")]
                      [(expired) (hash-set valid 'exp 200)]
                      [(future) (hash-set valid 'auth_time 201)]
                      [(missing) (hash-remove valid 'sub)]
                      [(invalid) (error 'fixture "synthetic failure")]
                      [else #f]))))
      (for ([bad '(issuer audience expired future missing invalid unknown)])
        (check-false (authenticate-customer adapter conn bad)))
      (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_customer_identity_v1") 0)
      (define session (authenticate-customer adapter conn 'valid))
      (check-true (customer-session? session))
      (check-equal? (customer-session-id session)
                    (customer-session-id (authenticate-customer adapter conn 'valid)))
      (check-equal? (customer-session-authenticated-at session) 100)
      (check-true (customer-session-recent? session 400))
      (check-false (customer-session-recent? session 401))
      (check-false (customer-session-recent? session 99))
      (check-false (customer-session-recent? session 1000))
      (check-false (customer-session-recent? session 200 #:max-age 301))
      (check-false (customer-session-recent? 'forged 200)))
    (lambda () (disconnect conn))))
