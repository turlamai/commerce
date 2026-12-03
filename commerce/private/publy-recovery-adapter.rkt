#lang racket/base

;; Publy owns rotation and encryption. These requests travel over its private
;; Unix socket; the directory and socket ACLs authorize the Commerce service.
(provide make-publy-ownership-verifier make-publy-key-deliverer)
(require json net/http-client permit/json racket/unix-socket)

(define (check-socket socket)
  (unless (and unix-socket-available? (path-string? socket) (absolute-path? socket))
    (error 'publy-recovery-adapter "an absolute Unix socket path is required")))

(define (exchange socket path payload)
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
                  (define raw (read-bytes 4097 body))
                  (if (and (bytes? raw) (<= (bytes-length raw) 4096))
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
