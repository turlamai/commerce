#lang racket/base
(require rackunit db net/url racket/promise web-server/http
         commerce/private/customer-mapping
         commerce/private/customer-identity
         commerce/private/customer-login-callback
         commerce/private/customer-portal-servlet)

(define (req method target [headers '()] [body #f])
  (request method (string->url target) headers (delay '()) body
           "127.0.0.1" 443 "127.0.0.1"))
(define (response-header response name)
  (for/first ([h (in-list (response-headers response))]
              #:when (bytes=? (header-field h) name))
    (header-value h)))

(test-case "portal routes and trusted callback establish a browser session"
  (define conn (sqlite3-connect #:database 'memory))
  (dynamic-wind
    void
    (lambda ()
      (initialize-customer-mapping! conn)
      (define adapter
        (make-customer-identity-adapter
         #:issuer "https://id.example" #:audience "commerce"
         #:clock (lambda () 200)
         #:verify (lambda (artifact)
                    (and (eq? artifact 'verified)
                         (hasheq 'iss "https://id.example" 'aud "commerce"
                                 'sub "alice" 'auth_time 100 'exp 1000)))))
      (define (with-connection action) (action conn))
      (define calls 0)
      (define callback
        (make-customer-login-callback
         #:with-connection with-connection #:adapter adapter
         #:clock (lambda () 200)
         #:finish-oidc (lambda (request)
                         (set! calls (add1 calls))
                         (and (equal? (url->string (request-uri request))
                                      "/customer/callback?code=fixture")
                              'verified))))
      (define router
        (make-customer-portal-servlet
         #:with-connection with-connection #:origin "https://customer.example"
         #:clock (lambda () 200)
         #:login (lambda (_) (response/full 302 #"Found" 200 #"text/plain"
                               (list (header #"Location" #"https://id.example/authorize")) '()))
         #:callback callback))
      (for ([target '("/customer" "/customer/assets/portal.css" "/customer/assets/portal.js")])
        (check-equal? (response-code (router (req #"GET" target))) 200))
      (check-equal? (response-code (router (req #"POST" "/customer"))) 404)
      (check-equal? (response-code (router (req #"GET" "/customer/unknown"))) 404)
      (check-equal? (response-code (router (req #"POST" "/customer/callback?code=fixture"))) 404)
      (check-equal? calls 0)
      (check-equal? (response-code (router (req #"GET" "/customer/login"))) 302)
      (check-equal? (response-code (router (req #"GET" "/customer/callback?code=bad"))) 401)
      (check-equal? (query-value conn "SELECT COUNT(*) FROM commerce_customer_web_session_v1") 0)
      (define success (router (req #"GET" "/customer/callback?code=fixture")))
      (check-equal? (response-code success) 303)
      (check-equal? (response-header success #"Location") #"/customer")
      (check-equal? (response-header success #"Cache-Control") #"no-store")
      (define cookie (response-header success #"Set-Cookie"))
      (check-true (bytes? cookie))
      (define pair (car (regexp-split #rx#";" cookie)))
      (define headers (list (header #"Cookie" pair)
                            (header #"Origin" #"https://customer.example")
                            (header #"Content-Type" #"application/json")))
      (check-equal? (response-code (router (req #"POST" "/v1/customer/session" headers #"{}"))) 200)
      (check-equal? (response-code (router (req #"POST" "/v1/customer/session"
                                                 (cons (header #"Origin" #"https://evil.example") headers)
                                                 #"{}"))) 403))
    (lambda () (disconnect conn))))
