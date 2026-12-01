#lang racket/base

(require db racket/cmdline web-server/safety-limits web-server/servlet-env
         "../commerce/private/customer-oidc.rkt"
         "../commerce/storage/sqlite.rkt" "../commerce/storage.rkt")

(module+ main
  (command-line
   #:program "customer-portal-service"
   #:args (database origin oidc-client oidc-config listen-port)
   (define port (string->number listen-port))
   (unless (and (exact-integer? port) (<= 1024 port 65535))
     (error 'customer-portal-service "invalid listen port"))
   (define (with-connection operation)
     (define db (sqlite3-connect #:database database #:mode 'read/write
                                #:busy-retry-delay 0.05 #:busy-retry-limit 40))
     (dynamic-wind
       void
       (lambda ()
         (query-exec db "PRAGMA foreign_keys = ON")
         (operation db))
       (lambda () (disconnect db))))
   (define portal
     (make-customer-oidc-portal #:with-connection with-connection
                                #:origin origin #:client oidc-client #:config oidc-config))
   (storage-close (open-sqlite-commerce-storage database))
   (serve/servlet portal #:listen-ip "127.0.0.1" #:port port
                  #:launch-browser? #f #:banner? #f #:quit? #f
                  #:servlet-regexp #rx"" #:log-file #f
                  #:safety-limits
                  (make-safety-limits #:max-concurrent 64 #:request-read-timeout 10
                                      #:max-request-body-length 4096))))
