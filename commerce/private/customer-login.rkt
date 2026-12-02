#lang racket/base
;; Login completion boundary for a trusted OIDC gateway. The gateway must
;; finish authorization-code exchange, state, nonce and PKCE verification
;; before invoking this function. No public callback is installed here.
(provide finish-customer-login)
(require json "customer-identity.rkt" "customer-cookie.rkt")

(define (finish-customer-login conn adapter artifact #:now now)
  (define session (authenticate-customer adapter conn artifact))
  (if (customer-session-active? session now)
       (let-values ([(token csrf) (persist-customer-session! conn session now)])
         ;; The CSRF secret is returned only to the same-origin frontend;
         ;; the session secret is never returned in a JSON body.
         (values (customer-session-cookie token)
                 (jsexpr->bytes (hasheq 'csrf_token csrf))))
       (values #f #f)))
