#lang racket/base
;; HTTP boundary for the dedicated recovery service. TLS and request-size
;; limits must also be enforced by the deployment before buffering.
(provide make-recovery-service-servlet)
(require net/url web-server/http "recovery-http.rkt")

(define (unique-header request name)
  (define matches
    (for/list ([h (in-list (request-headers/raw request))]
               #:when (string-ci=? (bytes->string/latin-1 (header-field h)) name))
      (bytes->string/utf-8 (header-value h))))
  (and (= (length matches) 1) (car matches)))

(define (decode-mac value)
  (and (string? value) (regexp-match? #px"^[0-9a-f]{64}$" value)
       (list->bytes
        (for/list ([i (in-range 0 64 2)])
          (string->number (substring value i (+ i 2)) 16)))))

(define (reply status body)
  (response/full status #"Recovery service" (current-seconds) #"application/json"
    (list (header #"Cache-Control" #"no-store")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list body)))

(define (make-recovery-service-servlet
         #:with-connection with-connection #:issuer issuer
         #:resolve-key resolve-key #:allow-recovery-scope allow-scope
         #:claim-once! claim-once! #:clock [clock current-seconds])
  (unless (and (procedure-arity-includes? with-connection 1)
               (string? issuer) (<= 1 (string-length issuer) 256)
               (procedure-arity-includes? resolve-key 1)
               (procedure-arity-includes? allow-scope 4)
               (procedure-arity-includes? claim-once! 3)
               (procedure-arity-includes? clock 0))
    (error 'make-recovery-service-servlet "invalid recovery service configuration"))
  (lambda (request)
    (with-handlers ([exn:fail? (lambda (_) (reply 503 #"{\"error\":\"recovery-unavailable\"}"))])
      (define target (url->string (request-uri request)))
      (define raw (or (request-post-data/raw request) #""))
      (define content-type (unique-header request "content-type"))
      (define service (unique-header request "x-commerce-service-id"))
      (define timestamp-text (unique-header request "x-commerce-timestamp"))
      (define nonce (unique-header request "x-commerce-nonce"))
      (define mac (decode-mac (unique-header request "x-commerce-mac")))
      (cond
        [(not (and (equal? (request-method request) #"POST")
                   (member target '("/v1/recovery/redeem" "/v1/recovery/reconcile" "/v1/recovery/complete"))))
         (reply 404 #"{\"error\":\"not-found\"}")]
        [(> (bytes-length raw) 8192) (reply 413 #"{\"error\":\"request-too-large\"}")]
        [(not (and content-type (regexp-match? #px"(?i:^application/json(?:;[ ]*charset=utf-8)?$)" content-type)))
         (reply 415 #"{\"error\":\"unsupported-media-type\"}")]
        [(not (and service nonce mac timestamp-text
                   (regexp-match? #px"^(?:0|[1-9][0-9]{0,15})$" timestamp-text)))
         (reply 401 #"{\"error\":\"unauthenticated\"}")]
        [else
         (define-values (status body)
           (with-connection
            (lambda (conn)
              (handle-recovery-service-post conn #:method "POST" #:path target #:body raw
                #:service-id service #:timestamp (string->number timestamp-text)
                #:nonce nonce #:mac mac #:issuer issuer #:resolve-key resolve-key
                #:allow-recovery-scope allow-scope #:claim-once! claim-once! #:now (clock)))))
         (reply status body)]))))
