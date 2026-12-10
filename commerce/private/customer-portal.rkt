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
      (render-page #<<HTML
<!doctype html>
<html lang="<!--language-->">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title><!--title--></title>
<link rel="stylesheet" href="/customer/assets/portal.css">
<script src="/customer/assets/portal.js" defer></script>
</head>
<body<!--theme-->>
<!--navigation-->
<main>
<!--entry-->
<section id="signed-in" hidden>
<!--dashboard-heading-->
<div id="account-controls">
<h2>Product accounts</h2>
<label for="product">Product</label>
<select id="product"><option value="publy">Publy</option></select>
<button id="load" type="button">Refresh accounts</button>
</div>
<section id="hosted" hidden aria-labelledby="hosted-title">
  <div class="plan-heading"><h2 id="hosted-title">Publy Personal</h2><p><strong>¥29</strong> / 自然月</p></div>
  <button id="enroll" type="button">查看购买方式</button>
  <p id="hosted-state" role="status" aria-live="polite"></p>
  <a id="checkout-link" hidden rel="noreferrer" target="_blank">打开支付宝 App 付款</a>
  <img id="checkout-qr" hidden alt="支付宝付款二维码" width="240" height="240">
  <button id="refresh-hosted" type="button" hidden>已完成付款，刷新权益</button>
</section>
<ul id="accounts" aria-label="Publy"></ul>
<section id="account-key" hidden aria-labelledby="account-key-heading">
  <h2 id="account-key-heading">API Key</h2>
  <p id="account-key-default">连接 Publy 客户端，或在忘记当前 Key 时重置。</p>
  <p id="account-key-onboarding" hidden>首次使用请领取并保存 Key，连接公众号和投递时都会用到。已有可用的 Key 可以直接继续，丢失时再重置。</p>
  <button id="get-key" type="button">领取或重置 API Key</button>
  <p id="reauth-info"><!--reauthenticate--></p>
</section>
<section id="delivered-key" hidden aria-labelledby="delivered-key-heading">
<h3 id="delivered-key-heading"><!--new-key--></h3>
<p><!--key-detail--></p>
<code id="key-value"></code>
<button id="copy-key" type="button"><!--copy-key--></button>
<button id="hide-key" type="button"><!--clear-key--></button>
</section>
<section id="first-draft" hidden aria-labelledby="connect-heading">
  <h2 id="connect-heading">2. 连接微信公众号</h2>
  <p>打开连接页，填入 Publy Key，再按提示添加 IP 白名单并连接公众号。需要公众号的 AppID、AppSecret、草稿和素材上传权限。</p>
  <p class="onboarding-links"><a id="setup-link" hidden rel="noreferrer">打开公众号连接页</a> <a href="https://publy.jrtx.site/wechat.html">查看连接指南</a></p>
  <h2>3. 选一种方式投递</h2>
  <div class="onboarding-paths">
    <div>
      <h3>用网页排版台</h3>
      <p>粘贴或打开 Markdown，排好版后点「让 Publy 送进草稿箱」→「已有 Key，继续投递」。填入 Key，选中公众号并确认。</p>
      <a href="https://publy-api.jrtx.site/workbench/">打开网页排版台</a>
    </div>
    <div>
      <h3>用 Obsidian 插件</h3>
      <p>在桌面 Obsidian 的社区插件里搜索 Publy，安装并启用。在 Publy 设置中填入 Server 地址 <code>https://publy-api.jrtx.site</code> 和 Key，点「测试连接」。打开笔记，在命令面板找「发布当前笔记」，选择公众号并确认。</p>
      <a href="https://community.obsidian.md/plugins/publy">查看 Publy 社区插件</a>
    </div>
  </div>
  <p>最后到<a href="https://mp.weixin.qq.com/">微信公众平台</a>的草稿箱检查文章。确认后由你在微信后台发布。</p>
</section>
<details id="previous-account" hidden><summary>关联已有的 Publy 账户</summary></details>
<form id="binding" hidden autocomplete="off">
<h3><!--bind-title--></h3>
<p><!--bind-detail--></p>
<label for="legacy-key"><!--current-key--></label>
<input id="legacy-key" type="password" required maxlength="512" autocomplete="off" spellcheck="false">
<button id="bind" type="submit"><!--bind-action--></button>
</form>
<p id="generic-reauth"><!--generic-reauth--></p>
<button id="logout" type="button"><!--sign-out--></button>
</section>
<p id="status" role="status" aria-live="polite"></p>
</main>
</body>
</html>
HTML
      hosted? reauthentication? identity-logout)))))

(define hosted-navigation
  #<<HTML
<nav class="portal-nav" aria-label="Publy"><a href="https://publy.jrtx.site/"><svg viewBox="0 0 64 64" width="25" height="25" aria-hidden="true"><rect width="64" height="64" rx="17" fill="#D97757"/><path d="M32 48V18M20 29l12-12 12 12" fill="none" stroke="#fff" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/></svg>Publy</a><span>购买与账户</span></nav>
HTML
  )

(define hosted-entry
  #<<HTML
<section id="signed-out" class="entry" aria-labelledby="entry-heading">
  <div>
    <h1 id="entry-heading">开通 Publy 托管</h1>
    <p>用同一个邮箱购买、续费或重置 API Key。首次验证邮箱会自动创建账户。</p>
    <a class="primary" href="/customer/login">使用邮箱继续 <span aria-hidden="true">→</span></a>
  </div>
  <article class="offer" aria-labelledby="offer-heading">
    <h2 id="offer-heading">Publy Personal</h2>
    <p class="offer-price"><strong>¥29</strong> / 自然月</p>
    <p>支付宝付款，手动续费</p>
    <ul>
      <li>连接 1 个微信公众号</li>
      <li>每月 30 次成功投递</li>
      <li>1 GB 活跃附件空间</li>
    </ul>
    <p class="offer-note">购买前请确认公众号有草稿和素材上传权限。<a href="https://publy.jrtx.site/wechat.html">查看怎么确认</a></p>
  </article>
</section>
HTML
  )

(define generic-entry
  "<header><h1>Customer center</h1><p>Manage your product accounts and access.</p></header><section id=\"signed-out\"><h2>Sign in</h2><p>Use your verified identity to access your accounts.</p><a href=\"/customer/login\">Sign in</a></section>")

(define (render-page html hosted? reauthentication? identity-logout)
  (define reauth-link
    (cond
      [(not reauthentication?) ""]
      [hosted? "<a href=\"/customer/reauthenticate\">重新验证邮箱</a>"]
      [else "Account recovery requires recent authentication. <a href=\"/customer/reauthenticate\">Sign in again</a>."]))
  (define logout-link
    (if (and reauthentication? identity-logout
             (regexp-match? #px"^https://[A-Za-z0-9.:/-]+$" identity-logout))
        (string-append " <a id=\"identity-logout\" href=\"" identity-logout
                       "\" target=\"_blank\" rel=\"noopener noreferrer\">"
                       (if hosted? "退出登录服务" "Sign out of the identity provider")
                       "</a>")
        ""))
  (define replacements
    (list (list "language" "zh-CN" "en")
          (list "title" "Publy · 购买与账户" "Customer center")
          (list "theme" " class=\"publy-portal\"" "")
          (list "navigation" hosted-navigation "")
          (list "entry" hosted-entry generic-entry)
          (list "dashboard-heading" "<h1>我的 Publy</h1>" "")
          (list "bind-title" "关联已有账户" "Link an existing Publy account")
          (list "bind-detail" "输入原 API Key，继续使用已有的账户和权益。" "Enter your current Publy API key to prove ownership. Your existing subscription stays unchanged.")
          (list "current-key" "原 API Key" "Current API key")
          (list "bind-action" "关联账户" "Link account")
          (list "new-key" "新 API Key" "New Publy API key")
          (list "key-detail" "复制并妥善保存新 Key。旧 Key 已失效。" "Save this key securely. Your previous key has stopped working.")
          (list "copy-key" "复制 Key" "Copy key")
          (list "clear-key" "从页面清除" "Clear key from this page")
          (list "sign-out" "退出登录" "Sign out")
          (list "reauthenticate" (string-append reauth-link logout-link) "")
          (list "generic-reauth" "" (string-append reauth-link logout-link))))
  (for/fold ([page html]) ([replacement (in-list replacements)])
    (string-replace page (string-append "<!--" (car replacement) "-->")
                    (if hosted? (cadr replacement) (caddr replacement)))))
