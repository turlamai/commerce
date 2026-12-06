#lang racket/base
;; Explicit opt-in router; no public listener or identity-provider credentials
;; are installed by importing this module. Login handlers must implement the
;; full trusted OIDC flow, including one-use state, nonce and PKCE.
(provide make-customer-portal-servlet)
(require net/url web-server/http
         "customer-servlet.rkt" "customer-portal.rkt"
         "customer-portal-css.rkt" "customer-portal-js.rkt")

(define (not-found)
  (response/full 404 #"Not Found" (current-seconds) #"text/plain; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list #"Not found")))

(define (make-customer-portal-servlet
         #:with-connection with-connection #:origin origin
         #:login login #:callback callback
         #:reauthenticate [reauthenticate #f]
         #:recovery-service [recovery-service #f]
         #:verify-product [verify-product #f] #:deliver-product [deliver-product #f]
         #:enroll-product [enroll-product #f] #:hosted-status [hosted-status #f]
         #:identity-logout [identity-logout #f] #:clock [clock current-seconds])
  (unless (and (procedure? login) (procedure-arity-includes? login 1)
               (procedure? callback) (procedure-arity-includes? callback 1)
               (or (not reauthenticate)
                   (and (procedure? reauthenticate) (procedure-arity-includes? reauthenticate 1))))
    (error 'make-customer-portal-servlet "trusted login handlers required"))
  (unless (or (not recovery-service)
              (and (procedure? recovery-service) (procedure-arity-includes? recovery-service 1)))
    (error 'make-customer-portal-servlet "invalid recovery service handler"))
  (define api (make-customer-api-servlet #:with-connection with-connection
                                        #:origin origin #:clock clock #:verify-product verify-product #:deliver-product deliver-product
                                        #:enroll-product enroll-product #:hosted-status hosted-status))
  (lambda (request)
    (define uri (request-uri request))
    (define target (url->string uri))
    (define method (request-method request))
    (cond
      [(and (equal? method #"GET") (equal? target "/customer"))
       (customer-portal-page #:hosted? (and enroll-product hosted-status #t) #:reauthentication? (and reauthenticate #t) #:identity-logout identity-logout)]
      [(and (equal? method #"GET") (equal? target "/customer/assets/portal.css"))
       (customer-portal-css)]
      [(and (equal? method #"GET") (equal? target "/customer/assets/portal.js"))
       (customer-portal-js)]
      [(and (equal? method #"GET") (equal? target "/customer/login"))
       (login request)]
      [(and reauthenticate (equal? method #"GET") (equal? target "/customer/reauthenticate"))
       (reauthenticate request)]
      [(and (equal? method #"GET")
            (not (url-host uri)) (not (url-scheme uri))
            (not (url-fragment uri))
            (regexp-match? #px"^/customer/callback(?:[?].*)?$" target))
       (callback request)]
      [(and (equal? method #"POST")
            (member target '("/v1/customer/session" "/v1/customer/accounts"
                             "/v1/customer/recovery" "/v1/customer/logout")))
       (api request)]
      [(and enroll-product hosted-status (equal? method #"POST")
            (member target '("/v1/customer/enroll" "/v1/customer/hosted-status")))
       (api request)]
      [(and deliver-product (equal? method #"POST")
            (equal? target "/v1/customer/deliver"))
       (api request)]
      [(and verify-product (equal? method #"POST")
            (equal? target "/v1/customer/bind"))
       (api request)]
      [(and recovery-service (equal? method #"POST")
            (member target '("/v1/recovery/redeem" "/v1/recovery/reconcile"
                             "/v1/recovery/complete")))
       (recovery-service request)]
      [else (not-found)])))
