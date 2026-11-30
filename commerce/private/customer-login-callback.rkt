#lang racket/base
;; Trusted OIDC gateway callback adapter. The supplied finish-oidc procedure
;; must consume a browser-bound one-use state and validate code exchange,
;; PKCE, nonce, issuer, signature, audience and expiry before returning
;; an opaque artifact accepted by the configured identity adapter.
(provide make-customer-login-callback)
(require web-server/http "customer-login.rkt")

(define (failure code)
  (response/full code #"Sign-in failed" (current-seconds)
    #"text/plain; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"Referrer-Policy" #"no-referrer")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list #"Sign-in could not be completed. Return to the customer center and try again.")))

(define (make-customer-login-callback
         #:with-connection with-connection #:adapter adapter
         #:finish-oidc finish-oidc #:clock [clock current-seconds])
  (unless (and (procedure? with-connection)
               (procedure-arity-includes? with-connection 1)
               (procedure? finish-oidc)
               (procedure-arity-includes? finish-oidc 1)
               (procedure? clock) (procedure-arity-includes? clock 0))
    (error 'make-customer-login-callback "trusted OIDC integration required"))
  (lambda (request)
    (with-handlers ([exn:fail? (lambda (_) (failure 503))])
      (cond
        [(not (equal? (request-method request) #"GET")) (failure 405)]
        [else
         (define artifact (finish-oidc request))
         (if (not artifact) (failure 401)
             (let-values ([(cookie bootstrap)
                           (with-connection
                            (lambda (conn)
                              (finish-customer-login conn adapter artifact #:now (clock))))])
               (if (not cookie) (failure 401)
                   ;; Never include the artifact, authorization code, CSRF
                   ;; proof or session token in the redirect target.
                   ;; The portal obtains a new CSRF proof via same-origin POST.
                   (response/full 303 #"See Other" (current-seconds)
                     #"text/plain; charset=utf-8"
                     (list (header #"Location" #"/customer")
                           (header #"Set-Cookie" (string->bytes/utf-8 cookie))
                           (header #"Cache-Control" #"no-store")
                           (header #"Referrer-Policy" #"no-referrer")
                           (header #"X-Content-Type-Options" #"nosniff"))
                     (list #"Signed in")))))]))))
