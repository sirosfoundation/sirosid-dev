# The TS12 demo — the fake bank, the fake merchant, the Pixel

**The demo on demand**: a small fake-bank issuer and a fake-merchant verifier
on gdc, and the Pixel wallet completes the payment flow whenever anyone wants
to show it. One command for the bank, one page for the merchant, two scans
with the phone.

EC TS12 v1.0.1 is the flow's spec: the SCA-Card (DPC) credential, the
payment transaction data, the §3.6 KB-JWT evidence. The components:

| Role | The system | The driver |
|---|---|---|
| **The fake bank** | `sirosid-gdc-siros-issuer.fly.dev` — the siros-issuer-core instance (the SCA types resolved from the TS11 catalogue, the serve selection; the status allocations on the shared test instance) | `make ts12-card-offer` |
| **The fake merchant** | `sirosid-gdc-siros-verifier-ts12.fly.dev` — the siros-verifier-core app (the SCA payment preset, the §4.3.1 payment entry, the per-arm entry selection) | the landing page's preset |
| **The wallet** | The Pixel's SIROS sample app — the Rust core in LOCAL engine mode, the Profiles' "Transaction data (EC TS12 SCA)" toggle ON | your hands |

## The runbook

### 1. The bank page

Open **https://sirosid-gdc-ts12-demo.fly.dev/bank** — Sirobank. Click
**"Add your card to your wallet"** — the QR renders (a fresh card every
click; the old ones stay in the wallet, the demo never clobbers). The
offer is live ~5 minutes — scan promptly.

### 2. The Pixel receives the card (Phase 1)

Scan the QR with the SIROS app. The receive: the offer parses, the
pre-authorized issuance runs, the Payment Card lands (network, the card
reference, the credential id — the demo card's claims), the status index
allocates from the test status service.

(The CLI form — `make ts12-card-offer` — mints the same offer and prints
the QR in the terminal for the scripted demos.)

*Operational note*: the bank page's offer API is unauthenticated and mints
with the issuer's Document Signer key (the mounted secret) — acceptable for
synthetic gdc demo data on a test environment; not a production posture.

### 3. The merchant page

Open **https://sirosid-gdc-ts12-demo.fly.dev/shop** — Siro Web Shop: the
one-item cart (€100.25, mirroring the verifier's standing §4.3.1 payment
entry). Click **"Pay with your wallet"** — the QR renders, the page polls
the verifier's status until the payment is authorized. (The verifier's own
landing page's preset remains the generic surface.)

### 4. The Pixel authorises the payment (Phase 2)

Scan the merchant's QR. The transaction displays (the payee, the amount) →
confirm → **the PIN prompt** (the amr's knowledge factor — the fail-closed
refusal is the correct behavior if no dialog fires) → the §3.6 KB (jti, amr,
response_mode, the transaction hashes) → **the merchant's verdict page**: the
payment authorised.

## The current caveat (Phase 2's SCA category check)

The registry's published type document carries the claims/display but not yet
the **`category` and `transaction_data_types` members** (the CS-12 §7.2
vectors carry them; the registry's plugin builds from the schema alone). The
receive works without them; **the payment's §3 SCA category check keys on
them** — the registry-lane fix (the vectors as the published content) is the
demo's remaining piece for the full Phase 2.
