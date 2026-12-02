#lang racket/base
;; Customer binding requires recent browser authentication AND a trusted
;; product verifier. The verifier must authenticate the product service,
;; enforce rate limits, and return only the stable product account identifier.
;; Never accept a browser-supplied account identifier as proof of ownership.
(provide customer-bind-legacy-account!)
(require "customer-identity.rkt" "customer-mapping.rkt")

(define (customer-bind-legacy-account! conn session product credential
                                      #:verify-product verify-product #:now now)
  (cond
    [(not (customer-session-recent? session now)) 'reauthentication-required]
    [(not (and (equal? product "publy")
               (string? credential) (<= 1 (string-length credential) 512)))
     'denied]
    [else
     (define account (verify-product product credential))
     (cond
       [(not account) 'denied]
       [(not (and (string? account)
                  (regexp-match? #px"^publy_account_[0-9a-f]{64}$" account)))
        'denied]
       [(bind-product-account! conn (customer-session-id session) product account)
        'bound]
       [else 'denied])]))
