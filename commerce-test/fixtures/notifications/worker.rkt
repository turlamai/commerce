#lang racket/base

(require commerce commerce/journal commerce/notifications commerce/provider commerce/storage
         commerce/storage/sqlite
         (submod commerce/storage/sqlite notification-connection)
         (only-in commerce/private/notification-store claim-notification!)
         file/sha1 json net/http-client racket/cmdline racket/match)

(define (seed! db order now)
  (define storage (open-sqlite-commerce-storage db))
  (dynamic-wind
    void
    (lambda ()
      (define raw (string->bytes/utf-8 order))
      (journal-accept! storage raw
                       (make-verified-payment-event
                        "fixture" order (bytes->hex-string (sha256-bytes raw))
                        'payment-succeeded order "offer" "synthetic-customer"
                        (money "USD" 2900) now)
                       #:received-at now)
      (storage-project-next! storage #:processed-at now))
    (lambda () (storage-close storage))))

(define (deliver port mode job)
  (define-values (status _headers body)
    (http-sendrecv "127.0.0.1" (string-append "/" mode)
                   #:port port #:method #"POST"
                   #:headers (list (string-append "Idempotency-Key: " (order-notification-key job))
                                   "Content-Type: application/json")
                   #:data (jsexpr->bytes (hasheq 'order (order-notification-order-id job)))))
  (close-input-port body)
  (cond
    [(regexp-match? #rx#"^HTTP/1[.]0 204 " status) 'delivered]
    ;; This fixture's 503 guarantees that no external effect was attempted.
    [(regexp-match? #rx#"^HTTP/1[.]0 503 " status) 'retryable]
    [else 'ambiguous]))

(define (emit value)
  (write-json (if (symbol? value) (symbol->string value) value))
  (newline)
  (flush-output))

(module+ main
  (command-line
   #:args (db time . arguments)
   (define now (string->number time))
   (match arguments
     [(list "seed" order) (seed! db order now) (emit #t)]
     [(list "work" port mode)
      (emit "ready")
      (read-line)
      (emit (run-order-notification! db
                                     (lambda (job) (deliver (string->number port) mode job))
                                     #:clock (lambda () now) #:lease-seconds 2))]
     [(list "hold-claim")
      (define job
        (call-with-notification-db db (lambda (c) (claim-notification! c now (+ now 2)))))
      (emit (and job (order-notification-key job)))
      (sync never-evt)]
     [(list "exceptions") (emit (order-notification-exceptions db #:now now))]
     [(list "resolve" key disposition)
      (emit (reconcile-order-notification! db key (string->symbol disposition)
                                          "staging-drill" #:now now))])))
