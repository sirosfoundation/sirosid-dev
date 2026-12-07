# SIROS verifier-core on Fly (gdc)

gdc runs `siros-verifier-core` as an **additional** verifier. The existing
`https://sirosid-gdc-vc-verifier.fly.dev` service and its nym_auth presets are
unchanged.

## Endpoint and UI

- UI: https://sirosid-gdc-siros-verifier.fly.dev
- Health: https://sirosid-gdc-siros-verifier.fly.dev/health
- OIDC discovery: https://sirosid-gdc-siros-verifier.fly.dev/OIDC/.well-known/openid-configuration

The UI loads SD-JWT and mdoc credential types and claim metadata from the TS11 catalog at
`https://registry.siros.org/api/v1/schemas.json`. If the first registry load
fails, the page displays a warning and offers only the configured presets. After
a successful load, a refresh failure may serve the in-memory catalog stale for
up to one hour after its original fetch; beyond that limit, the page falls back
to the configured presets and displays the warning. Select a registry-backed
preset, choose attributes from the multi-select dropdown, or edit the DCQL
directly. The dropdown exposes all claims in the registry metadata even when the
configured preset requests only a subset by default. Then choose an invocation
mechanism:

- **QR code**: scan with the SIROS SDK demo wallet. As with other SIROS QR
  presentations, the configured wallet backend retrieves the request and submits
  the response; it is not a device-side direct POST.
- **Direct link**: open the same authorization request using `openid4vp://`,
  `haip://`, `haip-vp://`, or `mdoc-openid4vp://`. The scheme changes invocation
  only, not the request profile. Pixel interoperability has not yet been
  demonstrated for these direct-link schemes.
- **DC API**: use Chrome on the Pixel with the demo wallet installed, registered,
  and unlocked. The browser immediately sends an `openid4vp-v1-signed` request
  and submits the wallet's encrypted `dc_api.jwt` response—there is no secondary
  launch page. Open and unlock the wallet in its current process first.

The page is a thin consumer of the independently publishable
`@sirosfoundation/presentation-flow` ES module. It displays a SIROS spinner while
waiting and resolves to the verified-claims result page. Backend start/status
URLs are origin-bound, and the library supports tenant metadata and pluggable DC
API adapters. Verifier-initiation authentication is out of scope for this test
round.

A successful flow displays the verified claims. For this synthetic test flow the
OIDC subject is the PID's `personal_administrative_number`; do not use that as a
production subject-privacy design. The app reuses gdc's existing issuer,
registry, wallet backend, MongoDB, and go-trust PDP; it does not deploy
duplicates.

## Image and deploy

Build from the sibling `siros-verifier-core` workspace:

```sh
cd ../siros-verifier-core
docker build -t registry.fly.io/sirosid-gdc-siros-verifier:local-$(date +%s) .
flyctl auth docker
docker push registry.fly.io/sirosid-gdc-siros-verifier:local-<epoch>
```

Pin the resulting fully qualified image and digest in `environments/gdc.yaml`.
Then deploy normally:

```sh
cd ../sirosid-dev
make fly-up ENV=gdc
```

There is no shared default image. Setting `images.siros-verifier` is the explicit
opt-in for an environment; without it, the app and its configuration are absent.
The app is supported in the apps layout, not the single-machine layout.

## Trust and registration

The service currently publishes an `x509_hash` OpenID4VP client identity. Deploy
computes the base64url SHA-256 digest of the dedicated SIROS verifier leaf and
adds it to the existing PDP whitelist. Do not hard-code that hash: reissuing the
leaf changes it. The existing vc-verifier URL remains trusted independently.

Deploy registers both verifier URLs with the wallet backend. gdc's env-admin
0.1.2 image restores both registrations after a storage reset. The state-cookie
key is persistent across redeploys. The request-signing key and chain are
generated specifically for this verifier from the same test CA and are not the
issuer's credential-signing key. Rotating the dedicated leaf also rotates the
verifier's `x509_hash` identity, so the deploy updates the app and whitelist
together.

## State-key rotation

The state key seals browser cookies, OIDC codes/tokens, and stored OpenID4VP
sessions/results. To rotate it without invalidating in-flight flows, first
preserve the current key as the previous key, then remove the current file so
deploy generates a new one:

```sh
cd fixtures/rendered/fly-gdc
cp sirosVerifierStateKey sirosVerifierPreviousStateKey
rm sirosVerifierStateKey
```

Deploy supplies both `SIROS_VERIFIER_STATE_KEY` and
`SIROS_VERIFIER_PREVIOUS_STATE_KEY`. New records use the new key; existing
records remain readable through the previous key. After the longest refresh
lifetime has passed (30 days by default), remove
`sirosVerifierPreviousStateKey` and redeploy. Without that file, the previous
key falls back to the current key.

## Shared flow and replay state

The verifier stores OpenID4VP flows and replay tombstones in the existing
MongoDB, in database `siros_verifier` and collection `presentation_flows`.
Startup checks connectivity and the retention index and fails if either is
unavailable. Atomic response claims and one-time result collection allow
multiple verifier replicas to share a flow, covered by real MongoDB tests and a
live two-machine gdc test. Sessions and verified results are sealed with the
shared state key; MongoDB does not contain the response
private key or verified attributes in plaintext. Retention is enforced both by
request-time checks and a TTL index.

The Fly deploy provisions a dedicated `siros_verifier` MongoDB user with only
`readWrite` on that database and supplies its URI as
`SIROS_VERIFIER_MONGODB_URI`. The current single MongoDB is a shared store but
not a highly available database; database failover requires a replica set or
managed HA MongoDB. OIDC authorization-code, refresh-token, and client-assertion
replay markers use the separate `oidc_token_use` collection with a TTL index.
Two live verifier machines were raced with the same authorization code and
refresh token: each grant succeeded once and returned `invalid_grant` on the
other replica. Access tokens remain stateless and reusable until expiry by design.

## The TS12 transaction-data verifier (siros-verifier-ts12)

gdc additionally runs a SECOND siros-verifier-core app dedicated to the
European Commission's Strong Customer Authentication transaction-data flow
(EC TS12 v1.0.1):

- UI: https://sirosid-gdc-siros-verifier-ts12.fly.dev
- Health: https://sirosid-gdc-siros-verifier-ts12.fly.dev/health

It serves exactly one query — the PID (`urn:eudi:pid:arf-1.8:1`) with
`family_name` (the WE BUILD ITB VP-04 test case's shape, plus the
`personal_administrative_number` this deployment's OIDC subject derives
from) — and every armed request from it carries one TS12 §4.2
`transaction_data` entry: a `urn:eudi:sca:payment:1` payment naming the
query's credential id, `transaction_data_hashes_alg: ["sha-256"]`, and the
§4.3.1 payload (transaction_id, date_time, the payee's name/id, EUR and the
amount). A TS12-capable wallet answers with a KB-JWT that binds
`transaction_data_hashes` (the SHA-256 digests of the served entries'
original base64url strings), `jti`, the echoed `response_mode` and `amr`;
the verifier checks all-served-bound plus the §3.6 evidence and refuses a
presentation that binds anything else.

Why a second app rather than TS12 config on the shared verifier: the service
accepts exactly one `openid4vp` backend, `transaction_data` is backend-wide
(every armed request serves the entries), and the §4.2 arm-time validation
refuses any DCQL whose credential ids the entries do not name. On the
shared verifier — whose UI serves the nym zkp preset and the registry
catalog's presets, each with their own credential ids — that would break
every other preset at arm. The TS12 app's config lives in
`fixtures/siros-verifier-ts12/`; `fixtures/siros-verifier/` stays pre-TS12.
Both apps mount the same request-signing leaf, so the one `x509_hash`
whitelist entry covers both.

Two ways to drive the flow:

- **UI**: the landing page's single preset (QR / DC API / direct link).
  `POST /ui/start/dc-api` answers the signed request object, the response
  endpoint and a status URI as JSON.
- **OIDC RP-initiated**: `/OIDC/authorize` with the registered `mini-oidc-rp`
  client arms the same standing query.

The wallet side is the headless holder (image v0.1.9, siros-wallet-core
v0.15.0): its admin API's `POST /present` takes the armed `request_uri`,
the engine fetches the signed request, parses and validates the entries
against the DCQL query, and the presenter binds the §3.6 claims into the
KB — the standing amr policy the deployment supplies through
`headless_holder_amr_factors` in `environments/gdc.yaml`
(`HOLDER_AMR_FACTORS`, EC TS12 §3.6's `category:method` pairs; unset, the
holder refuses every TS12 present fail-closed). The entry's type must be
one of EC TS12 §4.3's four — the wallet's engine gate admits exactly those
(`engine-core/src/oid4vp/transaction_data.rs`) — which is why the
deployment's entry is the §4.3.1 payment rather than the
`qes_authorization` type VP-04 names. The SCA attestation credential and
the full payment flow (the bank-issued `urn:eu.europa.ec.eudi:pid:1/qes_authorization`
surface) are the follow-up.

**Live verification status (2026-12-07, the deploy of PR #206).** Driven
end to end against the live app: the arm serves the §4.2 entry on every
request; the holder's engine admits it, evaluates the verifier trusted
(the shared leaf's `x509_hash`), matches the gdc PID, and its presenter
binds the complete §3.6 KB — `transaction_data_hashes` equal to the
SHA-256 digests of the served entries (byte-verified), the `sha-256` alg,
a fresh `jti`, the echoed `response_mode`, and the `amr` pair from
`HOLDER_AMR_FACTORS`. `sdjwt::verify` accepts that exact presentation
with the exact session parameters (reproduced against the verifier-core
@ feed256 source): vct, issuer, holder key, status reference and the
transaction-binding evidence (`transaction_jti`/`transaction_response_mode`/
`transaction_amr`) all verify. The flow's last mile — the verifier's
"requested claim family_name was not disclosed" refusal — is the
holder-side placeholder matcher's known gap (the "full DCQL matcher"
follow-up in the holder's own design): the match step leaves
`VpSelection.disclosed_claims` empty and the presenter selects no
disclosures, so any query with a `claims` member presents zero of them.
Until the wallet-core matcher lands, a claims-bearing arm cannot complete
against the headless holder (the §3.6 mechanism itself is proven above,
and the verifier-side checks are exercised all the way to the claims
rule).

## Current limits

This is a test deployment of a service that is not production-ready. Protocol
tests cover SD-JWT VC and mdoc OpenID4VP, including mdoc doctype presets and both
QR/DC API handovers. Longfellow nym_auth
`zkp_req` is supported with pseudonym and `age_check`; Vega, BBS, and
predicate-only requests are not enabled. The gdc configuration resolves
`nymauth-longfellow-mdoc-v1` from `https://api.circuits.siros.org`, checks the
catalog descriptor and both artifact hash layers, and still enforces the local
allowlist's decompressed SHA-256 and size. These are integrity checks, not
trust decisions: all issuer and verifier trust decisions remain in go-trust.
`circuits.siros.org` is the human-facing catalog site, not the API endpoint.
Pixel interoperability for
each credential profile must still be demonstrated separately.
