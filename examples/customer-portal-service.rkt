#lang racket/base

(require db racket/cmdline racket/file web-server/safety-limits web-server/servlet-env
         "../commerce/private/customer-oidc.rkt"
         "../commerce/private/publy-recovery-adapter.rkt"
         "../commerce/private/recovery-servlet.rkt"
         "../commerce/hosted-replay/sqlite.rkt"
         "../commerce/storage/sqlite.rkt" "../commerce/storage.rkt")

(module+ main
  (define publy-socket #f)
  (define recovery-key #f)
  (define replay-db #f)
  (define issuer #f)
  (define service-id #f)
  (define identity-logout #f)
  (define publy-hosted? #f)
  (command-line
   #:program "customer-portal-service"
   #:once-each
   [("--publy-socket") file "Private Publy Unix socket" (set! publy-socket file)]
   [("--recovery-key") file "Recovery-only key file" (set! recovery-key file)]
   [("--recovery-nonce-db") file "Provisioned recovery nonce SQLite database" (set! replay-db file)]
   [("--recovery-issuer") id "Configured Publy recovery issuer" (set! issuer id)]
   [("--recovery-service-id") id "Configured Publy recovery service" (set! service-id id)]
   [("--publy-hosted") "Enable Publy hosted purchase with verified email" (set! publy-hosted? #t)]
   [("--identity-logout") url "HTTPS sign-out URL on the OIDC issuer origin" (set! identity-logout url)]
   #:args (database origin oidc-client oidc-config listen-port)
   (define port (string->number listen-port))
   (unless (and (exact-integer? port) (<= 1024 port 65535))
     (error 'customer-portal-service "invalid listen port"))
   (define settings (list publy-socket recovery-key replay-db issuer service-id))
   (unless (or (andmap values settings) (not (ormap values settings)))
     (error 'customer-portal-service "Publy recovery requires all five recovery options"))
   (when (and publy-hosted? (not publy-socket))
     (error 'customer-portal-service "Publy hosted purchase requires its private socket"))
   (define (with-connection operation)
     (define db (sqlite3-connect #:database database #:mode 'read/write
                                #:busy-retry-delay 0.05 #:busy-retry-limit 40))
     (dynamic-wind
       void
       (lambda ()
         (query-exec db "PRAGMA foreign_keys = ON")
         (operation db))
       (lambda () (disconnect db))))
   (define recovery-service
     (and publy-socket
          (let ([secret (file->bytes recovery-key)])
            (unless (<= 32 (bytes-length secret) 128)
              (error 'customer-portal-service "invalid recovery key length"))
            (make-recovery-service-servlet
             #:with-connection with-connection #:issuer issuer
             #:resolve-key (lambda (service) (and (equal? service service-id) secret))
             #:allow-recovery-scope
             (lambda (service product account action)
               (and (equal? service service-id) (equal? product "publy")
                    (regexp-match? #px"^publy_account_[0-9a-f]{64}$" account)))
             #:claim-once! (make-sqlite-hosted-replay-claimer replay-db)))))
   (define portal
     (make-customer-oidc-portal #:with-connection with-connection
       #:origin origin #:client oidc-client #:config oidc-config
       #:recovery-service recovery-service
       #:verify-product (and publy-socket (make-publy-ownership-verifier publy-socket))
       #:deliver-product (and publy-socket (make-publy-key-deliverer publy-socket))
       #:enroll-product (and publy-hosted? (make-publy-account-enroller publy-socket))
       #:hosted-status (and publy-hosted? (make-publy-hosted-status publy-socket))
       #:identity-logout identity-logout))
   (storage-close (open-sqlite-commerce-storage database))
   (serve/servlet portal #:listen-ip "127.0.0.1" #:port port
                  #:launch-browser? #f #:banner? #f #:quit? #f
                  #:servlet-regexp #rx"" #:log-file #f
                  #:safety-limits
                  (make-safety-limits #:max-concurrent 64 #:request-read-timeout 10
                                      #:max-request-body-length 4096))))
