// The TS12 demo server — the fake bank and the fake merchant.
//
// The realeyes demo-web's shape (server.mjs there): one node server, the
// pages, the APIs that drive the environment's issuer and verifier, the
// keys as mounted secrets. Two demo actors, two pages:
//
//   /bank  — the fake bank ("Sirobank"): the customer adds their payment
//            card to the Pixel wallet. The server mints the pre-authorized
//            offer on the siros-issuer-core instance (the session API, the
//            bearer assertion signed with the instance's Document Signer
//            key — the PDP-permitted identity) and renders the QR.
//
//   /shop  — the fake merchant ("Siro Web Shop"): a one-item cart whose
//            total matches the verifier's standing §4.3.1 payment entry.
//            The "Pay with your wallet" button arms the TS12 verifier's
//            SCA preset, the page renders the request QR, then polls the
//            verifier's status until the payment is authorized.
//
// Env: DEMO_BIND, DEMO_PUBLIC_URL, ISSUER_URL, VERIFIER_URL; the bank key
// as a mounted file (BANK_KEY_PATH, the PKI PEM the deploy converts).

import { createPrivateKey } from "node:crypto";
import { readFileSync } from "node:fs";
import http from "node:http";
import { URL } from "node:url";
import QRCode from "qrcode";

const bindPort = Number(process.env.DEMO_BIND?.split(":")[1] || 3000);
const bindHost = process.env.DEMO_BIND?.split(":")[0] || "0.0.0.0";
const issuerUrl = (process.env.ISSUER_URL || "https://sirosid-gdc-siros-issuer.fly.dev").replace(/\/+$/, "");
const verifierUrl = (process.env.VERIFIER_URL || "https://sirosid-gdc-siros-verifier-ts12.fly.dev").replace(/\/+$/, "");
const bankKeyPath = process.env.BANK_KEY_PATH || "/etc/ts12-demo/bank-signing.pem";

// The §4.3.1 payment the verifier serves — the shop's cart mirrors it so
// what the wallet displays matches what the page shows.
const PAYMENT = { payee: "Siro Web Shop", amount: 100.25, currency: "EUR" };
const CARD_VCT = "https://sirosid-gdc-siros-issuer.fly.dev/credentials/sca/card/1.0";

function b64u(buf) { return Buffer.from(buf).toString("base64url"); }

// The bank's key: the env secret first (fly mounts multi-line secrets as
// env vars), the file second (the --file-secret shape when it works).
function bankKeyPem() {
  const env = process.env.bankKey || process.env.BANK_KEY || "";
  if (env) return env.replace(/\\n/g, "\n");
  return readFileSync(bankKeyPath, "utf8");
}

// The bank's bearer assertion: the RFC 7523 client-assertion JWT signed
// with the instance's Document Signer key (the PDP's issue whitelist
// names the issuer's own URL — the proven form). Same mechanics as
// sirosid-dev's scripts/ts12_card_offer.py.
async function bankAssertion() {
  const pem = bankKeyPem();
  const jwk = createPrivateKey(pem).export({ format: "jwk" });
  const pub = { kty: jwk.kty, crv: jwk.crv, x: jwk.x, y: jwk.y };
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: "ES256", typ: "JWT", jwk: pub };
  const claims = { iss: issuerUrl, sub: issuerUrl, aud: issuerUrl, iat: now, exp: now + 300 };
  const signingInput = `${b64u(JSON.stringify(header))}.${b64u(JSON.stringify(claims))}`;
  // ieee-p1363: the raw r||s the compact JWS wants, no DER unwrapping
  const { sign } = await import("node:crypto");
  const raw = sign("sha256", Buffer.from(signingInput), { key: pem, dsaEncoding: "ieee-p1363" });
  return `${signingInput}.${b64u(raw)}`;
}

async function postJson(url, body, headers = {}) {
  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
  const json = await response.json().catch(() => ({}));
  if (!response.ok) {
    throw Object.assign(new Error(json.message || `HTTP ${response.status}`), { status: response.status, json });
  }
  return json;
}

async function getJson(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  return response.json();
}

// ── The bank: mint the card offer ─────────────────────────────────────────
async function bankOffer() {
  const serial = Math.floor(Math.random() * 0xffff);
  const body = {
    credential: CARD_VCT,
    subject: {
      credential_id: `urn:uuid:demo-${Date.now().toString(16)}-${serial.toString(16)}-card`,
      network: "mastercard",
      card_id: `tok_demo_${serial.toString(16).padStart(4, "0")}_dpc`,
      attestation_legal_category: "non-qualified-EAA",
    },
  };
  const session = await postJson(`${issuerUrl}/api/v1/issuance/sessions`, body,
    { Authorization: `Bearer ${await bankAssertion()}` });
  const qr = await QRCode.toString(session.wallet_redirect, { type: "svg", margin: 1 });
  return {
    offer_uri: session.offer_uri,
    wallet_redirect: session.wallet_redirect,
    expires_at_unix: session.expires_at_unix,
    qr_svg: qr,
  };
}

// ── The merchant: arm the payment request, poll the status ────────────────
// armId -> { authorization_request, status_uri, cookie, expires_at }.
// The verifier's /vp/status is keyed to the __Host-SIROS_VERIFIER_STATE
// cookie the arm's POST /ui/start/qr sets — the status fetch must send it
// back (the review's blocker: without it the verifier answers 401 and the
// poll never completes).
const arms = new Map();

async function shopArm() {
  const response = await fetch(`${verifierUrl}/ui/start/qr`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ preset: "ts12_sca_payment" }),
  });
  const armed = await response.json();
  const cookie = (response.headers.get("set-cookie") || "")
    .split(/,(?=[^;]+=)/).map(c => c.split(";")[0]).join("; ");
  const armId = Math.random().toString(36).slice(2, 12);
  // Evict after the arm's TTL (the verifier's request_ttl_secs, 300) plus
  // slack — arms grow without bound otherwise (the review's smaller note).
  arms.set(armId, { ...armed, cookie, expires_at: Date.now() + 3600e3 });
  for (const [id, arm] of arms) if (arm.expires_at < Date.now()) arms.delete(id);
  const qr = await QRCode.toString(armed.authorization_request, { type: "svg", margin: 1 });
  return { arm_id: armId, authorization_request: armed.authorization_request, qr_svg: qr };
}

async function shopStatus(armId) {
  const armed = arms.get(armId);
  if (!armed) throw Object.assign(new Error("no such arm"), { status: 404 });
  const response = await fetch(armed.status_uri,
    armed.cookie ? { headers: { Cookie: armed.cookie } } : {});
  const status = await response.json().catch(() => ({}));
  return { state: status.state || status.status || "pending", ...status };
}

// ── The pages ──────────────────────────────────────────────────────────────
const PAGE = (title, css, body) => `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${title}</title><style>${css}</style></head><body>${body}</body></html>`;

const bankPage = PAGE("Sirobank — add your card", `
  :root{font-family:'Helvetica Neue',Arial,system-ui,sans-serif;background:#0f2027;background:linear-gradient(135deg,#0f2027,#203a43,#2c5364);color:#fff}
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center}
  .card{background:rgba(255,255,255,.08);backdrop-filter:blur(12px);border-radius:24px;padding:48px;max-width:420px;text-align:center}
  h1{font-size:1.6rem;margin:0 0 4px}.sub{opacity:.75;margin:0 0 28px;font-size:.95rem}
  .cardart{background:linear-gradient(135deg,#1a2980,#26d0ce);border-radius:16px;padding:28px 24px;text-align:left;margin:0 0 28px;font-size:1.3rem;font-weight:600;letter-spacing:.5px;box-shadow:0 12px 32px rgba(0,0,0,.35)}
  .cardart small{display:block;font-weight:400;opacity:.8;font-size:.8rem;margin-top:10px}
  button{background:#26d0ce;color:#04202a;border:none;border-radius:12px;padding:14px 32px;font-size:1.05rem;font-weight:600;cursor:pointer;width:100%}
  button:disabled{opacity:.5;cursor:wait}
  #qr{margin-top:28px}#qr svg{width:240px;height:240px;border-radius:12px;background:#fff;padding:8px}
  .hint{font-size:.85rem;opacity:.7;margin-top:12px}
  .err{color:#ff8f8f;font-size:.9rem;margin-top:12px;min-height:1em}
`, `
  <div class="card">
    <h1>Sirobank</h1><p class="sub">Your bank, in your wallet.</p>
    <div class="cardart">Sirobank Debit&bull;&bull;&bull;&bull; demo<small>Mastercard &middot; the demo card</small></div>
    <button id="add">Add your card to your wallet</button>
    <div id="qr"></div><div class="err" id="err"></div>
    <p class="hint">Scan the QR with the SIROS wallet on the Pixel.</p>
  </div>
  <script>
    const btn = document.getElementById('add'), qr = document.getElementById('qr'), err = document.getElementById('err');
    btn.onclick = async () => {
      btn.disabled = true; err.textContent = '';
      try {
        const r = await fetch('/api/bank/offer', {method:'POST'});
        const j = await r.json();
        if (!r.ok) throw new Error(j.message || 'the bank refused');
        qr.innerHTML = j.qr_svg;
        const mins = Math.max(1, Math.round((j.expires_at_unix * 1000 - Date.now()) / 60000));
        err.style.color = '#9fe8e6'; err.textContent = 'The offer is live for ~' + mins + ' minutes.';
      } catch (e) { err.textContent = e.message; btn.disabled = false; }
    };
  </script>`);

const shopPage = PAGE("Siro Web Shop — checkout", `
  :root{font-family:'Helvetica Neue',Arial,system-ui,sans-serif;background:#f6f7f9;color:#172033}
  body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center}
  .checkout{background:#fff;border-radius:20px;padding:40px;max-width:400px;width:90%;box-shadow:0 8px 30px rgba(0,0,0,.08)}
  h1{font-size:1.4rem;margin:0 0 20px}
  .item{display:flex;justify-content:space-between;padding:12px 0;border-bottom:1px solid #eef0f3;font-size:.95rem}
  .total{display:flex;justify-content:space-between;padding:16px 0;font-size:1.1rem;font-weight:700}
  button{background:#172033;color:#fff;border:none;border-radius:12px;padding:14px 32px;font-size:1.05rem;font-weight:600;cursor:pointer;width:100%;margin-top:8px}
  button:disabled{opacity:.5;cursor:wait}
  #qr{margin-top:24px;text-align:center}#qr svg{width:240px;height:240px;border-radius:12px;padding:8px}
  .hint{font-size:.85rem;opacity:.7;margin-top:10px;text-align:center}
  .err{color:#c33;font-size:.9rem;margin-top:10px;min-height:1em;text-align:center}
  .done{display:none;margin-top:20px;padding:18px;border-radius:12px;background:#e8f7ee;color:#12603a;font-weight:700;text-align:center}
  .done.show{display:block}
`, `
  <div class="checkout">
    <h1>Siro Web Shop</h1>
    <div class="item"><span>SIROS hoodie</span><span>&euro;100.25</span></div>
    <div class="item"><span>Shipping</span><span>Free</span></div>
    <div class="total"><span>Total</span><span>&euro;100.25</span></div>
    <button id="pay">Pay with your wallet</button>
    <div id="qr"></div><div class="err" id="err"></div>
    <div class="done" id="done">&#10003; Payment authorized &mdash; thank you!</div>
    <p class="hint">Scan with the SIROS wallet, confirm the payment, enter your PIN.</p>
  </div>
  <script>
    const btn = document.getElementById('pay'), qr = document.getElementById('qr'),
          err = document.getElementById('err'), done = document.getElementById('done');
    let timer = null;
    btn.onclick = async () => {
      btn.disabled = true; err.textContent = '';
      try {
        const r = await fetch('/api/shop/arm', {method:'POST'});
        const j = await r.json();
        if (!r.ok) throw new Error(j.message || 'the shop could not arm the payment');
        qr.innerHTML = j.qr_svg;
        timer = setInterval(async () => {
          try {
            const s = await fetch('/api/shop/status?arm=' + encodeURIComponent(j.arm_id));
            const st = await s.json();
            if (st.state === 'done' || st.state === 'authorized' || st.state === 'complete') {
              clearInterval(timer); qr.innerHTML = ''; done.classList.add('show');
            }
          } catch (e) { /* the poll retries */ }
        }, 2000);
      } catch (e) { err.textContent = e.message; btn.disabled = false; }
    };
  </script>`);

// ── The server ─────────────────────────────────────────────────────────────
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  const send = (status, body, type = "application/json") => {
    res.writeHead(status, { "Content-Type": type });
    res.end(typeof body === "string" ? body : JSON.stringify(body));
  };
  try {
    if (req.method === "GET" && url.pathname === "/healthz") return send(200, { status: "ok" });
    if (req.method === "GET" && url.pathname === "/bank") return send(200, bankPage, "text/html");
    if (req.method === "GET" && (url.pathname === "/shop" || url.pathname === "/")) {
      return send(200, shopPage, "text/html");
    }
    if (req.method === "POST" && url.pathname === "/api/bank/offer") {
      const offer = await bankOffer();
      return send(200, offer);
    }
    if (req.method === "POST" && url.pathname === "/api/shop/arm") {
      return send(200, await shopArm());
    }
    if (req.method === "GET" && url.pathname === "/api/shop/status") {
      return send(200, await shopStatus(url.searchParams.get("arm") || ""));
    }
    send(404, { message: "no such page" });
  } catch (e) {
    send(e.status || 500, { message: e.message });
  }
});

server.listen(bindPort, bindHost, () => {
  console.log(`the TS12 demo: bank at /bank, shop at /shop (issuer ${issuerUrl}, verifier ${verifierUrl})`);
});
