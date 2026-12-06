#lang racket/base

;; Publy owns rotation and encryption. These requests travel over its private
;; Unix socket; the directory and socket ACLs authorize the Commerce service.
(provide make-publy-ownership-verifier make-publy-key-deliverer
         make-publy-account-enroller make-publy-hosted-status)
(require json net/http-client permit/json racket/unix-socket)

(define (check-socket socket)
  (unless (and unix-socket-available? (path-string? socket) (absolute-path? socket))
    (error 'publy-recovery-adapter "an absolute Unix socket path is required")))

(define (exchange socket path payload [limit 4096])
  (define custodian (make-custodian))
  (dynamic-wind
    void
    (lambda ()
      (define result (make-channel))
      (parameterize ([current-custodian custodian])
        (thread
         (lambda ()
           (channel-put result
             (with-handlers ([exn:fail? (lambda (_) 'unavailable)])
               (define-values (in out) (unix-socket-connect socket))
               (define-values (status _headers body)
                 (http-sendrecv "publy" path
                   #:ssl? (list #f in out close-output-port)
                   #:method "POST" #:content-decode '()
                   #:headers '(#"Content-Type: application/json")
                   #:data (jsexpr->bytes payload)))
               (cond
                 [(regexp-match? #px#"^HTTP/1[.][01] 200 " status)
                  (define raw (read-bytes (add1 limit) body))
                  (if (and (bytes? raw) (<= (bytes-length raw) limit))
                      (read-json-bytes/strict 'publy-recovery-adapter raw)
                      'unavailable)]
                 [(regexp-match? #px#"^HTTP/1[.][01] (403|409) " status) 'denied]
                 [else 'unavailable]))))))
      (or (sync/timeout 20 result) 'unavailable))
    (lambda () (custodian-shutdown-all custodian))))

(define (single-field result field pattern)
  (and (hash? result) (= (hash-count result) 1)
       (let ([value (hash-ref result field #f)])
         (and (string? value) (regexp-match? pattern value) value))))

(define (make-publy-ownership-verifier socket)
  (check-socket socket)
  (lambda (product credential)
    (and (equal? product "publy")
         (let ([result (exchange socket "/prove" (hasheq 'credential credential))])
           (cond
             [(eq? result 'denied) #f]
             [else (or (single-field result 'account #px"^publy_account_[0-9a-f]{64}$")
                       (error 'publy-ownership "product unavailable"))])))))

(define (make-publy-key-deliverer socket)
  (check-socket socket)
  (lambda (product account grant operation recipient)
    (and (equal? product "publy")
         (single-field
          (exchange socket "/deliver"
                    (hasheq 'account account 'grant grant 'operation operation 'recipient recipient))
          'ciphertext #px"^[A-Za-z0-9_-]{342}$"))))

(define (make-publy-account-enroller socket)
  (check-socket socket)
  (lambda (customer)
    (single-field (exchange socket "/enroll" (hasheq 'customer customer))
                  'account #px"^publy_account_[0-9a-f]{64}$")))

(define (make-publy-hosted-status socket)
  (check-socket socket)
  (lambda (account)
    (define result (exchange socket "/hosted-status" (hasheq 'account account) 32768))
    (and (hash? result)
         (cond
           [(equal? (hash-ref result 'status #f) "active")
            (define expires (hash-ref result 'validUntil #f))
            (define setup (hash-ref result 'setupUrl #f))
            (and (string? expires) (<= (string-length expires) 40)
                 (string? setup) (regexp-match? #px"^https://[^[:space:]/@?#]+/setup$" setup)
                 (hasheq 'status "active" 'validUntil expires 'setupUrl setup))]
           [(equal? (hash-ref result 'status #f) "purchase-required")
            (define link (hash-ref result 'purchaseUrl #f))
            (define qr (hash-ref result 'qrDataUrl #f))
            (define safe-link
              (and (string? link)
                   (regexp-match? #px"^(?:https://(?:[A-Za-z0-9-]+[.])*alipay[.]com(?:[/?#]|$)|alipays://platformapi/startapp(?:[?#]|$))" link)
                   link))
            (define safe-qr (and (string? qr) (regexp-match? #px"^data:image/png;base64,[A-Za-z0-9+/=]+$" qr) qr))
            (and (or safe-link safe-qr
                  (and (not (hash-has-key? result 'purchaseUrl))
                       (not (hash-has-key? result 'qrDataUrl))))
                 (for/fold ([response (hasheq 'status "purchase-required")])
                           ([field (in-list (list (cons 'purchaseUrl safe-link) (cons 'qrDataUrl safe-qr)))] #:when (cdr field))
                   (hash-set response (car field) (cdr field))))]
           [else #f]))))
