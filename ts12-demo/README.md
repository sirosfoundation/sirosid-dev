# TS12 demo — the fake bank + fake merchant web frontends

The TS12 (SCA payment card) round needs a **realistic user flow**, not a
terminal QR. This small Flask app is the web surface for the two deployed
services:

- **SIROS Bank** (`/bank`) — sign in (demo), then *Issue my SCA card*. The app
  mints the credential offer through the issuer's proven
  `/api/v1/issuance/sessions` API (the same call `scripts/ts12_card_offer.py`
  makes) and renders it as a QR the Pixel wallet scans, plus an
  `openid-credential-offer://` deeplink and a live expiry countdown.
- **SIROS Store** (`/shop`) — a checkout with an amount. *Pay with SCA card*
  hands off to the verifier's own presentation-initiation UI (QR + completion),
  like a real payment-verification redirect.

The issuer (`siros-issuer-core`) and verifier (`siros-verifier-core`) stay
API/flow services; this app is only their user-facing frontend. It holds no
state beyond the demo login cookie.

## Configuration (environment / Fly secrets)

| Var | Meaning |
| --- | --- |
| `ISSUER_BASE` | the fake bank's API base (default the gdc siros-issuer) |
| `VERIFIER_BASE` | the merchant's presentation-UI base (default the gdc ts12 verifier) |
| `SCA_ISSUER_KEY_PEM` | the SCA issuer's EC private key (PEM) — signs the issuance client assertion; never logged or returned |
| `CARD_NETWORK` | the card network label (default `mastercard`) |
| `CARD_VCT` | the credential VCT (default `<ISSUER_BASE>/credentials/sca/card/1.0`) |
| `DEMO_SECRET_KEY` | optional pin for the demo login cookie (random per boot otherwise) |

## Run locally

```sh
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
SCA_ISSUER_KEY_PEM="$(cat ../fixtures/rendered/fly-gdc/vc-pki/sca_issuer_ec_private.pem)" \
  .venv/bin/python app.py
# open http://localhost:8080
```

## Deploy (Fly)

```sh
fly apps create sirosid-gdc-ts12-demo -o sirosfoundation --network sirosid-gdc
fly secrets set -a sirosid-gdc-ts12-demo \
  SCA_ISSUER_KEY_PEM="$(cat fixtures/rendered/fly-gdc/vc-pki/sca_issuer_ec_private.pem)" \
  ISSUER_BASE=https://sirosid-gdc-siros-issuer.fly.dev \
  VERIFIER_BASE=https://sirosid-gdc-siros-verifier-ts12.fly.dev
fly deploy -a sirosid-gdc-ts12-demo ts12-demo/
```
