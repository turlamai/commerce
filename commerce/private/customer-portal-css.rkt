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
.publy-portal {
  --page: #f8f6f1;
  --card: #fffcf8;
  --ink: #28211c;
  --muted: #61574e;
  --line: #e1d8cd;
  --accent: #963d26;
  --on-accent: #fff;
  --focus: #963d26;
  background: var(--page);
  color: var(--ink);
}
.publy-portal .portal-nav { max-width: 1064px; margin: 0 auto; padding: 16px 24px; min-height: 68px; display: flex; justify-content: space-between; align-items: center; gap: 16px; border-bottom: 1px solid var(--line); }
.publy-portal .portal-nav a { color: var(--ink); font-size: 1.25rem; font-weight: 700; text-decoration: none; display: inline-flex; align-items: center; gap: 10px; }
.publy-portal .portal-nav span { color: var(--muted); font-size: .875rem; }
.publy-portal main { max-width: 1064px; padding: clamp(24px, 5vw, 60px) 24px; }
.publy-portal .entry { display: grid; grid-template-columns: 1.12fr 1fr; gap: clamp(24px, 7vw, 84px); align-items: center; border: 0; padding: clamp(20px, 4vw, 40px) 0; }
.publy-portal h1 { font-size: clamp(2rem, 5vw, 3.5rem); font-weight: 700; letter-spacing: -.02em; line-height: 1.14; }
.publy-portal h2 { font-size: 1.25rem; margin: 0; }
.publy-portal h3 { font-size: 1rem; }
.publy-portal p { color: var(--muted); }
.publy-portal .entry > div p { max-width: 36ch; margin: 16px 0 24px; }
.publy-portal .offer, .publy-portal #hosted, .publy-portal #first-draft, .publy-portal #account-key, .publy-portal #delivered-key, .publy-portal #previous-account { border: 1px solid var(--line); border-radius: 14px; padding: clamp(18px, 3vw, 28px); background: var(--card); }
.publy-portal .offer { padding: clamp(20px, 4vw, 32px); }
.publy-portal .offer p { margin: 6px 0; }
.publy-portal .offer .offer-note { margin: 12px 0 0; font-size: .83rem; }
.publy-portal .offer-price strong, .publy-portal .plan-heading strong { font-variant-numeric: tabular-nums; color: var(--ink); }
.publy-portal .offer-price strong { font-size: 2.55rem; font-weight: 700; }
.publy-portal .offer ul { list-style: none; padding: 12px 0 0; margin: 16px 0 0; border-top: 1px solid var(--line); }
.publy-portal .offer li { margin: 6px 0; }
.publy-portal .offer li::before { content: "✓"; color: var(--accent); margin-inline-end: 10px; }
.publy-portal a { color: var(--accent); }
.publy-portal :is(button,.primary,#checkout-link,#setup-link) { min-height: 44px; padding: 9px 14px; border-radius: 8px; font-weight: 600; }
.publy-portal :is(.primary,#checkout-link,#setup-link) { display: inline-flex; align-items: center; gap: 10px; text-decoration: none; }
.publy-portal button { background: var(--card); color: var(--ink); border: 1px solid var(--line); }
.publy-portal :is(.primary,#enroll,#checkout-link,#get-key,#copy-key) { background: var(--accent); border-color: var(--accent); color: var(--on-accent); }
.publy-portal :is(a,button,summary):focus-visible { outline-color: var(--focus); }
.publy-portal #signed-in { border: 0; padding: 0; max-width: 720px; margin-inline: auto; }
.publy-portal #signed-in > h1 { font-size: clamp(1.75rem, 4vw, 2.5rem); margin-bottom: 24px; }
.publy-portal .plan-heading { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 8px 20px; }
.publy-portal .plan-heading p { margin: 0; }
.publy-portal #hosted-state { margin: 12px 0; }
.publy-portal #hosted-state:empty, .publy-portal #generic-reauth:empty, .publy-portal #accounts:empty { display: none; }
.publy-portal #reauth-info { margin: 14px 0 0; font-size: .9rem; }
.publy-portal .onboarding-links { display: flex; flex-wrap: wrap; align-items: center; gap: 4px 14px; }
.publy-portal #setup-link { background: var(--accent); color: var(--on-accent); }
.publy-portal .onboarding-paths { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 20px; margin: 12px 0 18px; }
.publy-portal .onboarding-paths h3, .publy-portal .onboarding-paths p { margin: 0 0 8px; }
.publy-portal .onboarding-paths code { overflow-wrap: anywhere; }
@media (max-width: 560px) {
  .publy-portal .onboarding-paths { grid-template-columns: 1fr; }
}
.publy-portal #identity-logout { margin-inline-start: 12px; }
.publy-portal #key-value { padding: 12px; border: 1px solid var(--line); border-radius: 8px; }
.publy-portal #status { max-width: 720px; margin-inline: auto; }
@media (prefers-color-scheme: dark) {
  .publy-portal { --page: #221c18; --card: #2d241e; --ink: #fff2e7; --muted: #d2c1b2; --line: #59483c; --accent: #f3aa8e; --on-accent: #321b12; --focus: #f3aa8e; }
}
@media (max-width: 720px) {
  .publy-portal .entry { grid-template-columns: 1fr; padding-top: 12px; }
}

CSS
))))
