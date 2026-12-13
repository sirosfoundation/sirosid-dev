"""The TS12 demo: the fake bank and fake merchant web frontends.

The bank (siros-issuer) and the merchant (siros-verifier-ts12) are API/flow
services; this app gives them a realistic user-facing web surface for the
TS12 (SCA payment card) round:

  * /            - a landing page linking the two flows.
  * /bank        - "SIROS Bank": sign in (demo), then issue the SCA payment
                   card. On issue it mints the credential offer through the
                   issuer's proven /api/v1/issuance/sessions API (the same
                   call scripts/ts12_card_offer.py makes) and renders the
                   offer as a QR the Pixel wallet scans plus an
                   openid-credential-offer:// deeplink.
  * /shop        - "SIROS Store": a checkout with an amount; "Pay with SCA
                   card" hands off to the verifier's own presentation-
                   initiation UI (QR + completion), like a real
                   payment-verification redirect.

The bank's signing key (the SCA issuer's EC private key, the deployment's
PKI) arrives as a secret; it is used only to sign the issuance client
assertion and is never logged or returned.
"""

import base64
import json
import os
import secrets
import time
import uuid
from functools import wraps

import qrcode
import qrcode.image.svg
import requests
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import load_pem_private_key
from flask import (
    Flask,
    abort,
    jsonify,
    redirect,
    render_template,
    request,
    session,
    url_for,
)

app = Flask(__name__)
# The demo login session cookie. Random per boot unless pinned; a demo, not
# a production session store.
app.secret_key = os.environ.get("DEMO_SECRET_KEY") or secrets.token_hex(32)

ISSUER_BASE = os.environ.get("ISSUER_BASE", "https://sirosid-gdc-siros-issuer.fly.dev").rstrip("/")
VERIFIER_BASE = os.environ.get("VERIFIER_BASE", "https://sirosid-gdc-siros-verifier-ts12.fly.dev").rstrip("/")
CARD_VCT = os.environ.get("CARD_VCT", f"{ISSUER_BASE}/credentials/sca/card/1.0")
NETWORK = os.environ.get("CARD_NETWORK", "mastercard")
# The SCA issuer's EC private key (PEM), the deployment PKI's sca_issuer key.
SCA_ISSUER_KEY_PEM = os.environ.get("SCA_ISSUER_KEY_PEM", "")


def _b64u(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _client_assertion() -> str:
    """The bank's ES256 client assertion for the issuance-session API -
    exactly the shape scripts/ts12_card_offer.py signs: iss/sub/aud = the
    issuer URL, a 5-minute window, the SCA issuer's JWK in the header."""
    if not SCA_ISSUER_KEY_PEM:
        abort(500, "the bank's signing key is not configured (SCA_ISSUER_KEY_PEM)")
    key = load_pem_private_key(SCA_ISSUER_KEY_PEM.encode(), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey):
        abort(500, "the bank's signing key is not an EC key")
    pub = key.public_key().public_numbers()
    jwk = {
        "kty": "EC",
        "crv": "P-256",
        "x": _b64u(pub.x.to_bytes(32, "big")),
        "y": _b64u(pub.y.to_bytes(32, "big")),
    }
    now = int(time.time())
    claims = {"iss": ISSUER_BASE, "sub": ISSUER_BASE, "aud": ISSUER_BASE, "iat": now, "exp": now + 300}
    header = {"alg": "ES256", "typ": "JWT", "jwk": jwk}
    signing_input = (
        _b64u(json.dumps(header, separators=(",", ":")).encode())
        + "."
        + _b64u(json.dumps(claims, separators=(",", ":")).encode())
    )
    sig = key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    rlen = sig[3]
    r = int.from_bytes(sig[4:4 + rlen], "big")
    s = int.from_bytes(sig[4 + rlen + 2:4 + rlen + 2 + sig[4 + rlen + 1]], "big")
    return signing_input + "." + _b64u(r.to_bytes(32, "big") + s.to_bytes(32, "big"))


def _mint_offer() -> dict:
    """Create the SCA-card issuance session through the issuer's API and
    return its offer payload (offer_uri, wallet_redirect, expires_at_unix)."""
    serial = secrets.token_hex(2)
    body = {
        "credential": CARD_VCT,
        "subject": {
            "credential_id": f"urn:uuid:{time.strftime('%Y%m%d')}-{serial}-card",
            "network": NETWORK,
            "card_id": f"tok_demo_{serial}_dpc",
            "attestation_legal_category": "non-qualified-EAA",
        },
    }
    resp = requests.post(
        f"{ISSUER_BASE}/api/v1/issuance/sessions",
        data=json.dumps(body).encode(),
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + _client_assertion(),
        },
        timeout=30,
    )
    if resp.status_code not in (200, 201):
        abort(502, f"the bank's issuance service refused: HTTP {resp.status_code} {resp.text[:200]}")
    return resp.json()


def _qr_svg(data: str) -> str:
    """A compact QR as inline SVG (no external image or JS dependency)."""
    img = qrcode.make(data, image_factory=qrcode.image.svg.SvgPathImage, box_size=8, border=2)
    return img.to_string().decode()


def login_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if not session.get("bank_user"):
            return redirect(url_for("bank_login", next=request.path))
        return view(*args, **kwargs)

    return wrapped


# --- landing -----------------------------------------------------------------


@app.get("/")
def index():
    return render_template("index.html", issuer=ISSUER_BASE, verifier=VERIFIER_BASE)


# --- the fake bank -----------------------------------------------------------


@app.route("/bank/login", methods=["GET", "POST"])
def bank_login():
    if request.method == "POST":
        # Demo-only sign-in: any non-empty credentials, clearly marked.
        user = request.form.get("username", "").strip()
        if user:
            session["bank_user"] = user
            return redirect(request.args.get("next") or url_for("bank"))
    return render_template("bank_login.html")


@app.get("/bank/logout")
def bank_logout():
    session.pop("bank_user", None)
    return redirect(url_for("index"))


@app.get("/bank")
@login_required
def bank():
    return render_template("bank.html", user=session["bank_user"], network=NETWORK)


@app.post("/bank/issue")
@login_required
def bank_issue():
    offer = _mint_offer()
    expires = int(offer.get("expires_at_unix", time.time() + 300))
    return jsonify(
        {
            "offer_uri": offer["offer_uri"],
            "wallet_redirect": offer["wallet_redirect"],
            "qr_svg": _qr_svg(offer["wallet_redirect"]),
            "expires_in_seconds": max(0, expires - int(time.time())),
        }
    )


# --- the fake merchant -------------------------------------------------------


@app.get("/shop")
def shop():
    # The amount is illustrative for the demo checkout; the verifier's own
    # presentation UI carries the actual TS12 transaction-data request.
    return render_template("shop.html", verifier=VERIFIER_BASE)


@app.get("/healthz")
def healthz():
    return "ok"


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")), debug=False)
