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
let busy = false;
const status = message => { byId("status").textContent = message; };
function signedOut() {
  csrf = null;
  byId("legacy-key").value = "";
  byId("binding").hidden = true;
  byId("accounts").replaceChildren();
  byId("signed-in").hidden = true;
  byId("signed-out").hidden = false;
}
async function api(action, body) {
  const response = await fetch("/v1/customer/" + action, {
    method: "POST", credentials: "same-origin", cache: "no-store",
    redirect: "error", headers: {"Content-Type": "application/json", "X-Commerce-CSRF": csrf},
    body: JSON.stringify(body)
  });
  if (response.status === 401) { signedOut(); throw new Error("Please sign in again."); }
  if (!response.ok) {
    const result = await response.json().catch(() => null);
    if (result?.error === "reauthentication-required") throw new Error("Sign in again before linking or recovering an account.");
    throw new Error("Request could not be completed.");
  }
  return response.json();
}
async function run(task) {
  if (busy) return;
  busy = true;
  byId("bind").disabled = byId("load").disabled = byId("logout").disabled = true;
  try { await task(); } catch (error) { status(error instanceof Error ? error.message : "Request failed."); }
  finally { busy = false; byId("bind").disabled = byId("load").disabled = byId("logout").disabled = false; }
}
async function loadAccounts() {
  const result = await api("accounts", {product_id: byId("product").value});
  if (!Array.isArray(result.accounts) || !result.accounts.every(v => typeof v === "string"))
    throw new Error("Unexpected account response.");
  const list = byId("accounts");
  list.replaceChildren();
  for (const account of result.accounts) {
    const item = document.createElement("li");
    item.textContent = account;
    list.append(item);
  }
  status(result.accounts.length ? "Accounts loaded." : "No linked accounts.");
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
    status("Account linked.");
  });
});
byId("load").addEventListener("click", () => run(loadAccounts));
byId("logout").addEventListener("click", () => run(async () => {
  await api("logout", {});
  signedOut();
  status("Signed out.");
}));
// Bootstrap is a same-origin, non-cacheable endpoint. No credentials are
// stored in browser storage or URLs. Recovery stays disabled until a secure
// product handoff is available.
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
  byId("signed-out").hidden = true;
  byId("signed-in").hidden = false;
  byId("binding").hidden = session.binding_enabled !== true;
  await loadAccounts();
});
JS
))))
