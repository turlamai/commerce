#lang racket/base
(require rackunit db racket/file commerce/private/customer-mapping
         commerce/private/customer-identity)

(test-case "opaque web sessions persist, expire and revoke independently"
  (define dir (make-temporary-file "commerce-session-~a" 'directory))
  (define path (build-path dir "session.sqlite"))
  (define conn #f)
  (dynamic-wind
    void
    (lambda ()
      (set! conn (sqlite3-connect #:database path #:mode 'create))
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter #:issuer "https://id.example"
          #:audience "commerce" #:clock (lambda () 200)
          #:verify (lambda (_) (hasheq 'iss "https://id.example" 'aud "commerce"
                                      'sub "alice" 'auth_time 100 'exp 50000))))
      (define context (authenticate-customer adapter conn 'fixture))
      (define-values (token csrf) (persist-customer-session! conn context 200))
      (define-values (other-token other-csrf) (persist-customer-session! conn context 200))
      (check-not-equal? token other-token)
      (check-not-equal? csrf other-csrf)
      (check-equal? (query-list conn "SELECT length(digest) FROM commerce_customer_web_session_v1") '(32 32))
      (check-equal? (query-list conn "SELECT length(csrf_digest) FROM commerce_customer_web_session_v1") '(32 32))
      (check-false (lookup-web-session conn token 199))
      (check-false (lookup-web-session conn token 29000))
      (check-false (lookup-web-session conn "invalid" 201))
      (check-false (web-session-csrf-valid? conn token other-csrf 201))
      (check-true (web-session-csrf-valid? conn token csrf 201))
      (disconnect conn)
      (set! conn (sqlite3-connect #:database path #:mode 'read/write))
      (define restored (lookup-web-session conn token 201))
      (check-equal? (customer-session-id restored) (customer-session-id context))
      (check-true (customer-session-recent? restored 400))
      (check-false (customer-session-recent? restored 401))
      (check-true (revoke-web-session! conn token 402))
      (check-false (revoke-web-session! conn token 403))
      (check-false (lookup-web-session conn token 403))
      (check-false (web-session-csrf-valid? conn token csrf 403))
      (check-true (web-session-csrf-valid? conn other-token other-csrf 403)))
    (lambda ()
      (when (and conn (connected? conn)) (disconnect conn))
      (delete-directory/files dir))))
