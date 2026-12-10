#lang racket/base
(require rackunit db racket/file commerce/private/customer-mapping
         commerce/storage commerce/storage/sqlite commerce/backup
         commerce/private/customer-identity)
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

(module+ test
  (test-case "v9 migration and backup preserve stable customer identity"
    (define dir (make-temporary-file "commerce-customer-migration-~a" 'directory))
    (define live (build-path dir "live.sqlite"))
    (define backup (build-path dir "backup.sqlite"))
    (dynamic-wind
      void
      (lambda ()
        (define storage (open-sqlite-commerce-storage live))
        (storage-close storage)
        ;; Reconstruct the preceding schema without customer data.
        (define sql (sqlite3-connect #:database live #:mode 'read/write))
        (query-exec sql "DROP TABLE commerce_recovery_grant_v1")
        (query-exec sql "DROP TABLE commerce_customer_product_account_v1")
        (query-exec sql "DROP TABLE commerce_customer_identity_v1")
        (query-exec sql "PRAGMA user_version = 9")
        (disconnect sql)
        (check-exn exn:fail? (lambda ()
          (open-sqlite-commerce-storage live #:read-only? #t)))
        (set! storage (open-sqlite-commerce-storage live))
        (storage-close storage)
        (set! sql (sqlite3-connect #:database live #:mode 'read/write))
        (check-equal? (query-value sql "PRAGMA user_version") 10)
        (define id (resolve-customer-id! sql "https://id.example" "existing"))
        (disconnect sql)
        (snapshot-commerce-database! live backup)
        (set! sql (sqlite3-connect #:database backup #:mode 'read-only))
        (check-equal? (lookup-customer-id sql "https://id.example" "existing") id)
        (check-false (lookup-customer-id sql "https://other.example" "existing"))
        (disconnect sql)
        (set! storage (open-sqlite-commerce-storage backup #:read-only? #t))
        (storage-close storage))
      (lambda () (delete-directory/files dir)))))


(module+ test
  (test-case "writable open repairs existing v10 sessions before verified login"
    (define file (make-temporary-file "commerce-customer-v10-~a.sqlite"))
    (define conn #f)
    (define issuer "https://id.example")
    (define audience "commerce")
    (define adapter (make-customer-identity-adapter #:issuer issuer
                      #:audience audience #:verify values #:clock (lambda () 1000)))
    (define (claims verified?)
      (hasheq 'iss issuer 'aud audience 'sub "existing"
              'auth_time 1000 'exp 1200 'email_verified verified?))
    (dynamic-wind
      void
      (lambda ()
        (storage-close (open-sqlite-commerce-storage file))
        (set! conn (sqlite3-connect #:database file #:mode 'read/write))
        (define original (authenticate-customer adapter conn (claims #f)))
        (define-values (old-token _old-csrf) (persist-customer-session! conn original 1000))
        (query-exec conn "ALTER TABLE commerce_customer_web_session_v1 DROP COLUMN email_verified")
        (disconnect conn)
        (storage-close (open-sqlite-commerce-storage file))
        (storage-close (open-sqlite-commerce-storage file))
        (set! conn (sqlite3-connect #:database file #:mode 'read/write))
        (check-equal? (query-value conn "PRAGMA user_version") 10)
        (define prior (lookup-web-session conn old-token 1001))
        (check-equal? (customer-session-id prior) (customer-session-id original))
        (check-false (customer-session-email-verified? prior))
        (define verified (authenticate-customer adapter conn (claims #t)))
        (define-values (new-token _new-csrf) (persist-customer-session! conn verified 1001))
        (check-true (customer-session-email-verified? (lookup-web-session conn new-token 1001)))
        (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_customer_web_session_v1") 2))
      (lambda ()
        (when (and conn (connected? conn)) (disconnect conn))
        (delete-file file)))))

(module+ test
  (test-case "product account ownership cannot be transferred by retry"
    (define conn (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (query-exec conn "PRAGMA foreign_keys = ON")
        (initialize-customer-mapping! conn)
        (define alice (resolve-customer-id! conn "https://id.example" "alice"))
        (define bob (resolve-customer-id! conn "https://id.example" "bob"))
        (define absent (string-append "cus_" (make-string 64 #\0)))
        (check-false (bind-product-account! conn absent "publy" "unknown"))
        (check-false (product-account-owner conn "publy" "unknown"))
        (check-true (bind-product-account! conn alice "publy" "legacy-account"))
        (check-true (bind-product-account! conn alice "publy" "legacy-account"))
        (check-false (bind-product-account! conn bob "publy" "legacy-account"))
        (check-equal? (product-account-owner conn "publy" "legacy-account") alice)
        (check-true (bind-product-account! conn bob "another-product" "legacy-account"))
        (check-equal? (customer-product-accounts conn alice "publy") '("legacy-account"))
        (check-equal? (customer-product-accounts conn bob "publy") '())
        (check-equal? (customer-product-accounts conn bob "another-product") '("legacy-account")))
      (lambda () (disconnect conn)))))

(module+ test
  (test-case "recovery grants are scoped, expiring and single-use"
    (define conn (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (query-exec conn "PRAGMA foreign_keys = ON")
        (initialize-customer-mapping! conn)
        (define alice (resolve-customer-id! conn "https://id.example" "alice"))
        (define bob (resolve-customer-id! conn "https://id.example" "bob"))
        (check-true (bind-product-account! conn alice "publy" "account-a"))
        (check-false (issue-recovery-grant! conn bob "publy" "account-a" 100))
        (define token (issue-recovery-grant! conn alice "publy" "account-a" 100))
        (check-true (regexp-match? #px"^rec_[0-9a-f]{64}$" token))
        (check-equal? (query-value conn "SELECT length(digest) FROM commerce_recovery_grant_v1") 32)
        (check-false (redeem-recovery-grant! conn "other-product" "account-a" token 101))
        (check-false (redeem-recovery-grant! conn "publy" "account-b" token 101))
        (check-false (redeem-recovery-grant! conn "publy" "account-a" "invalid" 101))
        (check-true (redeem-recovery-grant! conn "publy" "account-a" token 399))
        (check-false (redeem-recovery-grant! conn "publy" "account-a" token 399))
        (define expired (issue-recovery-grant! conn alice "publy" "account-a" 500))
        (check-false (redeem-recovery-grant! conn "publy" "account-a" expired 800)))
      (lambda () (disconnect conn)))))

(module+ test
  (test-case "recovery completion is scoped, durable and idempotent"
    (define dir (make-temporary-file "commerce-recovery-operation-~a" 'directory))
    (define path (build-path dir "recovery.sqlite"))
    (define conn #f)
    (dynamic-wind
      void
      (lambda ()
        (set! conn (sqlite3-connect #:database path #:mode 'create))
        (initialize-customer-mapping! conn)
        (define customer (resolve-customer-id! conn "https://id.example" "alice"))
        (check-true (bind-product-account! conn customer "publy" "account-a"))
        (define token (issue-recovery-grant! conn customer "publy" "account-a" 100))
        (define op (string-append "op_" (make-string 64 #\a)))
        (check-false (recovery-operation-status conn "publy" "account-a" op))
        (check-true (redeem-recovery-grant! conn "publy" "account-a" token 101 #:operation-id op))
        (check-eq? (recovery-operation-status conn "publy" "account-a" op) 'pending)
        (check-false (redeem-recovery-grant! conn "publy" "account-a" token 102 #:operation-id op))
        (disconnect conn)
        (set! conn (sqlite3-connect #:database path #:mode 'read/write))
        (check-eq? (recovery-operation-status conn "publy" "account-a" op) 'pending)
        (check-false (complete-recovery-operation! conn "other" "account-a" op 103))
        (check-false (complete-recovery-operation! conn "publy" "account-b" op 103))
        (check-false (complete-recovery-operation! conn "publy" "account-a" op 100))
        (check-true (complete-recovery-operation! conn "publy" "account-a" op 104))
        (check-true (complete-recovery-operation! conn "publy" "account-a" op 105))
        (check-eq? (recovery-operation-status conn "publy" "account-a" op) 'completed)
        (check-equal? (query-value conn "SELECT completed_at FROM commerce_recovery_grant_v1 WHERE operation_id = ?" op) 104))
      (lambda ()
        (when (and conn (connected? conn)) (disconnect conn))
        (delete-directory/files dir)))))

(module+ test
  (test-case "ambiguous redemption reconciles only the original grant and operation"
    (define conn (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (initialize-customer-mapping! conn)
        (define alice (resolve-customer-id! conn "https://id.example" "alice"))
        (check-true (bind-product-account! conn alice "publy" "account-a"))
        (define first (issue-recovery-grant! conn alice "publy" "account-a" 100))
        (define second (issue-recovery-grant! conn alice "publy" "account-a" 100))
        (define op (string-append "op_" (make-string 64 #\a)))
        (define other-op (string-append "op_" (make-string 64 #\b)))
        (check-false (recover-redemption-status conn "publy" "account-a" first op))
        (check-true (redeem-recovery-grant! conn "publy" "account-a" first 101 #:operation-id op))
        (check-eq? (recover-redemption-status conn "publy" "account-a" first op) 'pending)
        (check-false (recover-redemption-status conn "publy" "account-a" second op))
        (check-false (recover-redemption-status conn "publy" "account-a" first other-op))
        (check-false (recover-redemption-status conn "other" "account-a" first op))
        (check-false (recover-redemption-status conn "publy" "account-b" first op))
        (check-false (redeem-recovery-grant! conn "publy" "account-a" second 102 #:operation-id op))
        (check-true (complete-recovery-operation! conn "publy" "account-a" op 103))
        (check-eq? (recover-redemption-status conn "publy" "account-a" first op) 'completed)
        (check-true (redeem-recovery-grant! conn "publy" "account-a" second 104 #:operation-id other-op)))
      (lambda () (disconnect conn)))))

(module+ test
  (test-case "independent recovery operations cannot overlap for one account"
    (define conn (sqlite3-connect #:database 'memory))
    (dynamic-wind
      void
      (lambda ()
        (initialize-customer-mapping! conn)
        (define alice (resolve-customer-id! conn "https://id.example" "alice"))
        (check-true (bind-product-account! conn alice "publy" "account-a"))
        (check-true (bind-product-account! conn alice "publy" "account-b"))
        (define first (issue-recovery-grant! conn alice "publy" "account-a" 100))
        (define second (issue-recovery-grant! conn alice "publy" "account-a" 100))
        (define unrelated (issue-recovery-grant! conn alice "publy" "account-b" 100))
        (define op-a (string-append "op_" (make-string 64 #\a)))
        (define op-b (string-append "op_" (make-string 64 #\b)))
        (define op-c (string-append "op_" (make-string 64 #\c)))
        (check-true (redeem-recovery-grant! conn "publy" "account-a" first 101 #:operation-id op-a))
        (check-false (redeem-recovery-grant! conn "publy" "account-a" second 102 #:operation-id op-b))
        (check-false (recovery-operation-status conn "publy" "account-a" op-b))
        (check-true (redeem-recovery-grant! conn "publy" "account-b" unrelated 102 #:operation-id op-c))
        (check-eq? (recover-redemption-status conn "publy" "account-a" first op-a) 'pending)
        (check-true (complete-recovery-operation! conn "publy" "account-a" op-a 103))
        (check-true (redeem-recovery-grant! conn "publy" "account-a" second 104 #:operation-id op-b))
        (check-eq? (recovery-operation-status conn "publy" "account-b" op-c) 'pending))
      (lambda () (disconnect conn)))))
