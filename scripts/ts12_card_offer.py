#!/usr/bin/env python3
"""The fake bank's on-demand offer: mint a TS12 SCA-Card credential offer on
the gdc siros-issuer-core instance and print the QR the Pixel wallet scans.

The demo's issuer side (the "small fake bank"): one command, one offer, one
QR — the operator (or anyone driving the demo) runs this, scans with the
Pixel, and the card lands. The bank's identity is the deployment's own: the
session API's bearer assertion is signed with the instance's Document Signer
key (the PKI's sca_issuer_ec*), the subject the PDP's issue action whitelists
(sirosid-dev #216's pid-issuers entry) — the same proven form
siros-issuer-core's harness documents ("subject.id = the deployment URL +
resource key = its own JWKS key => Permit").

The card data is standing demo content (a fake Mastercard-tokenized card); a
second invocation mints a second offer with a fresh credential_id — every
demo run gets its own card, the old ones stay in the wallet.
"""

import argparse
import base64
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import load_pem_private_key

ROOT = Path(__file__).resolve().parent.parent
CARD_VCT = "https://sirosid-gdc-siros-issuer.fly.dev/credentials/sca/card/1.0"


def b64u(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def issuer_url(env: str) -> str:
    return f"https://sirosid-{env}-siros-issuer.fly.dev"


def mint(env: str, network: str, doc: str) -> None:
    base = issuer_url(env)
    pki = ROOT / "fixtures" / "rendered" / f"fly-{env}" / "vc-pki" / "sca_issuer_ec_private.pem"
    if not pki.exists():
        sys.exit(f"no {pki} — the deploy renders it (make fly-up ENV={env})")
    key = load_pem_private_key(pki.read_bytes(), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey):
        sys.exit(f"{pki} is not an EC key")
    pub = key.public_key().public_numbers()
    jwk = {"kty": "EC", "crv": "P-256",
           "x": b64u(pub.x.to_bytes(32, "big")), "y": b64u(pub.y.to_bytes(32, "big"))}

    now = int(time.time())
    claims = {"iss": base, "sub": base, "aud": base, "iat": now, "exp": now + 300}
    header = {"alg": "ES256", "typ": "JWT", "jwk": jwk}
    signing_input = (b64u(json.dumps(header, separators=(",", ":")).encode()) + "." +
                     b64u(json.dumps(claims, separators=(",", ":")).encode()))
    sig = key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    # DER -> raw r||s
    rlen = sig[3]
    r = int.from_bytes(sig[4:4 + rlen], "big")
    s = int.from_bytes(sig[4 + rlen + 2:4 + rlen + 2 + sig[4 + rlen + 1]], "big")
    assertion = signing_input + "." + b64u(r.to_bytes(32, "big") + s.to_bytes(32, "big"))

    body = {
        "credential": CARD_VCT,
        "subject": {
            "credential_id": f"urn:uuid:{time.strftime('%Y%m%d')}-{doc:04x}-card",
            "network": network,
            "card_id": f"tok_{env}_{doc:04x}_dpc",
            "attestation_legal_category": "non-qualified-EAA",
        },
    }
    req = urllib.request.Request(
        base + "/api/v1/issuance/sessions",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + assertion})
    try:
        reply = json.load(urllib.request.urlopen(req, timeout=30))
    except urllib.error.HTTPError as e:
        sys.exit(f"the bank refused: HTTP {e.code} {e.read().decode()[:200]}")
    mins = max(1, (reply["expires_at_unix"] - now) // 60)
    print(f"the offer (expires in ~{mins} min): {reply['offer_uri']}", file=sys.stderr)
    subprocess.run(["qrencode", "-t", "UTF8", reply["wallet_redirect"]], check=False)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--env", default="gdc", help="the environment (default gdc)")
    p.add_argument("--network", default="mastercard", help="the card network")
    p.add_argument("--doc", type=lambda x: int(x, 16),
                    default=None,
                    help="the demo card's serial (hex; random each run by default)")
    args = p.parse_args()
    import random
    mint(args.env, args.network, args.doc if args.doc is not None else random.randrange(0x10000))


if __name__ == "__main__":
    main()
