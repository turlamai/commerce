#lang racket/base
;; Opt-in web-server adapter. The deployment must terminate TLS, restrict
;; request sizes before buffering, and supply a configured canonical origin.
;; Login and CSRF bootstrap are intentionally not installed by this adapter.
(provide make-customer-api-servlet)
(require net/url racket/list web-server/http
         "customer-http.rkt" "customer-cookie.rkt")

(define (header-values request name)
  (for/list ([h (in-list (request-headers/raw request))]
             #:when (bytes-ci=? (header-field h) name))
    (bytes->string/utf-8 (header-value h) #f)))

(define (bytes-ci=? a b)
  (string-ci=? (bytes->string/latin-1 a) (bytes->string/latin-1 b)))

(define (unique-header request name)
  (define values (header-values request name))
  (and (= (length values) 1) (car values)))

(define (make-customer-api-servlet
         #:with-connection with-connection
         #:origin origin #:verify-product [verify-product #f]
         #:deliver-product [deliver-product #f]
         #:enroll-product [enroll-product #f] #:hosted-status [hosted-status #f]
         #:clock [clock current-seconds])
  (unless (and (procedure? with-connection)
               (procedure-arity-includes? with-connection 1)
               (string? origin)
               (regexp-match? #px"^https://[^/?#@ ]+$" origin)
               (or (not verify-product)
                   (and (procedure? verify-product) (procedure-arity-includes? verify-product 2)))
               (or (not deliver-product) (procedure-arity-includes? deliver-product 5))
               (procedure? clock) (procedure-arity-includes? clock 0))
    (error 'make-customer-api-servlet "invalid customer deployment configuration"))
  (lambda (request)
    (with-handlers ([exn:fail?
                     (lambda (_)
                       (response/full 503 #"Unavailable" (current-seconds)
                                      #"application/json"
                                      (list (header #"Cache-Control" #"no-store"))
                                      (list #"{\"error\":\"customer-unavailable\"}")))])
      (define path (url->string (request-uri request)))
      (define method (bytes->string/utf-8 (request-method request)))
      (define token (extract-customer-session-cookie (header-values request #"cookie")))
      (define csrf (unique-header request #"x-commerce-csrf"))
      (define observed-origin (unique-header request #"origin"))
      (define content-type (unique-header request #"content-type"))
      (define-values (status headers body)
        (if (not (and content-type
                      (regexp-match? #px"(?i:^application/json(?:;[ ]*charset=utf-8)?$)" content-type)))
            (values 415 (list (cons "Cache-Control" "no-store"))
                    #"{\"error\":\"unsupported-media-type\"}")
            (with-connection
             (lambda (conn)
               (handle-customer-http conn #:method method #:path path
                 #:body (or (request-post-data/raw request) #"")
                 #:session-token token #:csrf-token csrf
                 #:origin observed-origin #:expected-origin origin #:now (clock)
                 #:verify-product verify-product #:deliver-product deliver-product
                 #:enroll-product enroll-product #:hosted-status hosted-status)))))
      (define response-headers
        (for/list ([h (in-list headers)] #:unless (equal? (car h) "Content-Type"))
          (header (string->bytes/utf-8 (car h)) (string->bytes/utf-8 (cdr h)))))
      (response/full status #"Customer API" (current-seconds) #"application/json"
        (if (and (= status 200) (equal? path "/v1/customer/logout"))
            (cons (header #"Set-Cookie" (string->bytes/utf-8 (clear-customer-session-cookie)))
                  response-headers)
            response-headers)
        (list body)))))
