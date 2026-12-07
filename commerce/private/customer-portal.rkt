#lang racket/base
;; Same-origin customer portal shell. No inline script, third-party assets,
;; remote account identifiers, or credentials are embedded in this page.
(provide customer-portal-page)
(require racket/string web-server/http)
(define (customer-portal-page #:reauthentication? [reauthentication? #f]
                              #:hosted? [hosted? #f]
                              #:identity-logout [identity-logout #f])
  (response/full 200 #"OK" (current-seconds) #"text/html; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"Content-Security-Policy" #"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src data:; base-uri 'none'; frame-ancestors 'none'; form-action 'self'")
          (header #"Referrer-Policy" #"no-referrer")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list
     (string->bytes/utf-8
      (string-replace (string-replace (string-replace #<<HTML
<!doctype html>
<html lang="<!--language-->">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Customer center</title>
<link rel="stylesheet" href="/customer/assets/portal.css">
<script src="/customer/assets/portal.js" defer></script>
</head>
<body>
<main>
<!--entry-->
<section id="signed-in" hidden>
<div id="account-controls">
<h2>Product accounts</h2>
<label for="product">Product</label>
<select id="product"><option value="publy">Publy</option></select>
<button id="load" type="button">Refresh accounts</button>
</div>
<section id="hosted" hidden aria-labelledby="hosted-title">
  <h3 id="hosted-title">Publy Personal</h3>
  <p>¥29 / 自然月，手动续费。</p>
  <button id="enroll" type="button">开通 Publy</button>
  <p id="hosted-state" role="status" aria-live="polite"></p>
  <a id="checkout-link" hidden rel="noreferrer" target="_blank">前往支付宝付款</a>
  <img id="checkout-qr" hidden alt="支付宝付款二维码" width="240" height="240">
  <button id="refresh-hosted" type="button" hidden>已完成付款，刷新权益</button>
  <button id="get-key" type="button" hidden>领取或重置 API Key</button>
  <a id="setup-link" hidden rel="noreferrer">连接公众号</a>
</section>
<ul id="accounts"></ul>
<details id="previous-account" hidden><summary>关联已有的 Publy 账户</summary></details>
<form id="binding" hidden autocomplete="off">
<h3>Link an existing Publy account</h3>
<p>Enter your current Publy API key to prove ownership. Your existing subscription stays unchanged.</p>
<label for="legacy-key">Current API key</label>
<input id="legacy-key" type="password" required maxlength="512" autocomplete="off" spellcheck="false">
<button id="bind" type="submit">Link account</button>
</form>
<p id="reauth-info"><!--reauthenticate--></p>
<section id="delivered-key" hidden aria-labelledby="delivered-key-heading">
<h3 id="delivered-key-heading">New Publy API key</h3>
<p>Save this key securely. Your previous key has stopped working.</p>
<code id="key-value"></code>
<button id="copy-key" type="button">复制 Key</button>
<button id="hide-key" type="button">Clear key from this page</button>
</section>
<button id="logout" type="button">Sign out</button>
</section>
<p id="status" role="status" aria-live="polite"></p>
</main>
</body>
</html>
HTML
                                      "<!--entry-->"
                                      (if hosted?
                                          "<header><h1>Publy 托管</h1><p>使用同一个邮箱开通、续费和重置 API Key。</p></header><section id=\"signed-out\"><a href=\"/customer/login\">使用邮箱继续</a></section>"
                                          "<header><h1>Customer center</h1><p>Manage your product accounts and access.</p></header><section id=\"signed-out\"><h2>Sign in</h2><p>Use your verified identity to access your accounts.</p><a href=\"/customer/login\">Sign in</a></section>"))
                      "<!--language-->" (if hosted? "zh-CN" "en"))
                      "<!--reauthenticate-->"
                      (if reauthentication?
                          (string-append
                           (if hosted?
                               "<a href=\"/customer/reauthenticate\">重新验证邮箱</a>"
                               "Account recovery requires recent authentication. <a href=\"/customer/reauthenticate\">Sign in again</a>.")
                           (if (and identity-logout
                                    (regexp-match? #px"^https://[A-Za-z0-9.:/-]+$" identity-logout))
                               (string-append
                                " If your identity session persists, <a id=\"identity-logout\" href=\""
                                identity-logout "\" target=\"_blank\" rel=\"noopener noreferrer\">sign out of the identity provider</a> first.")
                               ""))
                          ""))))))
