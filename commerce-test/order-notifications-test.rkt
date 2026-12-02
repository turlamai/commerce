#lang racket/base

(require commerce commerce/journal commerce/provider commerce/storage
         commerce/storage/sqlite commerce/notifications
         (only-in commerce/private/notification-store
                  claim-notification! begin-notification-send! record-notification-result!)
         (submod commerce/storage/sqlite notification-connection)
         db file/sha1 racket/file rackunit)

(define (with-database proc)
  (define dir (make-temporary-file "commerce-notification-test-~a" 'directory))
  (dynamic-wind void
                (lambda () (proc (build-path dir "commerce.sqlite")))
                (lambda () (delete-directory/files dir))))

(define (record! storage id [kind 'payment-succeeded] #:order [order "order-1"]
                 #:through [through #f])
  (define raw (string->bytes/utf-8 id))
  (journal-accept!
   storage raw (make-verified-payment-event
                "fixture" id (bytes->hex-string (sha256-bytes raw))
                kind order "offer" "customer" (money "USD" 1500) 10
                #:paid-through through)
   #:received-at 11))

(test-case "projection commits a notification with the order and only once"
  (with-database
   (lambda (path)
     (define storage (open-sqlite-commerce-storage path))
     (define sql (sqlite3-connect #:database path))
     (dynamic-wind
       void
       (lambda ()
         (record! storage "payment")
         (query-exec sql "CREATE TRIGGER fail_enqueue BEFORE INSERT ON commerce_order_notification
                          BEGIN SELECT RAISE(ABORT, 'fixture failure'); END")
         (check-exn exn:fail:sql? (lambda () (storage-project-next! storage #:processed-at 12)))
         (for ([table '("commerce_order_projection" "commerce_issuance_outbox"
                        "commerce_projection_event" "commerce_order_notification")])
           (check-equal? (query-value sql (string-append "SELECT count(*) FROM " table)) 0))
         (query-exec sql "DROP TRIGGER fail_enqueue")
         (storage-project-next! storage #:processed-at 12)
         (record! storage "payment")
         (record! storage "another-paid-event")
         (record! storage "sub" #:order "subscription" #:through 500)
         (record! storage "refund-first" 'payment-refunded #:order "refunded")
         (record! storage "late-pay" #:order "refunded")
         (for ([i (in-range 4)]) (storage-project-next! storage #:processed-at 13))
         (check-false (storage-project-next! storage #:processed-at 14))
         (check-equal? (query-value sql "SELECT count(*) FROM commerce_order_notification") 1))
       (lambda () (disconnect sql) (storage-close storage))))))

(test-case "ambiguity and retries survive reopening, and reconciliation preserves the key"
  (with-database
   (lambda (path)
     (define storage (open-sqlite-commerce-storage path))
     (record! storage "payment")
     (storage-project-next! storage #:processed-at 12)
     (storage-close storage)
     (define now 12)
     (define (clock) now)
     (define seen '())
     (define (dispatch result)
       (lambda (job)
         (set! seen (cons (order-notification-key job) seen))
         (check-equal? (order-notification-order-id job) "order-1")
         result))
     (define (run-at time result)
       (set! now time)
       (run-order-notification! path (dispatch result) #:clock clock))
     (check-eq? (run-at 12 'retryable) 'pending)
     (check-false (run-at 41 'delivered))
     (check-eq? (run-at 42 'retryable) 'pending)
     (check-false (run-at 101 'delivered))
     (check-eq? (run-at 102 'retryable) 'dead)
     (define key (car seen))
     (check-true (andmap (lambda (candidate) (equal? key candidate)) seen))
     (check-false (reconcile-order-notification! path key 'confirmed-delivered "fixture" #:now 102))
     (check-eq? (reconcile-order-notification! path key 'redrive "fixture" #:now 103) 'pending)
     (check-eq? (run-at 103 'ambiguous) 'review)
     (check-false (run-at 200 'delivered))
     (check-false (reconcile-order-notification! path key 'redrive "fixture" #:now 200))
     (check-eq? (reconcile-order-notification! path key 'confirmed-not-sent "fixture" #:now 200)
                'pending)
     (check-eq? (run-at 200 'delivered) 'delivered)
     (check-false (run-at 300 'delivered))
     (check-true (andmap (lambda (candidate) (equal? key candidate)) seen)))))

(test-case "v10 migration preserves projected orders without sending historical notifications"
  (with-database
   (lambda (path)
     (define storage (open-sqlite-commerce-storage path))
     (record! storage "before-upgrade" #:order "old")
     (storage-project-next! storage #:processed-at 12)
     (storage-close storage)
     (define sql (sqlite3-connect #:database path))
     (query-exec sql "DROP TABLE commerce_order_notification")
     (query-exec sql "PRAGMA user_version = 10")
     (check-exn exn:fail? (lambda () (order-notification-exceptions path #:now 12)))
     (check-equal? (query-value sql "PRAGMA user_version") 10)
     (define upgraded (open-sqlite-commerce-storage path))
     (dynamic-wind
       void
       (lambda ()
         (check-equal? (query-value sql "PRAGMA user_version") 11)
         (check-equal? (query-value sql "SELECT count(*) FROM commerce_order_projection") 1)
         (check-equal? (query-value sql "SELECT count(*) FROM commerce_order_notification") 0)
         (record! upgraded "after-upgrade" #:order "new")
         (storage-project-next! upgraded #:processed-at 12)
         (check-equal? (query-value sql "SELECT count(*) FROM commerce_order_notification") 1))
       (lambda () (storage-close upgraded) (disconnect sql))))))

(test-case "reclaimed lease rejects stale worker and expired send requires confirmation"
  (with-database
   (lambda (path)
     (define storage (open-sqlite-commerce-storage path))
     (record! storage "paid")
     (storage-project-next! storage #:processed-at 12)
     (storage-close storage)
     (define (claim now expiry)
       (call-with-notification-db path (lambda (db) (claim-notification! db now expiry))))
     (define (begin-send job now)
       (call-with-notification-db path (lambda (db) (begin-notification-send! db job now))))
     (define stale (claim 12 14))
     (check-false (claim 13 16))
     (define active (claim 14 16))
     (check-equal? (order-notification-key stale) (order-notification-key active))
     (check-false (begin-send stale 14))
     (check-true (begin-send active 14))
     (check-false (claim 15 18))
     (define key (order-notification-key active))
     (check-equal? (order-notification-exceptions path #:now 16)
                   (list (hasheq 'operation_key key 'status "review"
                                 'attempts 1 'failure "dispatch-lease-expired")))
     (check-false
      (call-with-notification-db
       path (lambda (db) (record-notification-result! db active 'delivered 16))))
     (check-false (claim 17 20))
     (check-eq? (reconcile-order-notification! path key 'confirmed-delivered "fixture" #:now 18)
                'delivered)
     (check-false (reconcile-order-notification! path key 'confirmed-delivered "fixture" #:now 18))
     (check-equal? (order-notification-exceptions path #:now 18) '())
     (check-equal?
      (call-with-notification-db
       path
       (lambda (db)
         (query-rows db "SELECT action, operator, reason, subject FROM commerce_operator_audit"))
       #:read-only? #t)
      (list (vector "notification-reconcile" "fixture" "confirmed-delivered" key))))))
