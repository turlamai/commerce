#lang racket/base
(require rackunit db racket/file commerce/private/customer-mapping)
(module+ test
  (define file (make-temporary-file "commerce-customer-~a.sqlite"))
  (define conn #f)
  (dynamic-wind
    void
    (lambda ()
      (set! conn (sqlite3-connect #:database file #:mode 'create))
      (initialize-customer-mapping! conn)
      (check-false (lookup-customer-id conn "https://id.example" "subject"))
      (define id (resolve-customer-id! conn "https://id.example" "subject"))
      (check-true (regexp-match? #px"^cus_[0-9a-f]{64}$" id))
      (check-equal? (resolve-customer-id! conn "https://id.example" "subject") id)
      (check-not-equal? (resolve-customer-id! conn "https://other.example" "subject") id)
      (check-not-equal? (resolve-customer-id! conn "https://id.example" "Subject") id)
      (check-exn exn:fail? (lambda () (resolve-customer-id! conn "" "subject")))
      (disconnect conn)
      (set! conn (sqlite3-connect #:database file #:mode 'read/write))
      (initialize-customer-mapping! conn)
      (check-equal? (lookup-customer-id conn "https://id.example" "subject") id)
      (check-equal? (resolve-customer-id! conn "https://id.example" "subject") id))
    (lambda ()
      (when (and conn (connected? conn)) (disconnect conn))
      (delete-file file))))

(module+ test
  ;; Independent SQLite connections compete for the same identity.
  (define race-file (make-temporary-file "commerce-customer-race-~a.sqlite"))
  (define first #f)
  (define second #f)
  (dynamic-wind
    void
    (lambda ()
      (set! first (sqlite3-connect #:database race-file #:mode 'create
                                    #:busy-retry-limit 100))
      (initialize-customer-mapping! first)
      (set! second (sqlite3-connect #:database race-file #:mode 'read/write
                                     #:busy-retry-limit 100))
      (define start (make-semaphore 0))
      (define results (make-channel))
      (define (worker conn)
        (thread
         (lambda ()
           (semaphore-wait start)
           (channel-put results
             (with-handlers ([exn:fail? values])
               (resolve-customer-id! conn "https://id.example" "concurrent"))))))
      (define a (worker first))
      (define b (worker second))
      (semaphore-post start)
      (semaphore-post start)
      (define x (sync/timeout 15 results))
      (define y (sync/timeout 15 results))
      (unless (and x y)
        (kill-thread a)
        (kill-thread b))
      (check-true (string? x))
      (check-true (string? y))
      (check-equal? x y)
      (check-equal? (query-value first
        "SELECT COUNT(*) FROM commerce_customer_identity_v1") 1))
    (lambda ()
      (when (and second (connected? second)) (disconnect second))
      (when (and first (connected? first)) (disconnect first))
      (delete-file race-file))))
