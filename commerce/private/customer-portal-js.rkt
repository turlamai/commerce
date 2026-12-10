#lang racket/base
(provide customer-portal-js)
(require web-server/http)
(define (customer-portal-js)
  (response/full 200 #"OK" (current-seconds) #"text/javascript; charset=utf-8"
    (list (header #"Cache-Control" #"no-store")
          (header #"X-Content-Type-Options" #"nosniff"))
    (list
     (string->bytes/utf-8 #<<JS
"use strict";
const byId = id => document.getElementById(id);
let csrf = null;
let deliveryEnabled = false;
let hostedEnabled = false;
let checkoutAccount = null;
let managedAccount = null;
let busy = false;
const status = message => { byId("status").textContent = message; };
function clearKey() {
  byId("key-value").textContent = "";
  byId("delivered-key").hidden = true;
}
function signedOut() {
  clearKey();
  csrf = null;
  deliveryEnabled = false;
  byId("legacy-key").value = "";
  byId("binding").hidden = true;
  byId("previous-account").hidden = true;
  byId("accounts").replaceChildren();
  managedAccount = null;
  byId("account-key").hidden = true;
  resetCheckout();
  byId("hosted").hidden = true;
  hostedEnabled = false;
  byId("signed-in").hidden = true;
  byId("signed-out").hidden = false;
}
async function api(action, body) {
  const response = await fetch("/v1/customer/" + action, {
    method: "POST", credentials: "same-origin", cache: "no-store",
    redirect: "error", headers: {"Content-Type": "application/json", "X-Commerce-CSRF": csrf},
    body: JSON.stringify(body)
  });
  if (response.status === 401) {
    const message = hostedEnabled ? "请重新登录。" : "Please sign in again.";
    signedOut();
    throw new Error(message);
  }
  if (!response.ok) {
    const result = await response.json().catch(() => null);
    if (result?.error === "reauthentication-required" || result?.error === "fresh-sign-in-required")
      throw new Error(hostedEnabled ? "请重新验证邮箱后继续。" : "Sign in again before linking or recovering an account.");
    throw new Error(hostedEnabled ? "请求未完成，请重试。" : "Request could not be completed.");
  }
  return response.json();
}
async function run(task) {
  if (busy) return;
  busy = true;
  byId("bind").disabled = byId("load").disabled = byId("logout").disabled = byId("enroll").disabled = byId("refresh-hosted").disabled = byId("get-key").disabled = true;
  try { await task(); } catch (error) { status(error instanceof Error ? error.message : "Request failed."); }
  finally { busy = false; byId("bind").disabled = byId("load").disabled = byId("logout").disabled = byId("enroll").disabled = byId("refresh-hosted").disabled = byId("get-key").disabled = false; }
}
function encodeBase64Url(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
async function replaceKey(account) {
  clearKey();
  status(hostedEnabled ? "正在生成新 Key…" : "Requesting a new key…");
  try {
    const keys = await crypto.subtle.generateKey({
      name: "RSA-OAEP", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256"
    }, false, ["encrypt", "decrypt"]);
    const recipient = encodeBase64Url(await crypto.subtle.exportKey("spki", keys.publicKey));
    const result = await api("deliver", { product_id: "publy", account_id: account, recipient });
    if (!/^op_[0-9a-f]{64}$/.test(result.operation_id) || !/^[A-Za-z0-9_-]{342}$/.test(result.ciphertext))
      throw new Error("Invalid key delivery response.");
    const ciphertext = Uint8Array.from(atob(result.ciphertext.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
    const label = new TextEncoder().encode("publy-key-delivery-v1:" + account + ":" + result.operation_id);
    const decoded = await crypto.subtle.decrypt({ name: "RSA-OAEP", label }, keys.privateKey, ciphertext);
    const key = new TextDecoder("utf-8", { fatal: true }).decode(decoded);
    if (!/^publy_[a-zA-Z0-9_-]{20,100}$/.test(key)) throw new Error("Invalid product key.");
    byId("key-value").textContent = key;
    byId("delivered-key").hidden = false;
    status(hostedEnabled ? "新 API Key 已生成。" : "New API key ready.");
  } catch {
    status(hostedEnabled ? "未能显示新 Key。请重新验证邮箱后再试。" : "Key delivery did not complete. Sign in again and request another key.");
  }
}
byId("hide-key").addEventListener("click", clearKey);
byId("copy-key").addEventListener("click", async () => {
  const value = byId("key-value").textContent;
  if (!value) return;
  try { await navigator.clipboard.writeText(value); status("Key 已复制。"); }
  catch { status("请手动复制页面上的 Key。"); }
});
function resetCheckout() {
  checkoutAccount = null;
  byId("hosted-state").textContent = "";
  byId("checkout-link").hidden = byId("checkout-qr").hidden = byId("refresh-hosted").hidden = byId("setup-link").hidden = true;
  byId("checkout-link").removeAttribute("href");
  byId("setup-link").removeAttribute("href");
  byId("first-draft").hidden = true;
  byId("account-key").hidden = !managedAccount || !deliveryEnabled;
  byId("account-key-heading").textContent = "API Key";
  byId("account-key-default").hidden = false;
  byId("account-key-onboarding").hidden = true;
  byId("checkout-qr").removeAttribute("src");
}
async function showCheckout(account) {
  if (checkoutAccount && checkoutAccount !== account) clearKey();
  resetCheckout();
  checkoutAccount = account;
  byId("hosted-state").textContent = "正在核对权益…";
  let result;
  try { result = await api("hosted-status", { account_id: account }); }
  catch (error) {
    if (checkoutAccount) {
      byId("hosted-state").textContent = "暂时无法核对权益，请刷新重试。";
      byId("refresh-hosted").hidden = false;
    }
    throw error;
  }
  byId("refresh-hosted").hidden = false;
  byId("refresh-hosted").textContent = "刷新权益";
  if (result.status === "active") {
    const expires = new Date(result.validUntil);
    const display = Number.isNaN(expires.getTime()) ? result.validUntil :
      new Intl.DateTimeFormat("zh-CN", { dateStyle: "medium", timeStyle: "short", timeZone: "Asia/Shanghai" }).format(expires);
    byId("hosted-state").textContent = "托管已生效，有效期至 " + display + "。按下面三步投递第一篇草稿。";
    byId("first-draft").hidden = false;
    byId("account-key").hidden = !deliveryEnabled;
    byId("account-key-heading").textContent = "1. 准备 Publy Key";
    byId("account-key-default").hidden = true;
    byId("account-key-onboarding").hidden = false;
    if (result.setupUrl?.startsWith("https://")) {
      byId("setup-link").href = result.setupUrl;
      byId("setup-link").hidden = false;
    }
    return;
  }
  const link = result.purchaseUrl;
  const hasPaymentLink = typeof link === "string" &&
    (link.startsWith("https://") || link.startsWith("alipays://platformapi/startapp?"));
  const hasPaymentQr = /^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(result.qrDataUrl);
  if (!hasPaymentLink && !hasPaymentQr) {
    byId("hosted-state").textContent = "当前暂未开放购买。";
    return;
  }
  const mobile = navigator.userAgentData?.mobile ||
    /Android|iPhone|iPad|iPod/.test(navigator.userAgent) ||
    (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
  if (mobile && hasPaymentLink) {
    byId("hosted-state").textContent = "在支付宝付款后，返回这里刷新权益。";
    byId("checkout-link").href = link;
    byId("checkout-link").hidden = false;
  } else if (hasPaymentQr) {
    byId("hosted-state").textContent = "请用手机支付宝「扫一扫」扫描二维码。付款后回来刷新权益。";
    byId("checkout-qr").src = result.qrDataUrl;
    byId("checkout-qr").hidden = false;
  } else {
    byId("hosted-state").textContent = "暂时无法显示付款二维码。请重试，或用手机打开此页面付款。";
    byId("refresh-hosted").textContent = "重新加载付款方式";
    return;
  }
  byId("refresh-hosted").textContent = "已完成付款，刷新权益";
}
byId("enroll").addEventListener("click", () => run(async () => {
  const result = await api("enroll", {});
  if (!Array.isArray(result.accounts) || result.accounts.length === 0)
    throw new Error("无法开通账户，请重试。");
  await loadAccounts();
}));
function requestKey(account) {
  if (busy || (hostedEnabled && !window.confirm("如果已有 API Key，生成新 Key 后原 Key 会立即失效。继续？"))) return;
  run(() => replaceKey(account));
}
byId("get-key").addEventListener("click", () => {
  const account = byId("first-draft").hidden ? managedAccount : checkoutAccount;
  if (account) requestKey(account);
});
byId("refresh-hosted").addEventListener("click", () => {
  if (checkoutAccount) run(() => showCheckout(checkoutAccount));
});
window.addEventListener("pagehide", clearKey);
async function loadAccounts() {
  const result = await api("accounts", {product_id: byId("product").value});
  if (!Array.isArray(result.accounts) || !result.accounts.every(v => typeof v === "string"))
    throw new Error("Unexpected account response.");
  byId("enroll").hidden = result.accounts.length !== 0;
  const list = byId("accounts");
  list.replaceChildren();
  managedAccount = hostedEnabled && result.accounts.length === 1 ? result.accounts[0] : null;
  byId("account-key").hidden = !managedAccount || !deliveryEnabled;
  if (!managedAccount) resetCheckout();
  for (const account of managedAccount ? [] : result.accounts) {
    const item = document.createElement("li");
    item.textContent = hostedEnabled ? (result.accounts.length === 1 ? "我的 Publy 账户" : "Publy · " + account.slice(-8)) : account;
    if (hostedEnabled) {
      const purchase = document.createElement("button");
      purchase.type = "button";
      purchase.textContent = "查看权益或购买";
      purchase.addEventListener("click", () => run(() => showCheckout(account)));
      item.append(" ", purchase);
    }
    if (deliveryEnabled) {
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = hostedEnabled ? "重置 API Key" : "Replace API key";
      button.addEventListener("click", () => requestKey(account));
      item.append(" ", button);
    }
    list.append(item);
  }
  status(hostedEnabled ? "" : (result.accounts.length ? "Accounts loaded." : "No linked accounts."));
  if (managedAccount) await showCheckout(managedAccount);
}
byId("binding").addEventListener("submit", event => {
  event.preventDefault();
  if (busy || !csrf || byId("binding").hidden) return;
  const credential = byId("legacy-key").value;
  byId("legacy-key").value = "";
  run(async () => {
    const result = await api("bind", {product_id: "publy", credential});
    if (result.status !== "bound") throw new Error("Account could not be linked.");
    await loadAccounts();
    status(hostedEnabled ? "已关联原账户。" : "Account linked.");
  });
});
byId("load").addEventListener("click", () => run(loadAccounts));
byId("logout").addEventListener("click", () => run(async () => {
  await api("logout", {});
  const message = hostedEnabled ? "已退出登录。" : "Signed out.";
  signedOut();
  status(message);
}));
// Bootstrap is a same-origin, non-cacheable endpoint. No credentials are
// stored in browser storage or URLs.
run(async () => {
  const response = await fetch("/v1/customer/session", {
    method: "POST", credentials: "same-origin", cache: "no-store", redirect: "error",
    headers: {"Content-Type": "application/json"}, body: "{}"
  });
  if (response.status === 401) { signedOut(); return; }
  if (!response.ok) throw new Error("Sign-in service unavailable.");
  const session = await response.json();
  if (typeof session.csrf_token !== "string" || !/^csrf_[0-9a-f]{64}$/.test(session.csrf_token))
    throw new Error("Invalid session response.");
  csrf = session.csrf_token;
  deliveryEnabled = session.delivery_enabled === true;
  hostedEnabled = session.hosted_enabled === true;
  byId("hosted").hidden = !hostedEnabled;
  byId("signed-out").hidden = true;
  byId("signed-in").hidden = false;
  byId("account-controls").hidden = hostedEnabled;
  const binding = byId("binding");
  const previous = byId("previous-account");
  if (hostedEnabled) previous.append(binding);
  previous.hidden = !hostedEnabled || session.binding_enabled !== true;
  binding.hidden = session.binding_enabled !== true;
  await loadAccounts();
});
JS
))))
