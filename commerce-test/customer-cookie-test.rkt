#lang racket/base
(require rackunit commerce/private/customer-cookie)
(test-case "host-only session cookies enforce secure attributes and reject ambiguity"
  (define token (string-append "ses_" (make-string 64 #\a)))
  (define other (string-append "ses_" (make-string 64 #\b)))
  (define pair (string-append "__Host-commerce-session=" token))
  (check-equal? (customer-session-cookie token)
                (string-append pair "; Path=/; Secure; HttpOnly; SameSite=Lax"))
  (check-equal? (clear-customer-session-cookie)
                "__Host-commerce-session=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0")
  (check-exn exn:fail? (lambda () (customer-session-cookie "invalid")))
  (check-equal? (extract-customer-session-cookie (list (string-append "theme=dark; " pair))) token)
  (check-equal? (extract-customer-session-cookie (list "theme=dark" pair)) token)
  (check-false (extract-customer-session-cookie (list pair pair)))
  (check-false (extract-customer-session-cookie
                 (list (string-append pair "; __Host-commerce-session=" other))))
  (check-false (extract-customer-session-cookie '("__Host-commerce-session=invalid")))
  (check-false (extract-customer-session-cookie '("theme=dark")))
  (check-false (extract-customer-session-cookie (list (make-string 8193 #\a) pair))))
