#lang racket/base

(provide make-customer-oidc-portal)

(require json net/url racket/random
         web-server/http
         "customer-cookie.rkt" "customer-identity.rkt" "customer-login-callback.rkt"
         "customer-portal-servlet.rkt")

(struct login-transaction (browser nonce verifier started-at reauthenticate?))
(define login-lifetime 600)
(define login-cookie "__Host-commerce_login")

(define (random-token)
  (apply string-append
         (for/list ([byte (in-bytes (crypto-random-bytes 32))])
           (define hex (number->string byte 16))
           (if (= (string-length hex) 1) (string-append "0" hex) hex))))

(define (unique-value values)
  (and (pair? values) (null? (cdr values)) (car values)))

(define (query-values request key)
  (for/list ([param (in-list (url-query (request-uri request)))]
             #:when (eq? (car param) key))
    (cdr param)))

(define (valid-state? value)
  (and (string? value) (regexp-match? #px"^[0-9a-f]{64}$" value)))

(define (request-cookies request)
  (for/list ([h (in-list (request-headers/raw request))]
             #:when (string-ci=? (bytes->string/latin-1 (header-field h)) "cookie"))
    (bytes->string/latin-1 (header-value h))))

(define (request-browser request)
  (extract-unique-cookie (request-cookies request) login-cookie valid-state?))

(define (pending? tx now)
  (< now (+ (login-transaction-started-at tx) login-lifetime)))

(define (response code message headers body)
  (response/full code message (current-seconds) #"text/plain; charset=utf-8"
                 (append headers
                         (list (header #"Cache-Control" #"no-store")
                               (header #"Referrer-Policy" #"no-referrer")
                               (header #"X-Content-Type-Options" #"nosniff")))
                 (list body)))

(define (unavailable)
  (response 503 #"Unavailable" '() #"Sign-in unavailable. Try again shortly."))

(define (browser-cookie token)
  (header #"Set-Cookie"
          (string->bytes/utf-8
           (string-append login-cookie "=" token
                          "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=600"))))

(define (run-client executable config request)
  (define-values (proc stdout stdin stderr)
    (subprocess #f #f #f executable config))
  (close-input-port stderr)
  (dynamic-wind
    void
    (lambda ()
      (write-json request stdin)
      (close-output-port stdin)
      (and (sync/timeout 12 proc)
           (equal? (subprocess-status proc) 0)
           (read-json stdout)))
    (lambda ()
      (when (eq? (subprocess-status proc) 'running)
        (subprocess-kill proc #t))
      (subprocess-wait proc)
      (unless (port-closed? stdin) (close-output-port stdin))
      (close-input-port stdout))))

;; Browser-bound transactions are local to this worker. A restart expires
;; pending logins and sends the user through a fresh authorization request.
(define (make-customer-oidc-portal
         #:with-connection with-connection #:origin origin
         #:client executable #:config config
         #:recovery-service [recovery-service #f]
         #:verify-product [verify-product #f]
         #:deliver-product [deliver-product #f] #:identity-logout [identity-logout #f]
         #:enroll-product [enroll-product #f] #:hosted-status [hosted-status #f]
         #:clock [clock current-seconds])
  (define settings (call-with-input-file config read-json))
  (unless (and (hash? settings)
               (equal? (hash-ref settings 'redirect_uri #f)
                       (string-append origin "/customer/callback")))
    (error 'make-customer-oidc-portal "OIDC callback must match customer portal origin"))
  (define issuer (hash-ref settings 'issuer #f))
  (when identity-logout
    (define sign-out (string->url identity-logout))
    (define identity (string->url issuer))
    (unless (and (regexp-match? #px"^https://[A-Za-z0-9.:/-]+$" identity-logout)
                 (equal? (url-host sign-out) (url-host identity))
                 (= (or (url-port sign-out) 443) (or (url-port identity) 443))
                 (pair? (url-path sign-out)))
      (error 'make-customer-oidc-portal "identity sign-out must use the configured issuer origin")))
  (define client-slots (make-semaphore 4))
  (define (provider-call payload)
    (call-with-semaphore client-slots
      (lambda () (run-client executable config payload))
      (lambda () #f)))
  (make-portal with-connection origin issuer
               (hash-ref settings 'client_id #f) provider-call
               recovery-service verify-product clock
               #:deliver-product deliver-product #:identity-logout identity-logout
               #:enroll-product enroll-product #:hosted-status hosted-status))

(define (make-portal with-connection origin issuer client-id provider-call
                     recovery-service verify-product clock
                     #:deliver-product [deliver-product #f] #:identity-logout [identity-logout #f]
                     #:enroll-product [enroll-product #f] #:hosted-status [hosted-status #f])
  (define adapter
    (make-customer-identity-adapter #:issuer issuer #:audience client-id
                                    #:verify values #:clock clock))
  (define email-sign-in? (and enroll-product hosted-status #t))
  (define transactions (make-hash))
  (define transaction-lock (make-semaphore 1))

  (define (start-login request reauthenticate?)
    (with-handlers ([exn:fail? (lambda (_) (unavailable))])
      (define browser (or (request-browser request) (random-token)))
      (define state (random-token))
      (define nonce (random-token))
      (define verifier (random-token))
      (define result
        (provider-call (hasheq 'operation "begin" 'state state 'nonce nonce 'verifier verifier
                              'reauthenticate reauthenticate? 'email_sign_in email-sign-in?)))
      (define location (and (hash? result) (hash-ref result 'authorization_url #f)))
      (define stored?
        (and (string? location)
             (call-with-semaphore transaction-lock
               (lambda ()
                 (define now (clock))
                 (for ([(key tx) (in-hash transactions)]
                       #:when (or (not (pending? tx now))
                                  (equal? (login-transaction-browser tx) browser)))
                   (hash-remove! transactions key))
                 (and (< (hash-count transactions) 512)
                      (begin (hash-set! transactions state
                                        (login-transaction browser nonce verifier now reauthenticate?))
                             #t))))))
      (if stored?
          (response 303 #"See Other"
                    (list (header #"Location" (string->bytes/utf-8 location))
                          (browser-cookie browser))
                    #"Continue to sign in.")
          (unavailable))))

  (define (finish-login request)
    (define browser (request-browser request))
    (define state (unique-value (query-values request 'state)))
    (define code (unique-value (query-values request 'code)))
    (define issuers (query-values request 'iss))
    (define transaction
      (and browser (valid-state? state)
           (call-with-semaphore transaction-lock
             (lambda ()
               (define tx (hash-ref transactions state #f))
               (and tx (equal? browser (login-transaction-browser tx))
                    (begin (hash-remove! transactions state)
                           (and (pending? tx (clock)) tx)))))))
    (and transaction (string? code) (<= 1 (string-length code) 4096)
         (null? (query-values request 'error))
         (or (null? issuers) (equal? issuers (list issuer)))
         (let ([claims
                (provider-call
                 (hasheq 'operation "finish" 'code code
                         'nonce (login-transaction-nonce transaction)
                         'verifier (login-transaction-verifier transaction)
                         'email_sign_in email-sign-in?))])
           (and (hash? claims)
                (or (not email-sign-in?) (eq? (hash-ref claims 'email_verified #f) #t))
                (or (not (login-transaction-reauthenticate? transaction))
                    (let ([authenticated-at (hash-ref claims 'auth_time #f)])
                      (and (exact-integer? authenticated-at)
                           (>= authenticated-at (login-transaction-started-at transaction)))))
                claims))))

  (define (login request)
    (with-handlers ([exn:fail? (lambda (_) (unavailable))])
      (define token (and email-sign-in? (extract-customer-session-cookie (request-cookies request))))
      (define session (and token (with-connection (lambda (conn) (lookup-web-session conn token (clock))))))
      (if (and session (customer-session-email-verified? session))
          (response 303 #"See Other" (list (header #"Location" #"/customer")) #"Continue to your account.")
          (start-login request #f))))

  (make-customer-portal-servlet
   #:with-connection with-connection #:origin origin #:clock clock
   #:login login
   #:reauthenticate (lambda (request) (start-login request #t))
   #:callback (make-customer-login-callback
               #:with-connection with-connection #:adapter adapter
               #:finish-oidc finish-login #:clock clock)
   #:recovery-service recovery-service #:verify-product verify-product
   #:deliver-product deliver-product #:identity-logout identity-logout
   #:enroll-product enroll-product #:hosted-status hosted-status))

(module+ test
  (require db net/uri-codec racket/promise rackunit "customer-mapping.rkt")

  (test-case "OIDC consumes browser-bound state only once and requires fresh reauthentication"
    (define db (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (initialize-customer-mapping! db)
        (define now 1000)
        (define auth-time now)
        (define pending-provider-proof #f)
        (define exchanges 0)
        (define (provider payload)
          (case (string->symbol (hash-ref payload 'operation))
            [(begin)
             (set! pending-provider-proof payload)
             (hasheq 'authorization_url "https://id.example/authorize")]
            [(finish)
             (set! exchanges (add1 exchanges))
             (for ([field '(nonce verifier)])
               (check-equal? (hash-ref payload field) (hash-ref pending-provider-proof field)))
             (hasheq 'iss "https://id.example" 'aud "commerce" 'sub "subject"
                     'auth_time auth-time 'exp (+ now 3600))]))
        (define (make-router)
          (make-portal (lambda (operation) (operation db)) "https://portal.example"
                       "https://id.example" "commerce" provider #f #f (lambda () now)))
        (define router (make-router))
        (define (get target [cookies '()])
          (request #"GET" (string->url target)
                   (map (lambda (cookie) (header #"Cookie" cookie)) cookies)
                   (delay '()) #f "127.0.0.1" 443 "127.0.0.1"))
        (define (start target)
          (define result (router (get target)))
          (check-equal? (response-code result) 303)
          (define set-cookie (headers-assq* #"Set-Cookie" (response-headers result)))
          (values (hash-ref pending-provider-proof 'state)
                  (car (regexp-split #rx#";" (header-value set-cookie)))))
        (define (finish state browser [extra '()] #:router [to router])
          (define query
            (alist->form-urlencoded (append (list (cons 'state state) (cons 'code "ok")) extra)))
          (response-code (to (get (string-append "/customer/callback?" query) browser))))
        (define (sessions)
          (query-value db "SELECT count(*) FROM commerce_customer_web_session_v1"))

        (define-values (state browser) (start "/customer/login"))
        (define-values (other-state other-browser) (start "/customer/login"))
        (check-equal? (finish other-state (list browser)) 401)
        (check-equal? (finish other-state (list other-browser other-browser)) 401)
        (check-equal? (finish other-state (list other-browser) #:router (make-router)) 401)
        (check-equal? exchanges 0)
        (check-equal? (finish other-state (list other-browser)) 303)
        (check-equal? (finish other-state (list other-browser)) 401)
        (check-equal? exchanges 1)
        (check-equal? (sessions) 1)

        (define-values (mismatch-state mismatch-browser) (start "/customer/login"))
        (check-equal? (finish mismatch-state (list mismatch-browser)
                              '((iss . "https://wrong.example"))) 401)
        (check-equal? exchanges 1)

        (define-values (expired-state expired-browser) (start "/customer/login"))
        (set! now (+ now login-lifetime))
        (check-equal? (finish expired-state (list expired-browser)) 401)
        (check-equal? exchanges 1)

        (set! auth-time (sub1 now))
        (define-values (stale-state stale-browser) (start "/customer/reauthenticate"))
        (check-true (hash-ref pending-provider-proof 'reauthenticate))
        (check-equal? (finish stale-state (list stale-browser)) 401)
        (check-equal? (sessions) 1)
        (set! auth-time now)
        (define-values (fresh-state fresh-browser) (start "/customer/reauthenticate"))
        (check-equal? (finish fresh-state (list fresh-browser)
                              '((iss . "https://id.example"))) 303)
        (check-equal? (sessions) 2))
      (lambda () (disconnect db))))

  (test-case "A verified returning customer skips the provider except during reauthentication"
    (define db (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (initialize-customer-mapping! db)
        (define now 1000)
        (define begin #f)
        (define (provider payload)
          (cond
            [(equal? (hash-ref payload 'operation) "begin")
             (set! begin payload)
             (hasheq 'authorization_url "https://id.example/authorize")]
            [else (hasheq 'iss "https://id.example" 'aud "commerce" 'sub "buyer"
                          'auth_time now 'exp (+ now 3600) 'email_verified #t)]))
        (define router
          (make-portal (lambda (operation) (operation db)) "https://portal.example"
                       "https://id.example" "commerce" provider #f #f (lambda () now)
                       #:enroll-product (lambda (_) #f) #:hosted-status (lambda (_) #f)))
        (define (get uri [cookie #f])
          (router (request #"GET" (string->url uri)
                           (if cookie (list (header #"Cookie" cookie)) '())
                           (delay '()) #f "127.0.0.1" 443 "127.0.0.1")))
        (define (location r) (header-value (headers-assq* #"Location" (response-headers r))))
        (define (cookie r)
          (car (regexp-split #rx#";" (header-value (headers-assq* #"Set-Cookie" (response-headers r))))))
        (define inbound (get "/customer/login"))
        (check-equal? (location inbound) #"https://id.example/authorize")
        (define callback
          (get (string-append "/customer/callback?state=" (hash-ref begin 'state) "&code=ok")
               (cookie inbound)))
        (check-equal? (response-code callback) 303)
        (define session-cookie (cookie callback))
        (set! begin #f)
        (check-equal? (location (get "/customer/login" session-cookie)) #"/customer")
        (check-false begin)
        (check-equal? (location (get "/customer/reauthenticate" session-cookie)) #"https://id.example/authorize")
        (check-true (hash-ref begin 'reauthenticate)))
      (lambda () (disconnect db)))))
