#lang racket/base
(require rackunit db json commerce/hosted-auth
         commerce/private/customer-mapping commerce/private/recovery-http)
(test-case "recovery transport authenticates exact action, account and raw body"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define customer (resolve-customer-id! conn "https://id.example" "alice"))
      (check-true (bind-product-account! conn customer "publy" "account-a"))
      (define token (issue-recovery-grant! conn customer "publy" "account-a" 100))
      (define operation (string-append "op_" (make-string 64 #\a)))
      (define key (make-bytes 32 7))
      (define seen (make-hash))
      (define (claim service nonce expiry)
        (define k (cons service nonce))
        (and (not (hash-has-key? seen k))
             (begin (hash-set! seen k expiry) #t)))
      (define (request action nonce #:allowed? [allowed? #t]
                       #:tampered? [tampered? #f])
        (define path (string-append "/v1/recovery/" action))
        (define raw (jsexpr->bytes
          (if (equal? action "complete")
              (hasheq 'product_id "publy" 'account_id "account-a" 'operation_id operation)
              (hasheq 'product_id "publy" 'account_id "account-a" 'operation_id operation 'token token))))
        (define mac (hosted-request-mac key
          #:service-id "publy-recovery" #:method "POST" #:path path
          #:timestamp 101 #:nonce nonce #:issuer "fixture-issuer"
          #:subject-type "account" #:subject-id "account-a"
          #:offer-id "credential-recovery" #:product-id "publy" #:body raw))
        (define-values (status body)
          (handle-recovery-service-post conn
            #:method "POST" #:path path #:body (if tampered? (bytes-append raw #" ") raw)
            #:service-id "publy-recovery" #:timestamp 101 #:nonce nonce #:mac mac
            #:issuer "fixture-issuer" #:resolve-key (lambda (s) (and (equal? s "publy-recovery") key))
            #:allow-recovery-scope (lambda (s p a act)
              (and allowed? (equal? s "publy-recovery") (equal? p "publy")
                   (equal? a "account-a") (equal? act action)))
            #:claim-once! claim #:now 101))
        (cons status (bytes->jsexpr body)))
      (check-equal? (car (request "redeem" "nonce-0000000001" #:allowed? #f)) 401)
      (check-equal? (car (request "redeem" "nonce-0000000002" #:tampered? #t)) 401)
      (check-equal? (request "redeem" "nonce-0000000003") (cons 200 (hasheq 'status "pending")))
      (check-equal? (car (request "redeem" "nonce-0000000003")) 401)
      (check-equal? (request "reconcile" "nonce-0000000004") (cons 200 (hasheq 'status "pending")))
      (check-equal? (request "complete" "nonce-0000000005") (cons 200 (hasheq 'status "completed")))
      (check-equal? (request "reconcile" "nonce-0000000006") (cons 200 (hasheq 'status "completed"))))
    (lambda () (disconnect conn))))
