#lang racket/base
;; Same-origin customer portal shell. No inline script, third-party assets,
;; remote account identifiers, or credentials are embedded in this page.
(provide customer-portal-page)
(require web-server/http)
(define (customer-portal-page)
  (response/full 200 #"OK" (current-seconds) #"text/html; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"Content-Security-Policy" #"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'")
          (header #"Referrer-Policy" #"no-referrer")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list
     (string->bytes/utf-8 #<<HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Customer center</title>
<link rel="stylesheet" href="/customer/assets/portal.css">
<script src="/customer/assets/portal.js" defer></script>
</head>
<body>
<main>
<header><h1>Customer center</h1><p>Manage your product accounts and access.</p></header>
<section id="signed-out"><h2>Sign in</h2><p>Use your verified identity to access your accounts.</p><a href="/customer/login">Sign in</a></section>
<section id="signed-in" hidden>
<h2>Product accounts</h2>
<label for="product">Product</label>
<select id="product"><option value="publy">Publy</option></select>
<button id="load" type="button">Refresh accounts</button>
<ul id="accounts"></ul>
<p>Account recovery requires recent authentication.</p>
<button id="logout" type="button">Sign out</button>
</section>
<p id="status" role="status" aria-live="polite"></p>
</main>
</body>
</html>
HTML
))))
