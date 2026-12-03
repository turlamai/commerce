#lang racket/base

(require db json rackunit
         commerce/private/customer-http
         commerce/private/customer-identity
         commerce/private/customer-mapping)

(test-case "browser delivery permits one grant per newer authenticated login and never returns a grant"
  (define db (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! db)
      (define now 300)
      (define adapter
        (make-customer-identity-adapter #:issuer "https://id.example" #:audience "commerce"
          #:clock (lambda () now)
          #:verify (lambda (subject) (hasheq 'iss "https://id.example" 'aud "commerce"
                                      'sub subject 'auth_time now 'exp (+ now 900)))))
      (define (login subject)
        (define session (authenticate-customer adapter db subject))
        (define-values (token csrf) (persist-customer-session! db session now))
        (list session token csrf))
      (define alice (login "alice"))
      (define bob (login "bob"))
      (define account (string-append "publy_account_" (make-string 64 #\a)))
      (check-true (bind-product-account! db (customer-session-id (car alice)) "publy" account))
      (define calls 0)
      (define operations '())
      (define endpoint
        (lambda (product subject grant operation recipient)
          (set! calls (add1 calls))
          (set! operations (cons operation operations))
          (check-true (redeem-recovery-grant! db product subject grant now #:operation-id operation))
          (check-true (complete-recovery-operation! db product subject operation now))
          (make-string 342 #\a)))
      (define (request who target input
                       #:csrf [csrf (caddr who)] #:deliver [deliver endpoint])
        (define-values (status headers response)
          (handle-customer-http db #:method "POST" #:path target
            #:body (jsexpr->bytes input) #:session-token (cadr who) #:csrf-token csrf
            #:origin "https://customer.example" #:expected-origin "https://customer.example" #:now now
            #:deliver-product deliver #:verify-product (lambda _ #f)))
        (check-equal? (cdr (assoc "Cache-Control" headers)) "no-store")
        (cons status (bytes->jsexpr response)))
      (define delivery "/v1/customer/deliver")
      (define input (hasheq 'product_id "publy" 'account_id account 'recipient (make-string 392 #\a)))
      (check-equal? (car (request alice delivery input #:deliver #f)) 404)
      (check-equal? (car (request alice "/v1/customer/recovery" (hash-remove input 'recipient))) 404)
      (check-equal? (car (request alice delivery input #:csrf (caddr bob))) 403)
      (check-equal? (car (request bob delivery input)) 403)
      (check-equal? (car (request alice delivery (hash-set input 'recipient "invalid"))) 400)
      (check-equal? calls 0)
      ;; The socket response can be lost even after Publy completes the rotate.
      (define lost (request alice delivery input #:deliver (lambda args (apply endpoint args) #f)))
      (check-equal? (car lost) 503)
      (check-equal? (car (request alice delivery input)) 409)
      (check-equal? (car (request (login "alice") delivery input)) 409)
      (set! now 302)
      (define delivered (request (login "alice") delivery input))
      (check-equal? (car delivered) 200)
      (check-equal? (hash-ref (cdr delivered) 'operation_id) (car operations))
      (check-equal? (hash-count (cdr delivered)) 2)
      (check-equal? (hash-ref (cdr delivered) 'ciphertext) (make-string 342 #\a))
      (check-equal? (car (request alice delivery input)) 409)
      (check-equal? calls 2)
      (check-not-equal? (car operations) (cadr operations))
      (for ([_ (in-range 8)])
        (check-equal? (car (request alice "/v1/customer/bind" (hasheq 'product_id "publy" 'credential "wrong"))) 403))
      (check-equal? (car (request alice "/v1/customer/bind" (hasheq 'product_id "publy" 'credential "wrong"))) 429)
      (set! now 360)
      (check-equal? (car (request alice "/v1/customer/bind" (hasheq 'product_id "publy" 'credential "wrong"))) 403))
    (lambda () (disconnect db))))
