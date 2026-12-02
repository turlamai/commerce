#lang racket/base
;; Browser cookie boundary. The HTTP adapter must preserve all Cookie header
;; instances rather than choosing the first one. Never log cookie values.
(provide customer-session-cookie clear-customer-session-cookie
         extract-customer-session-cookie extract-unique-cookie)
(require racket/string)

(define cookie-name "__Host-commerce-session")
(define (session-token? value)
  (and (string? value) (regexp-match? #px"^ses_[0-9a-f]{64}$" value)))

(define (customer-session-cookie token)
  (unless (session-token? token)
    (error 'customer-session-cookie "invalid session token"))
  (string-append cookie-name "=" token
                 "; Path=/; Secure; HttpOnly; SameSite=Lax"))

(define (clear-customer-session-cookie)
  (string-append cookie-name
                 "=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0"))

(define (extract-unique-cookie headers name valid?)
  (and (list? headers)
       (andmap string? headers)
       (<= (length headers) 8)
       (<= (for/sum ([header (in-list headers)]) (string-length header)) 8192)
       (let ([matches
              (for*/list ([header (in-list headers)]
                          [part (in-list (string-split header ";"))]
                          #:do [(define entry (string-trim part))
                                (define pair (regexp-match #px"^([^=]+)=(.*)$" entry))]
                          #:when (and pair (equal? (string-trim (cadr pair)) name)))
                (caddr pair))])
         (and (= (length matches) 1)
              (valid? (car matches))
              (car matches)))))

(define (extract-customer-session-cookie headers)
  (extract-unique-cookie headers cookie-name session-token?))
