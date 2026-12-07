#lang racket/base
(provide customer-portal-css)
(require web-server/http)
(define (customer-portal-css)
  (response/full 200 #"OK" (current-seconds) #"text/css; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list
     (string->bytes/utf-8 #<<CSS
:root { color-scheme: light dark; font-family: system-ui, sans-serif; line-height: 1.6; }
* { box-sizing: border-box; }
body { margin: 0; background: Canvas; color: CanvasText; }
main { max-width: 720px; margin: 0 auto; padding: clamp(20px, 5vw, 56px); }
header { margin-bottom: 32px; }
h1 { font-size: 2rem; line-height: 1.2; margin: 0; }
h2 { font-size: 1.2rem; margin-top: 0; }
section { border: 1px solid GrayText; border-radius: 12px; padding: 24px; margin-bottom: 20px; }
button, select, input, a { font: inherit; }
button, select, input { padding: 8px 12px; border: 1px solid GrayText; border-radius: 6px; }
button { cursor: pointer; }
button:disabled { cursor: default; opacity: .6; }
#binding { border-top: 1px solid GrayText; margin-top: 24px; padding-top: 12px; }
#legacy-key { display: block; width: 100%; margin: 8px 0 12px; }
:focus-visible { outline: 3px solid Highlight; outline-offset: 3px; }
li { overflow-wrap: anywhere; margin: 12px 0; }
[hidden] { display: none !important; }
#checkout-qr { display: block; width: min(100%, 240px); height: auto; margin: 12px 0; }
#checkout-link, #setup-link { display: inline-block; padding: 8px 0; }
#hosted button, #accounts button { margin: 4px 4px 4px 0; }
#previous-account { margin-bottom: 16px; }
#previous-account summary { cursor: pointer; }
#key-value { display: block; overflow-wrap: anywhere; margin: 12px 0; }
#status { min-height: 1.6em; overflow-wrap: anywhere; }
CSS
))))
