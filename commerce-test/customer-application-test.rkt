#lang racket/base
(require rackunit db commerce/private/customer-mapping
         commerce/private/customer-identity commerce/private/customer-application)

(test-case "customer application scopes account listing and recovery to verified session"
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
                    (and (member artifact '(alice bob))
                         (hasheq 'iss "https://id.example" 'aud "commerce"
                                 'sub (symbol->string artifact)
                                 'auth_time 100 'exp 1000)))))
      (define alice (authenticate-customer adapter conn 'alice))
      (define bob (authenticate-customer adapter conn 'bob))
      (check-true (bind-product-account! conn (customer-session-id alice) "publy" "account-a"))
      (check-true (bind-product-account! conn (customer-session-id bob) "publy" "account-b"))
      (check-equal? (customer-linked-accounts conn alice "publy" #:now 200) '("account-a"))
      (check-equal? (customer-linked-accounts conn bob "publy" #:now 200) '("account-b"))
      (check-equal? (customer-linked-accounts conn alice "other" #:now 200) '())
      (check-false (customer-linked-accounts conn alice "publy" #:now 1000))
      (check-false (customer-linked-accounts conn 'forged "publy" #:now 200))
      (check-false (customer-request-recovery! conn alice "publy" "account-b" #:now 200))
      (check-false (customer-request-recovery! conn bob "publy" "account-a" #:now 200))
      (check-false (customer-request-recovery! conn alice "publy" "account-a" #:now 401))
      (check-false (customer-request-recovery! conn 'forged "publy" "account-a" #:now 200))
      (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_recovery_grant_v1") 0)
      (define token (customer-request-recovery! conn alice "publy" "account-a" #:now 400))
      (check-true (string? token))
      (check-true (redeem-recovery-grant! conn "publy" "account-a" token 401)))
    (lambda () (disconnect conn))))
