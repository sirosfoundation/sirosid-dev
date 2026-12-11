"""Deploying an instance to Fly: render, generate PKI, deploy each component, register.

This is `fly-up` as a library. A caller gives it an InstanceSpec (what to deploy),
a FlyClient (as whom, in which org), a Naming (what everything is called) and a
Resources (where the chart, values and fixtures are), and gets a DeployResult
back. It prints nothing and exits nothing: progress goes to a callback and
failure is a DeployError. The CLI (scripts/fly-up.py) and a hosted service are
both thin callers of deploy_instance().

The registration step needs HTTP to the new instance, which this module does not
own: the caller passes `register(admin_url, admin_token, issuer_url, verifier_url)`
and raises RegistrationError for "not ready yet, retry".
"""
import json
import os
import shlex
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path

import yaml

from .android import identities_from_entries
from .assets import (assetlinks_json, mini_oidc_config, wallet_frontend_conf, wallet_frontend_dashboard_html,
                     wallet_proxy_conf, write_fly_toml)
from .engine_pdp_token import mint_engine_pdp_token
from .components import (CONFORMANCE_COMPONENTS, MINI_OIDC_APIGW_CLIENT_ID, MINI_OIDC_APIGW_CLIENT_SECRET,
                         build_components, with_optional_components)
from .fly import FlyClient, FlyDeployError, FlyError
from .helm import HelmError, extract_configmap_data, extract_image
from .naming import Naming
from . import vc_render
from .render import render
from .resources import Resources
from .spec import InstanceSpec
from .siros_verifier import x509_hash_identity
from . import state as state_mod
from .state import persistent_secret


class DeployError(RuntimeError):
    """A deploy could not complete. `component` and `deployed` say where it stopped."""

    def __init__(self, message, component=None, deployed=None, returncode=None):
        super().__init__(message)
        self.component = component
        self.deployed = list(deployed or [])
        self.returncode = returncode


class RegistrationError(RuntimeError):
    """Raised by a `register` callable when the instance is not ready yet."""


@dataclass
class DeployContext:
    fly: FlyClient
    naming: Naming
    resources: Resources
    spec: InstanceSpec
    say: object = print
    docs: list = None
    mongo_version: str = ""
    out_dir: Path = None
    pki_dir: Path = None
    assetlinks_path: Path = None
    mongo_password: str = ""


@dataclass
class DeployResult:
    out_dir: Path
    docs: list
    images: dict
    deployed: list = field(default_factory=list)
    urls: dict = field(default_factory=dict)
    admin_token: str = ""
    mongo_password: str = ""
    rendered_only: bool = False
    # Single-machine layout only: the Fly app, the machine id and its container states.
    machine: dict = field(default_factory=dict)


def check_pki_consistency(ctx: DeployContext, pki_dir: Path):
    fly, naming = ctx.fly, ctx.naming
    env = naming.env
    """Guards against a real mismatch scenario: fixtures/create-pki.sh's own
    idempotency is purely local-file-based (skips regeneration only if
    signing_ec_private.pem already exists in pki_dir - see that script) and
    has no way to know a Fly secret already exists remotely. If the local PKI
    cache is missing - e.g. a different machine/checkout, or after `make
    clean` - but this environment's vc-registry app already has a
    vcSigningKey secret from a previous deploy, proceeding would generate a
    BRAND NEW keypair and deploy its rootCA/chain (--file-local, always
    freshly written) alongside the OLD private key (ensure_secret never
    rotates an already-set secret) - a real chain/key mismatch that breaks
    verification of anything this environment issues afterwards.
    """
    if (pki_dir / "signing_ec_private.pem").exists():
        return  # create-pki.sh will reuse it as-is - no risk of a mismatch
    app = naming.app("vc-registry")
    if not fly.app_exists(app):
        return  # brand-new environment - nothing to mismatch against yet
    if "vcSigningKey" in fly.existing_secret_names(app):
        raise DeployError(
            f"Refusing to continue: no local PKI cache found at {pki_dir}, but "
            f"{app} already has a signing-key secret from a previous deploy. "
            "Generating a fresh keypair now would deploy a mismatched "
            "rootCA/cert chain alongside the OLD private key (Fly secrets "
            "can't be read back to keep them in sync), breaking verification "
            "of anything already issued by this environment.\n"
            "Either restore the original fixtures/rendered/fly-"
            f"{env}/vc-pki directory (e.g. from wherever this environment was "
            f"first deployed), or fully rotate by tearing it down first: "
            f"make fly-down ENV={env}"
        )


def generate_pki(ctx: DeployContext) -> Path:
    fly, naming, resources = ctx.fly, ctx.naming, ctx.resources
    env = naming.env
    pki_dir = ctx.out_dir / "vc-pki"
    check_pki_consistency(ctx, pki_dir)
    # The signing cert's URI SAN is the identity mdoc verifiers derive for an
    # mDL's issuer (vc's extractMDocIssuerID), and it has to be the same
    # string build_fly_values_overlay() puts in the PDP's mdociaca allowlist
    # and that credentials carry as `iss`: vc-apigw's public URL. Without it
    # the cert's first DNS SAN (localhost) is the identity, the allowlist
    # never matches, and this environment's own vc-verifier rejects every
    # mDL it issued with "issuer not trusted". create-pki.sh re-issues the
    # cert from the existing key when the SAN is missing, so this is safe to
    # apply to an environment that already has a deployed signing key.
    env_vars = {
        **os.environ,
        "PKI_DIR_OVERRIDE": str(pki_dir),
        "SIGNING_CERT_ISSUER_URL": naming.url("vc-apigw"),
    }
    # Opt-in per environment (values.verifier.signingCertDnsSan): re-issues the signing leaf (same key and root)
    # once so the verifier's client_id, x509_san_dns:<its host>, appears in the SAN of the certificate it signs
    # request objects with. Unset, an environment's certificate is left exactly as it is.
    if ((ctx.spec.values or {}).get("verifier") or {}).get("signingCertDnsSan"):
        env_vars["SIGNING_CERT_VERIFIER_HOST"] = naming.host("vc-verifier")
    # The same, for the apigw (values.issuer.apigw.signingCertDnsSan): when it asks a wallet for a presentation during
    # issuance (a PID-authenticated type such as eucc) its request object carries client_id x509_san_dns:<its host>,
    # signed with this certificate. A wallet that checks OpenID4VP's rule (the client_id host must be one of the
    # leaf's DNS SANs) refuses it ("flow start failed ... does not match the certificate's SAN DNS names") when only
    # the URI SAN names the apigw.
    if (((ctx.spec.values or {}).get("issuer") or {}).get("apigw") or {}).get("signingCertDnsSan"):
        env_vars["SIGNING_CERT_APIGW_HOST"] = naming.host("vc-apigw")
    if "siros-verifier" in (getattr(ctx.spec, "images", {}) or {}):
        env_vars["SIROS_VERIFIER_HOST"] = naming.host("siros-verifier")
    if "flow-core" in (getattr(ctx.spec, "images", {}) or {}):
        env_vars["FLOW_CORE_HOST"] = naming.host("flow-core")
    # The TS12 SCA issuer's Document Signer leaf (the dedicated gdc
    # siros-issuer-core instance): the URI SAN naming its host is what
    # wallets and the PDP derive the issuer identity from (the flow-core
    # pair's DNS-SAN pattern, the realeyes deployment's URI-SAN shape).
    if "siros-issuer" in (getattr(ctx.spec, "images", {}) or {}):
        env_vars["SCA_ISSUER_HOST"] = naming.host("siros-issuer")
    # The wallet-provider leaf's SAN (ETSI-model WIAs identify the provider by
    # the x5c leaf's SAN; the leaf was SAN-less, so ETSI-shape WIAs were
    # unidentifiable - see create-pki.sh's WALLET_PROVIDER_SAN_HOST block).
    env_vars["WALLET_PROVIDER_SAN_HOST"] = naming.host("wallet-proxy")
    fly.exec(["bash", "./create-pki.sh"], cwd=resources.fixtures, env=env_vars)
    return pki_dir


def generate_android_assets(ctx: DeployContext, identities: list) -> Path:
    docs, out_dir = ctx.docs, ctx.out_dir
    fe_data = extract_configmap_data(docs, "wallet-frontend-main")
    wellknown = fe_data.get("wellknownAndroidPackageNamesAndFingerprints", "")
    extra = [(i["package"], i["fingerprint_hex"]) for i in identities]
    assetlinks_path = out_dir / "assetlinks.json"
    assetlinks_path.write_text(assetlinks_json(wellknown, extra_identities=extra))
    return assetlinks_path


def _vc_service_files(ctx: DeployContext, app: str, service: str, metadata: bool,
                      presentation_requests: bool = False, bootstrapping: bool = False) -> list:
    fly, out_dir, pki_dir = ctx.fly, ctx.out_dir, ctx.pki_dir
    # The private key authenticates every credential this environment issues -
    # a Fly secret (encrypted, write-only), not a --file-local file (stored
    # in the app's plain config/release object, readable via e.g. `flyctl
    # config show`). rootCA.crt/signing_ec_chain.pem are public certs, no
    # confidentiality need, so they stay --file-local. See
    # check_pki_consistency() for why ensure_secret's default
    # never-rotate-if-already-set behavior is safe here specifically.
    fly.ensure_secret(app, "vcSigningKey", (pki_dir / "signing_ec_private.pem").read_text())
    # Each service gets its OWN rendered config now, not one file shared by all
    # four - they no longer have to be bumped in lockstep just because a config
    # shape moved (see environments/gdc.yaml's images comment).
    args = [
        "--env", "VC_CONFIG_YAML=/config.yaml",
        "--env", "SSL_CERT_FILE=/pki/rootCA.crt",
        "--file-local", f"/config.yaml={out_dir / f'{service}.yaml'}",
        "--file-local", f"/pki/rootCA.crt={pki_dir / 'rootCA.crt'}",
        "--file-secret", "/pki/signing_ec_private.pem=vcSigningKey",
        "--file-local", f"/pki/signing_ec_chain.pem={pki_dir / 'signing_ec_chain.pem'}",
    ]
    # These three directories are rendered from the chart's own ConfigMaps
    # (vctms, verifier-pres-reqs, issuer-documents) rather than uploaded
    # straight from fixtures/, so their mount points are the chart's names.
    if metadata:
        for f in sorted((out_dir / "vctms").glob("*")):
            args += ["--file-local", f"/vctms/{f.name}={f}"]
    if presentation_requests:
        for f in sorted((out_dir / "pres-reqs").glob("*")):
            args += ["--file-local", f"/pres-reqs/{f.name}={f}"]
    # The chart decodes these from the branding ConfigMap in an initContainer;
    # vc_render.write_branding_assets does it at render time instead, and the
    # mount point is the chart's own /branding-assets so the config the
    # services read is identical either way.
    for f in sorted((out_dir / "branding-assets").glob("*.png")):
        args += ["--file-local", f"/branding-assets/{f.name}={f}"]
    if service == "vc-apigw":
        apigw = (yaml.safe_load((out_dir / "vc-apigw.yaml").read_text()).get("apigw") or {})
        # the secret behind each hash_commitment opening (secret_path): a Fly secret mounted as a file (never in the
        # config, which `flyctl config show` can read). ensure_secret never rotates: the secret is permanent.
        for secret_path in vc_render.opening_secret_paths(apigw):
            secret = vc_render.opening_secret_file(secret_path)
            fly.ensure_secret(app, secret, (out_dir / state_mod.VC_SECRETS_DIR / secret).read_text().strip())
            args += ["--file-secret", f"{secret_path}={secret}"]
        # The credential-encryption key (see vc_render): a Fly secret mounted as a file, set once.
        if ((apigw.get("issuer_metadata") or {}).get("credential_encryption") or {}).get("keys"):
            fly.ensure_secret(app, "vcCredentialEncryption",
                              (out_dir / state_mod.VC_SECRETS_DIR / vc_render.CREDENTIAL_ENCRYPTION_FILE).read_text())
            args += ["--file-secret", f"{vc_render.CREDENTIAL_ENCRYPTION_PATH}=vcCredentialEncryption"]
    if bootstrapping:
        for f in sorted((out_dir / "documents").glob("*")):
            if vc_render.is_twin_document(f.name):
                continue                    # not imported on Fly (see vc_render.drop_twin_imports): the body cap
            args += ["--file-local", f"/documents/{f.name}={f}"]
        # apigw is also the one service with an admin API: its Bearer-JWT
        # verification key (public, so --file-local) - scripts/api_auth.py.
        args += ["--file-local", f"/main-config/api_auth_jwks.json={out_dir / 'api_auth_jwks.json'}"]
    return args


def _wallet_frontend_env(ctx: DeployContext, android_identities: dict = None) -> list:
    args = []
    for k, v in wallet_frontend_env(ctx, android_identities).items():
        args += ["--env", f"{k}={v}"]
    return args


def wallet_frontend_env(ctx: DeployContext, android_identities: dict = None) -> dict:
    naming, docs, wallet_attestation = ctx.naming, ctx.docs, ctx.spec.wallet_attestation
    env = naming.env
    proxy = naming.url("wallet-proxy")
    frontend = naming.url("wallet-frontend")
    fe_data = extract_configmap_data(docs, "wallet-frontend-main")
    # Android's Digital Asset Links check (assetlinks.json) must be served at
    # the RP ID's OWN domain (wallet-frontend's, same as WEBAUTHN_RPID below) -
    # wallet-proxy also serves a copy (wallet_proxy_conf), but that's the
    # wrong domain to ever be consulted for THIS rp_id, exactly like the
    # apple-app-site-association situation described below. Reuses the same
    # android_identities dict deploy_component() already built from
    # assetlinks_path (single source of truth, matches rp_origins exactly)
    # rather than re-deriving it a second way that could drift.
    wellknown_android = ",".join(
        f"{package}::{fingerprint}"
        for package, fingerprints in (android_identities or {}).items()
        for fingerprint in fingerprints
    )
    values = {
        # wallet-frontend's OWN origin, not wallet-proxy's directly - see
        # wallet_frontend_conf()'s same-origin API proxy block for why: the
        # AS session cookie is SameSite=Strict, which a browser will never
        # send across the genuinely-different registrable domains of
        # wallet-frontend.fly.dev and wallet-proxy.fly.dev. Routing BACKEND_URL
        # through wallet-frontend's own nginx (which proxies on to
        # wallet-proxy internally) makes every API call same-origin instead.
        # WALLET_ENGINE_URL (websocket) is unaffected - the engine
        # authenticates via a token embedded in the handshake payload
        # (internal/engine/session.go's validateToken), not a cookie, so it
        # has no SameSite exposure and can keep talking to wallet-proxy
        # directly.
        "WALLET_BACKEND_URL": frontend,
        "WALLET_ENGINE_URL": proxy,
        # Must equal wallet-backend's server.rp_id (render-helm-config.py's
        # patch_wallet_backend_fly) - the passkey ceremony runs in the
        # browser at THIS app's own origin, not wallet-proxy's, so rp_id has
        # to be wallet-frontend's domain or every passkey registration fails.
        "WEBAUTHN_RPID": f"{naming.host('wallet-frontend')}",
        "STATIC_PUBLIC_URL": frontend,
        "WELLKNOWN_ANDROID_PACKAGE_NAMES_AND_FINGERPRINTS": wellknown_android,
        # For Universal Links on wallet-frontend's own domain (separate from
        # the AASA wallet-proxy serves for the passkey RP ID - see
        # fly_common.wallet_proxy_conf). Helm already sets this in production
        # (04-wallet-frontend.yaml:185); this Fly deployment simply never had
        # set it before now.
        "WELLKNOWN_APPLE_APPIDS": fe_data.get("wellknownAppleAppIds", ""),
        "STATIC_NAME": f"SIROS ID (fly-{env})",
        # Must be wallet-frontend's own callback route, not its bare origin -
        # App.tsx registers the OID4VCI callback at "cb/*" (relative to the
        # SPA's BASE_PATH router), so a bare "/" redirect lands on the
        # dashboard instead of OpenIDFlowCallback, and (separately) doesn't
        # match what the rendered apigw config registers as this environment's
        # e2e-test-client redirect_uri - confirmed live as the cause of every
        # web-initiated authorization_code credential issuance failing with
        # vc-apigw's "invalid_client".
        "OPENID4VCI_REDIRECT_URI": f"{frontend}/id/default/cb",
        "VCT_REGISTRY_URL": f"{proxy}/registry/type-metadata",
        "TRANSPORT_PREFERENCE": "websocket",
        # Must be wallet-frontend's own recognized tokens (src/config.ts:
        # ALLOWED_TRANSPORTS.filter(['http_proxy','websocket','direct'])) -
        # "http"/"wmp" aren't valid values and were silently dropped by that
        # filter, leaving NO transport at all once the (also invalid) values
        # were filtered out. websocket-only, no http_proxy fallback - this
        # deployment runs the websocket transport exclusively (plus wmp).
        "ALLOWED_TRANSPORTS": "websocket,wmp",
        "LOG_LEVEL": "info",
        "DISPLAY_CONSOLE": "false",
        "LOGIN_WITH_PASSWORD": "false",
        "DID_KEY_VERSION": "jwk_jcs-pub",
        "OPENID4VCI_PROOF_TYPE_PRECEDENCE": "attestation,jwt",
        "OPENID4VP_SAN_DNS_CHECK": "false",
        "OPENID4VP_SAN_DNS_CHECK_SSL_CERTS": "false",
        "DELEGATE_TRUST_TO_BACKEND": "true",
        "MULTI_LANGUAGE_DISPLAY": "true",
        "DISPLAY_ISSUANCE_WARNINGS": "false",
        "BASE_PATH": "/id/default/",
    }
    transports = ctx.spec.wallet_transport_list()
    if transports:
        # The environment chose its transports (spec.wallet_transports): the
        # frontend runs the first, in this order of preference.
        values["ALLOWED_TRANSPORTS"] = ",".join(transports)
        values["TRANSPORT_PREFERENCE"] = ",".join(transports)
        if "core_remote" in transports:
            # siros-wallet-core's engine server (the wmp-engine component),
            # same-origin through the frontend's own /wmp-engine/ location
            # (wallet_frontend_conf): the engine sends no CORS headers.
            values["WMP_URL"] = f"{frontend}/wmp-engine/wmp"
            values["WMP_ENGINE"] = "siros-wallet-core"
    if wallet_attestation:
        # Pairs with patch_wallet_backend_fly's wia.issuer/omit_x5c and
        # the rendered apigw config's trust.wallet_attestation - without
        # this, wallet-backend never generates/attaches a WIA at all, so the
        # OAuth-Client-Attestation headers vc-apigw is now configured to
        # accept never get sent.
        values["WIA_ENABLED"] = "true"
    return values


def mini_oidc_env(naming: Naming) -> dict:
    """mini-oidc's environment (both layouts), in the order the apps layout passes it."""
    return {
        # mini-oidc's own binary defaults CONFIG_FILE to the relative
        # path configs/config.yaml, which doesn't exist in the image at
        # that cwd - docker-compose.vc-services.yml sets this explicitly
        # too, easy to miss since the file mounted below already lives
        # at the "right" path and looks like it should just be picked up.
        "CONFIG_FILE": "/etc/mini-oidc/configs/config.production.yaml",
        "USERS_FILE": "/etc/mini-oidc/users.yaml",
        "ISSUER": naming.url("mini-oidc"),
        # RP_BASE_URL/CLIENT_ID only back the mini-oidc-rp test client
        # (mini_oidc_config's first `clients` entry) - mini-oidc-rp itself
        # isn't deployed here (a standalone harness for testing the OP,
        # not part of vc-apigw's real flow), so these are unused but must
        # be set to something for ${VAR} expansion to produce valid YAML.
        "RP_BASE_URL": naming.url("mini-oidc"),
        "CLIENT_ID": "mini-oidc-rp",
        # Must match apigw's auth_providers.oidc.redirect_uri, set to the
        # same value the rendered apigw config carries.
        "APIGW_REDIRECT_URI": f"{naming.url('vc-apigw')}/oidcrp/callback",
        # Explicit, not relying on mini_oidc_config()'s own defaults to
        # coincidentally match what the rendered config sets on apigw's
        # side - see fly_common.MINI_OIDC_APIGW_CLIENT_ID/_SECRET.
        "APIGW_CLIENT_ID": MINI_OIDC_APIGW_CLIENT_ID,
        "APIGW_CLIENT_SECRET": MINI_OIDC_APIGW_CLIENT_SECRET,
    }


def resolve_mongo_password(fly: FlyClient, naming: Naming, out_dir: Path, say=print) -> str:
    env = naming.env
    """The Mongo root password this environment's VOLUME was initialised with.

    Before volumes it was regenerated every run (empty data every time, so
    nothing to match). Now the data persists, and MONGO_INITDB_ROOT_* only
    applies to an empty /data/db, so the password has to be the one already
    in use. Three sources, in order:

      1. this machine's cache (fixtures/rendered/fly-<env>/mongoRootPassword,
         written by the run that created the volume)
      2. the running mongodb machine itself - Fly secrets cannot be read back
         through the API, but the --file-secret is readable from inside via
         `fly ssh console`, which is how a developer who did not do the last
         deploy avoids rendering a mismatched password into every consumer
      3. fresh - only when neither the cache nor a mongodb machine with the
         secret exists (a brand-new environment, or one whose volume was just
         cleared), in which case the data is empty and this run initialises it

    Anything else is a hard stop: deploying a guessed password would leave
    every consumer failing Mongo auth against data nobody can then reach.
    """
    cached = out_dir / "mongoRootPassword"
    if cached.exists():
        return cached.read_text().strip()
    app = naming.app("mongodb")
    has_volume = any(v.get("state") != "destroyed" for v in fly.list_volumes(app)) if fly.app_exists(app) else False
    if has_volume and "mongoRootPassword" in fly.existing_secret_names(app):
        say(f"{app}: no local password cache but a volume exists - reading the password back from the machine")
        fly.ensure_running(app)
        value = fly.read_machine_file(app, "/run/secrets/mongoRootPassword")
        if not value:
            raise DeployError(
                f"\n{app} has a data volume and a root password set, but this machine has no cached copy\n"
                f"and reading it back over `fly ssh console` failed. Deploying a new password would lock\n"
                f"every consumer out of the existing data. Either copy fixtures/rendered/fly-{env}/\n"
                f"from the machine that last deployed this environment, or clear its data first:\n"
                f"  make fly-storage-clear ENV={env}   (or: make fly-down ENV={env} without KEEP_DATA)")
        cached.write_text(value)
        return value
    return persistent_secret(out_dir, "mongoRootPassword")


def ensure_siros_verifier_mongo_user(fly: FlyClient, naming: Naming, password: str,
                                     username: str = "siros_verifier") -> None:
    """Provision a verifier app's least-privilege account without logging its
    password. Each siros-verifier-core app gets its own user (readWrite on the
    shared siros_verifier database): one app's redeploys never touch the
    other's credentials."""
    script = rf'''mongosh --quiet -u root -p "$(cat /run/secrets/mongoRootPassword)" --authenticationDatabase admin --eval '
const pwd = process.env.SIROS_VERIFIER_PASSWORD;
const roles = [{{role: "readWrite", db: "siros_verifier"}}];
const exists = db.adminCommand({{usersInfo: "{username}"}}).users.length > 0;
const result = exists
  ? db.adminCommand({{updateUser: "{username}", pwd: pwd, roles: roles}})
  : db.adminCommand({{createUser: "{username}", pwd: pwd, roles: roles}});
if (result.ok !== 1) {{ throw new Error("could not provision {username}"); }}
' '''
    app = naming.app("mongodb")
    fly.ensure_running(app)
    command = f"env SIROS_VERIFIER_PASSWORD={shlex.quote(password)} sh -c {shlex.quote(script)}"
    fly.machine_exec(app, command, input_text=password + "\n")


def deploy_component(ctx: DeployContext, comp: dict):
    fly, naming, resources, spec, say = ctx.fly, ctx.naming, ctx.resources, ctx.spec, ctx.say
    env, docs, mongo_version = naming.env, ctx.docs, ctx.mongo_version
    out_dir, pki_dir, assetlinks_path = ctx.out_dir, ctx.pki_dir, ctx.assetlinks_path
    image_overrides, mongo_password = spec.images, ctx.mongo_password
    conformance, wallet_attestation, region = spec.conformance, spec.wallet_attestation, spec.region
    name = comp["name"]
    app = naming.app(name)
    fly.ensure_app(app, network=naming.network(), allocate_public_ips=(name == "conformance"))

    if name in image_overrides:
        # Explicit --images override (e.g. a dev testing their own branch
        # build of one component) always wins, regardless of where the image
        # would otherwise come from - one override point covering all 10
        # components uniformly, not a Helm-values override for some and a
        # separate CLI flag for the two non-Helm ones (mongodb, mini-oidc).
        image = image_overrides[name]
        if fly.is_local_docker_image(image):
            # A bare local build tag (e.g. what `make up REBUILD=yes` /
            # docker-compose already produced, like wallet-backend-e2e-test:local)
            # - push it into this app's own registry.fly.io namespace so `-i`
            # below can deploy it like any other ref, with no manual `docker
            # tag`/`docker push`/`flyctl auth docker` from the developer.
            say(f"{name}: {image!r} is a local Docker image - pushing to registry.fly.io/{app}")
            image = fly.push_local_image(app, image)
    elif "image_from_values" in comp:
        image = extract_image(docs, comp["image_from_values"])
    else:
        image = comp["image"].format(mongo_version=mongo_version)

    # integrated registry layout (go-wallet-backend#431+): the registry is a
    # block of config.yaml, so there is no registry.yaml to mount or pass.
    registry_integrated = not (out_dir / "wallet-backend-registry.yaml").exists()

    public_ports = [p["internal"] for p in comp["ports"] if p["public"]]
    primary_public_port = public_ports[0] if public_ports else None

    toml_path = out_dir / f"{name}.fly.toml"
    process_cmd = {
        "pdp": "--config /main-config/config.yaml",
        "wallet-backend": ("--mode=all --config=/app/config.yaml"
                           + ("" if registry_integrated else " --registry-config=/app/registry.yaml")),
        # mongod binds 0.0.0.0 (IPv4) by default even with --bind_ip_all;
        # Fly's 6PN private network (`.internal` DNS) is IPv6-only, so other
        # apps get "connection refused" dialing it unless IPv6 is explicitly
        # enabled (off by default in mongod) - confirmed by checking
        # /proc/net/tcp{,6} on the machine itself: only tcp4 had a listener.
        "mongodb": "mongod --bind_ip_all --ipv6 --auth",
        # Same IPv6 reasoning as mongodb, no --auth (see deploy_args below -
        # this one deliberately isn't authenticated, unlike the main mongodb).
        "conformance-mongodb": "mongod --bind_ip_all --ipv6",
        # ENTRYPOINT [] in mini-oidc's Dockerfile - CMD must be the full
        # binary path (docker-compose.vc-services.yml's `command: ["/usr/local/bin/op"]`
        # for the same reason).
        "mini-oidc": "/usr/local/bin/op",
    }.get(name)
    # vc-registry builds a full in-memory slice of section_size (default 1M)
    # decoy docs before a single bulk InsertMany on first boot (empty status
    # list collection) - confirmed OOM-killed at the default 256MB machine
    # size (anon-rss >150MB and climbing). Also trimmed via
    # issuer.registry.tokenStatusLists.sectionSize in values-base.yaml, but bumping memory too
    # since other vc-services may have similar headroom needs under load.
    #
    # mongodb: the official image's docker-entrypoint.sh bootstraps
    # MONGO_INITDB_ROOT_USERNAME/PASSWORD by shelling out to `mongosh`
    # (Node.js-based, ~80MB RSS on its own) alongside mongod itself already
    # running - confirmed OOM-killed in a repeating loop at 256MB (`dmesg`:
    # "Out of memory: Killed process ... (mongosh)"), which silently never
    # let root-user creation complete. Not needed before mongo auth was added
    # (no entrypoint init logic runs at all with no MONGO_INITDB_ROOT_* set).
    #
    # conformance-server: a Java/Spring Boot app (the whole OpenID conformance
    # suite plus all its test modules) - confirmed OOM-killed at 256MB
    # (dmesg: "Out of memory: Killed process ... (java)", anon-rss >150MB
    # just from startup, before finishing Spring context init).
    # conformance-runner runs headless Chromium via Playwright to drive the
    # actual wallet UI - a real browser rendering real pages needs more than
    # the 256MB default (same OOM risk already hit and fixed for
    # conformance-server's JVM process).
    #
    # vc-verifier (zknative builds only, but memory_mb has no build-tag
    # awareness so this applies unconditionally): a Vega ZK verifier/prover
    # key decompresses to ~110MB on its own, before any of the native
    # NeutronNova-folding verify computation's own working memory -
    # confirmed OOM-killed at 256MB (dmesg: "Out of memory: Killed process
    # ... (vc_service)") mid-request, surfacing to the wallet only as a
    # opaque 502 with an empty body. Bumped 2048->4096 2026-08-27: a live
    # gdc Vega presentation still OOM-killed the whole process
    # (exit_code=137, oom_killed=true) at 2048MB after multiple prior
    # verify calls in the same process - shared-cpu-1x caps at 2048MB, so
    # this also needs 2 cpus (see the `cpus` param below) to unlock the
    # higher ceiling.
    memory_mb = {
        "vc-registry": 1024, "mongodb": 512, "conformance-server": 1024, "conformance-runner": 1024,
        "vc-verifier": 4096,
    }.get(name, 256)
    cpus = 2 if name == "vc-verifier" else 1
    tcp_passthrough_port = None
    if name == "conformance":
        # See CONFORMANCE_COMPONENTS: this image's baked-in nginx.conf
        # insists on terminating its own self-signed TLS on 8443 - the
        # normal [http_service] path (Fly forwards plain HTTP to
        # internal_port) doesn't apply here, so override what the generic
        # "public port -> http_service" computation above would otherwise do.
        primary_public_port = None
        tcp_passthrough_port = 8443
    write_fly_toml(toml_path, app, primary_public_port, region=region, process_cmd=process_cmd,
                    health_check_path=comp["checks"], memory_mb=memory_mb, cpus=cpus,
                    internal_check=comp.get("internal_check"), tcp_passthrough_port=tcp_passthrough_port,
                    # The volume mount for the storage apps. Regression note: the
                    # first release generated the toml WITHOUT this, so the volume
                    # existed but nothing used it and every deploy replaced the
                    # machine - fly.assert_volume_mounted() below now fails the deploy
                    # rather than letting that pass silently again.
                    mount=comp.get("mount"), autostart=not spec.scale_to_zero)

    deploy_args = ["deploy", "-a", app, "-c", str(toml_path), "-i", image,
                   "--ha=false", "--strategy", "immediate", "--yes"]

    volume = None
    if "mount" in comp:
        # Volume first: `fly deploy` does not create volumes, and a machine
        # that predates the mount cannot have one attached (see the helper).
        volume = fly.ensure_volume(app, comp["mount"]["volume"], region)
        fly.destroy_machines_without_mount(app)

    if name == "mongodb":
        # Not rotated once data exists: the volume keeps the data the root
        # user was created with (MONGO_INITDB_ROOT_* only applies to an EMPTY
        # /data/db), so the secret must stay what resolve_mongo_password()
        # found. A freshly CREATED volume is the exception and needs force:
        # an environment deployed before volumes existed still carries the
        # last run's rotated secret, which nothing knows any more - without
        # force, ensure_secret would keep it while every consumer gets the
        # new password, and Mongo auth would fail everywhere.
        fly.ensure_secret(app, "mongoRootPassword", mongo_password, force=bool(volume and volume.get("created")))
        deploy_args += [
            "--env", "MONGO_INITDB_ROOT_USERNAME=root",
            "--env", "MONGO_INITDB_ROOT_PASSWORD_FILE=/run/secrets/mongoRootPassword",
            "--file-secret", "/run/secrets/mongoRootPassword=mongoRootPassword",
        ]
    elif name == "mini-oidc":
        config_path = out_dir / "mini-oidc-config.yaml"
        config_path.write_text(mini_oidc_config(env, naming))
        for k, v in mini_oidc_env(naming).items():
            deploy_args += ["--env", f"{k}={v}"]
        deploy_args += ["--file-local", f"/etc/mini-oidc/configs/config.production.yaml={config_path}"]
        # mini-oidc reads one users file, baked into its image. An environment
        # with its own test users ships the whole file over it.
        users_path = resources.root / "fixtures" / "mini-oidc" / f"users-{env}.yaml"
        if users_path.exists():
            deploy_args += ["--file-local", f"/etc/mini-oidc/users.yaml={users_path}"]
    elif name == "vc-registry":
        deploy_args += _vc_service_files(ctx, app, "vc-registry", metadata=False)
    elif name == "vc-issuer":
        deploy_args += _vc_service_files(ctx, app, "vc-issuer", metadata=True)
    elif name == "vc-verifier":
        deploy_args += _vc_service_files(ctx, app, "vc-verifier", metadata=True, presentation_requests=True)
    elif name == "vc-apigw":
        deploy_args += _vc_service_files(ctx, app, "vc-apigw", metadata=True, bootstrapping=True)
    elif name == "pdp":
        # go-trust >= 0.25.0's image sets GT_HOST=0.0.0.0 GT_PORT=6001, and the environment beats the
        # config file: without these the PDP listens on 6001 while everything (config, health check,
        # wallet-backend and vc) addresses it on 8080. Found by running 0.25.0 with the rendered config.
        deploy_args += ["--env", "GT_HOST=0.0.0.0", "--env", "GT_PORT=8080",
                        "--file-local", f"/main-config/config.yaml={out_dir / 'pdp.yaml'}"]
    elif name == "wrpac-registrar":
        # Serves a siros-wrpac-tool deployment's published public/ directory
        # (docker-compose.wrpac.yml's shape): the LoTE, the TSL, the register,
        # the CRL and the status list, as static files behind the fly app's
        # own HTTPS - which is also the base URL burned into every issued
        # certificate at mint time (fixtures/make-wrpac-fixtures.sh).
        # Fly's --file-local takes FILES only, so every published file is
        # mounted individually into the nginx document root.
        registrar_dir = resources.root / "fixtures" / "wrpac-fly" / "deployment" / "public"
        if not (registrar_dir / "lote.json").exists():
            raise DeployError(
                f"{registrar_dir} does not exist or has no lote.json - run "
                "fixtures/make-wrpac-fixtures.sh first (it mints the deployment "
                "with --base-url https://" + naming.host("wrpac-registrar") + ")"
            )
        deploy_args += [
            "--file-local", f"/etc/nginx/conf.d/default.conf={resources.root / 'fixtures' / 'wrpac-registrar.conf'}",
        ]
        for published in sorted(registrar_dir.iterdir()):
            if published.is_file():
                deploy_args += ["--file-local", f"/usr/share/nginx/html/{published.name}={published}"]
    elif name in ("siros-verifier", "siros-verifier-ts12"):
        # The default fixture is shared by every environment; an environment
        # that needs its own verifier config (the WRPAC drill's intermediary
        # members, its request-signing WRPAC) points siros_verifier_fixture at
        # a sibling directory with the same file layout. The TS12 app (the
        # EC TS12 transaction-data verifier — a second siros-verifier-core
        # service, see components.py's SIROS_VERIFIER_TS12_COMPONENT) always
        # runs its own dedicated fixture.
        ts12 = name == "siros-verifier-ts12"
        fixture = resources.root / "fixtures" / (
            "siros-verifier-ts12" if ts12 else (spec.siros_verifier_fixture or "siros-verifier"))
        if not (fixture / "proxy.fly.toml").exists():
            raise DeployError(f"{fixture} has no proxy.fly.toml - fixtures/siros-verifier is the template")
        # Per-app naming for the persisted secrets and the least-privilege
        # mongo account: two verifier apps must never share a state key
        # (each seals its own flows) or a mongo account.
        suffix = "Ts12" if ts12 else ""
        mongo_user = "siros_verifier_ts12" if ts12 else "siros_verifier"
        fly.ensure_secret(app, "vcSigningKey", (pki_dir / "verifier_ec_private.pem").read_text())
        mongo_user_password = persistent_secret(out_dir, f"sirosVerifier{suffix}MongoPassword")
        ensure_siros_verifier_mongo_user(fly, naming, mongo_user_password, username=mongo_user)
        state_key = persistent_secret(out_dir, f"sirosVerifier{suffix}StateKey")
        previous_state_path = out_dir / f"sirosVerifier{suffix}PreviousStateKey"
        previous_state_key = previous_state_path.read_text().strip() if previous_state_path.exists() else state_key
        fly.import_secrets(app, {
            "SIROS_VERIFIER_STATE_KEY": state_key,
            "SIROS_VERIFIER_PREVIOUS_STATE_KEY": previous_state_key,
            "SIROS_VERIFIER_MONGODB_URI": f"mongodb://{mongo_user}:{mongo_user_password}@{naming.addr('mongodb')}/?authSource=admin",
        })
        deploy_args += [
            "--env", "TUNNELBANA_BIND=0.0.0.0:9001",
            "--env", f"SIROS_VERIFIER_BASE_URL={naming.url(name)}",
            "--env", f"SIROS_VERIFIER_OIDC_REDIRECT_URI={naming.url('mini-oidc')}/callback",
            "--env", f"SIROS_VERIFIER_PDP_ENDPOINT=http://{naming.addr('pdp')}/evaluation",
            "--file-local", f"/etc/siros-verifier/proxy.toml={fixture / 'proxy.fly.toml'}",
            "--file-local", f"/etc/siros-verifier/attributes.toml={fixture / 'attributes.toml'}",
            "--file-secret", "/pki/verifier_ec_private.pem=vcSigningKey",
            "--file-local", f"/pki/verifier_ec_chain.pem={pki_dir / 'verifier_ec_chain.pem'}",
        ]
        # The WRPAC drill fixture: the fronted RP's WRPRC + the registrar's
        # B.2 dataset (armed as the 472-2 s6.3.2.2 verifier_info members) and
        # the INTERMEDIARY's WRPAC key/chain (the request-signing pair - the
        # deployment IS the intermediary). Mounted only when the fixture
        # carries them, so the default environments are unchanged.
        for fixture_file, mount_path, secret in (
            ("wrprc.jwt", "/etc/siros-verifier/wrprc.jwt", None),
            ("verifier-info.json", "/etc/siros-verifier/verifier-info.json", None),
            ("request_key.pem", "/pki/request_key.pem", "wrpacRequestKey"),
            ("request_chain.pem", "/pki/request_chain.pem", None),
        ):
            path = fixture / fixture_file
            if not path.exists():
                continue
            if secret:
                fly.ensure_secret(app, secret, path.read_text())
                deploy_args += ["--file-secret", f"{mount_path}={secret}"]
            else:
                deploy_args += ["--file-local", f"{mount_path}={path}"]
    elif name == "siros-issuer":
        # The TS12 SCA issuer (siros-issuer-core, the Rust issuer): the
        # dedicated gdc instance. Config rendered from
        # fixtures/siros-issuer/config.fly.toml (the Rust issuer does no env
        # expansion of its own — every ${VAR} substituted here, the same
        # single-source-of-truth as _flow_core_config). The [catalog]
        # mirrors name the TS11 catalogue (registry.siros.org/schemas) —
        # NO local catalog files (the operator's rule: the VCTs come from
        # the catalogue, never vendored), so nothing of the catalog mounts.
        # The [signing] jwk_path wants a JWK (the service's parser): the
        # deploy converts the PKI private PEM to a JWK (same key, so the
        # x5chain matches) and mounts it as a secret.
        fly.ensure_secret(app, "scaIssuerJwk", _pem_to_jwk(pki_dir / "sca_issuer_ec_private.pem"))
        issuer_config_path = out_dir / "siros-issuer-config.toml"
        issuer_config_path.write_text(_siros_issuer_config(naming, resources))
        deploy_args += [
            "--file-local", f"/etc/siros-issuer/config.toml={issuer_config_path}",
            "--file-secret", "/etc/siros-issuer/signing.jwk=scaIssuerJwk",
            "--file-local", f"/etc/siros-issuer/sca_issuer_ec_chain.pem={pki_dir / 'sca_issuer_ec_chain.pem'}",
        ]
    elif name == "flow-core":
        # siros-flow-core (the general flow service): the additional
        # trusted verifier AND issuer — one app, one port. Its
        # presentation steps arm OID4VP requests signed by a DEDICATED
        # leaf (flow_ec*, SAN = this app's host — the wallet/PDP trust
        # that leaf, never the credential issuer's key); its embedded
        # issuer signs credentials with its own SEPARATE key
        # (flow_issuer_ec*). Both chain to the same per-environment
        # rootCA, so a wallet that already trusts this environment
        # trusts both.
        fixture = resources.root / "fixtures" / "flow-core"
        fly.ensure_secret(app, "flowVerifierKey", (pki_dir / "flow_ec_private.pem").read_text())
        fly.ensure_secret(app, "flowIssuerKey", (pki_dir / "flow_issuer_ec_private.pem").read_text())
        # The integrator key: the flow drives its own embedded issuer's
        # backend API with its own identity (auto-registered on the
        # embedded side); a fresh per-environment key, its public half
        # rides the rendered config.
        # The rendered config: the definitions ship in the image
        # (flows/ baked in); pdp points at THIS environment's go-trust
        # (naming.addr — the 6PN address, like siros-verifier's PDP
        # env); the embedded issuer's url/public_url is this app's own
        # public URL (one URL, resolves from wallet AND network).
        flow_config_path = out_dir / "flow-core.toml"
        flow_config_path.write_text(_flow_core_config(naming))
        deploy_args += [
            "--file-local", f"/etc/siros-flow/config.toml={flow_config_path}",
            "--file-secret", "/etc/siros-flow/signing.pem=flowVerifierKey",
            "--file-local", f"/etc/siros-flow/verifier-chain.pem={pki_dir / 'flow_ec_chain.pem'}",
            "--file-secret", "/etc/siros-flow/issuer-signing.pem=flowIssuerKey",
            # The embedded issuer's x5c (its credentials carry the chain —
            # what a trusting wallet/verifier resolves the issuer keys from).
            "--file-local", f"/etc/siros-flow/issuer-chain.pem={pki_dir / 'flow_issuer_ec_chain.pem'}",
            "--env", "FLOW_CORE_BIND=0.0.0.0:8080",
            "--env", f"FLOW_CORE_PUBLIC_URL={naming.url(name)}",
        ]
    elif name == "wallet-backend":
        deploy_args += [
            "--file-local", f"/app/config.yaml={out_dir / 'wallet-backend.yaml'}",
            *([] if registry_integrated else
              ["--file-local", f"/app/registry.yaml={out_dir / 'wallet-backend-registry.yaml'}"]),
            "--file-literal", "/vctms/.keep=ok",
        ]
        # /vctms is created but left empty. The chart's registry.yaml points
        # local_overrides at it and the registry provider refuses to start if
        # it's missing ("stat /vctms: no such file or directory"), so the
        # .keep above is load-bearing even though nothing else goes in: every
        # credential type this stack issues is now published by
        # registry.siros.org (demo-credentials#18 added the last holdout,
        # urn:eudi:pid:arf-1.8:1), and a local override would only shadow the
        # published copy with a stale one. --credential-registries drops
        # local_overrides entirely; the empty dir is harmless there.
        fly.ensure_secret(app, "jwtSecret", persistent_secret(out_dir, "jwtSecret"))
        fly.ensure_secret(app, "adminToken", persistent_secret(out_dir, "adminToken"))
        deploy_args += [
            "--file-secret", "/main-secrets/jwtSecret=jwtSecret",
            "--file-secret", "/main-secrets/adminToken=adminToken",
        ]
        # Wallet Provider Key Attestation signing identity (OID4VCI
        # "attestation" proof type) - private key is confidential (Fly
        # secret, like vc-registry's vcSigningKey); the leaf cert and rootCA
        # are public (--file-local, freshly written from pki_dir each deploy,
        # same as vc-registry's rootCA.crt/signing_ec_chain.pem). Chains to
        # the SAME per-environment rootCA vc-issuer/vc-verifier already trust
        # (fixtures/create-pki.sh generates it as one more identity off that
        # root), so a credential issuer that already trusts this
        # environment's rootCA gets a Key Attestation trust anchor for free.
        fly.ensure_secret(app, "walletProviderKey", (pki_dir / "wallet_provider_ec_private.pem").read_text())
        # Reuses this environment's EC signing key rather than minting a
        # separate identity: the AS signs its own access tokens, which nothing
        # outside the environment validates against a published chain.
        fly.ensure_secret(app, "asSigningKey", (pki_dir / "signing_ec_private.pem").read_text())
        deploy_args += [
            "--file-secret", "/main-secrets/walletProviderKey=walletProviderKey",
            # go-wallet-backend's built-in Authorization Server. The chart
            # renders as.signing_key_path=/as-cert/tls.key and
            # as.rules_dir=/as-rules from a cert-manager Certificate and a
            # ConfigMap; on Fly those are a secret and an uploaded file. A
            # missing signing key is fatal at startup, not a fall-back to the
            # image's baked-in rules.
            "--file-secret", "/as-cert/tls.key=asSigningKey",
            "--file-local", f"/main-config/walletProviderCert.pem={pki_dir / 'wallet_provider_ec.crt'}",
            "--file-local", f"/main-config/walletProviderCA.pem={pki_dir / 'rootCA.crt'}",
        ]
        for rules in sorted((out_dir / "as-rules").glob("*")):
            deploy_args += ["--file-local", f"/as-rules/{rules.name}={rules}"]
        for rules in sorted((out_dir / "assurance").glob("*")):
            deploy_args += ["--file-local", f"/etc/wallet/assurance/{rules.name}={rules}"]
    elif name == "wallet-proxy":
        conf_path = out_dir / "wallet-proxy.conf"
        conf_path.write_text(wallet_proxy_conf(env, naming, wmp_engine=("wmp-engine" in spec.images)))
        deploy_args += [
            "--file-local", f"/etc/nginx/conf.d/default.conf={conf_path}",
            "--file-local", f"/etc/nginx/well-known/assetlinks.json={assetlinks_path}",
        ]
    elif name == "wmp-engine":
        # The Rust WMP engine's deployment env (Config::from_env - see
        # docker-compose.wmp-engine.yml's local counterpart): trust through
        # wallet-backend's existing routes (its /v1/evaluate proxy, its AS's
        # JWKS), never its own PDP or trust stack. The AS issuer is the
        # wallet-proxy origin (render.py sets as.external_url to the same
        # proxy_url the AS signs its tokens' iss with), and every audience is
        # accepted (set-but-empty - the AS issues per client), exactly the
        # local overlay's shape.
        backend_http = naming.addr("wallet-backend", "http")
        # The proxy routes' TAC bearer: an AS-issued token with tac
        # covering r, minted from the environment's own AS signing key
        # (pki_dir, the same key wallet-backend's asSigningKey secret
        # came from - the JWKS verifies it). Minted once, cached as
        # enginePdpToken (a declared state file), staged as a plain env
        # var (flyctl secrets import: the value never lands on a command
        # line, and the engine reads ENGINE_PDP_TOKEN directly - the
        # base64/--file-secret path is for file-mounted secrets, not env
        # ones). A redeploy mints fresh (the cached token's exp may have
        # passed): the AS key is long-lived, the token is the deploy's.
        token = mint_engine_pdp_token(
            (pki_dir / "signing_ec_private.pem").read_text(),
            issuer=f"https://{naming.host('wallet-proxy')}",
        )
        (out_dir / "enginePdpToken").write_text(token)
        fly.import_secrets(app, {"ENGINE_PDP_TOKEN": token})
        deploy_args += [
            # [::] not 0.0.0.0: wallet-proxy reaches the engine at its
            # <app>.internal name, which resolves to the 6PN IPv6 address, and
            # an IPv4-only bind refuses it (nginx: connect() failed (111:
            # Connection refused) -> 502 on /wmp-engine/).
            "--env", "ENGINE_LISTEN_ADDR=[::]:8780",
            # Trust: the engine appends /v1/evaluate to this.
            "--env", f"ENGINE_PDP_URL=http://{backend_http}",
            # Bearer validation: the JWKS over 6PN, the issuer as the AS
            # stamps it (the proxy origin), every audience.
            "--env", f"ENGINE_AS_JWKS_URL=http://{backend_http}/auth/.well-known/jwks.json",
            "--env", f"ENGINE_AS_ISSUER=https://{naming.host('wallet-proxy')}",
            "--env", "ENGINE_AS_AUDIENCES=",
            # The 6PN dials are plain http.
            "--env", "ENGINE_ALLOW_PLAINTEXT=true",
            # Issue #77: the provider's public base URL - the invitation
            # endpoint's provider field (the counterparty's discovery
            # resolves against it) AND the endpoint's own config gate:
            # unset, POST /wmp/invitation answers -32601 "the invitation
            # endpoint is not configured" (found live 2026-11-20 - the
            # QR never created until this was set). The wallet-proxy's
            # /wmp-engine/ location IS the engine's public origin.
            "--env", f"ENGINE_PUBLIC_URL=https://{naming.host('wallet-proxy')}/wmp-engine",
            # Issue #72's diagnostic (the refusal-body log) rides the same
            # env block: the credential path's refusals name their body.
            "--env", "ENGINE_LOG_REFUSAL_BODIES=1",
            # W10 (engine-parity.md §8): this engine is the privacy-preserving
            # REMOTE one - consume tenant-bound tokens (the AS's pseudonymous
            # engine kind; the wallet's config.wmpTenantTokens selects it
            # client-side), so the engine's session store, KV flow registry
            # and logs attribute traffic to the tenant, never to a person.
            # User-bound backend tokens still validate (a session keys
            # tenant/subject) - only the attribution changes. The local
            # compose keeps the default user mode.
            "--env", "ENGINE_PRINCIPAL_MODE=tenant",
        ]
    elif name == "headless-holder":
        # The headless holder's deployment env (HolderConfig::from_env -
        # see Dockerfile.headless): the same trust through wallet-backend's
        # /v1/evaluate proxy as the wmp-engine, plus the consent PDP (the
        # same go-trust the engine's trust side reads - the design's "one
        # policy, one PDP"), the admin API on [::]:8781 (the relay's
        # drive surface), the store and WSCD under the volume, and the
        # relay the round's invite names (the join falls back to it when
        # the invite itself carries no relay).
        backend_http = naming.addr("wallet-backend", "http")
        deploy_args += [
            "--env", "HOLDER_LISTEN_ADDR=[::]:8780",
            "--env", "HOLDER_API_ADDR=[::]:8781",
            "--env", "HOLDER_STORE_PATH=/data/holder/store.json",
            "--env", "HOLDER_WSCD_PATH=/data/holder/wscd-keys.json",
            # The consent policy: go-trust's /v1/evaluate (the engine's
            # trust side AND the holder's disclosure decisions — the
            # same go-trust instance, the same rule corpus).
            # The consent policy goes DIRECT to the PDP (go-trust), not
            # through wallet-backend's /v1/evaluate proxy: that surface is
            # the TRUST evaluation's (its client validation demands
            # subject==resource — the consent query's holder-vs-claims split
            # 400s there, found live 2026-12-04). The holder hardcodes
            # {url}/v1/evaluate while go-trust serves /evaluation. From
            # holder v0.1.4 (wallet-core #190) the URL's #fragment names
            # the route: the fragment never goes on the wire, the request
            # lands on /evaluation. (v0.1.3 and older ignore the fragment
            # and need the path-plus-empty-fragment form; this pin and
            # gdc.yaml's headless-holder pin move together.)
            "--env", f"HOLDER_PDP_URL=http://{naming.addr('pdp', 'http')}#evaluation",
            # The engine's trust side: the same proxy shape the wmp-engine
            # reads (Config::from_env reads ENGINE_* for the embedded
            # engine-server's own PDP).
            "--env", f"ENGINE_PDP_URL=http://{backend_http}",
            # The participant this holder presents as (the org's EUID).
            # Set per environment via environments/<env>.yaml's
            # headless_holder_participant_id (the business-wallet design
            # P3: the ebcore:iso6523 form the EBW-OID document carries).
            # Empty means the holder's /status carries no participant —
            # the round operator sets it before the join.
            "--env", f"HOLDER_PARTICIPANT_ID={spec.headless_holder_participant_id}",
        ]
        # The standing amr policy (EC TS12 v1.0.1 §3.6): the factors this
        # deployment's custody and policy posture back, claimed by every
        # TS12 presentation's KB-JWT. Set per environment via
        # environments/<env>.yaml's headless_holder_amr_factors; empty
        # (the default) leaves the holder's TS12 presents refused
        # fail-closed — the holder claims no factor it cannot back.
        if spec.headless_holder_amr_factors:
            deploy_args += [
                "--env", f"HOLDER_AMR_FACTORS={spec.headless_holder_amr_factors}",
            ]
        # The proxy routes' TAC bearer — the same mint as wmp-engine's
        # (the holder's embedded engine evaluates verifier trust through
        # the same /v1/evaluate proxy; without it the call 401s and the
        # presentation flow dies at the verifier-trust step with a bare
        # -31006 — found live 2026-12-04: the wallet-backend's auth log
        # naming missing_or_malformed_bearer_token from the holder's IP,
        # with no evaluation ever reaching the PDP).
        token = mint_engine_pdp_token(
            (pki_dir / "signing_ec_private.pem").read_text(),
            issuer=f"https://{naming.host('wallet-proxy')}",
        )
        (out_dir / "enginePdpToken").write_text(token)
        # BOTH PDP callers ride the same bearer: the embedded engine's
        # trust evaluation (ENGINE_PDP_TOKEN) and the holder's own
        # disclosure-consent call (HOLDER_PDP_TOKEN) — the 13:10 live run
        # proved them two distinct paths: the trust call 200s with the
        # engine token while the consent call 401s (the holder's policy
        # path reads its own env, unset until this line).
        fly.import_secrets(app, {"ENGINE_PDP_TOKEN": token, "HOLDER_PDP_TOKEN": token})
        deploy_args += [
            # Bearer validation: the JWKS over 6PN, the issuer as the AS
            # stamps it (the proxy origin) — the same shape wmp-engine
            # reads (the embedded engine's Config::from_env).
            "--env", f"ENGINE_AS_JWKS_URL=http://{backend_http}/auth/.well-known/jwks.json",
        ]
    elif name == "wallet-frontend":
        conf_path = out_dir / "wallet-frontend.conf"
        conf_path.write_text(wallet_frontend_conf(env, conformance, naming, env_admin=spec.env_admin,
                                                 wmp_engine="core_remote" in spec.wallet_transport_list()))
        dashboard_path = out_dir / "wallet-frontend-dashboard.html"
        # Reuse the exact identities already wired into assetlinks_path
        # (generate_android_assets(), same merge as rp_origins) rather than
        # re-deriving them a second way that could drift out of sync.
        android_entries = json.loads(assetlinks_path.read_text())
        android_identities = {
            e["target"]["package_name"]: e["target"]["sha256_cert_fingerprints"] for e in android_entries
        }
        fe_data = extract_configmap_data(docs, "wallet-frontend-main")
        apple_app_ids = [a.strip() for a in fe_data.get("wellknownAppleAppIds", "").split(",") if a.strip()]
        conformance_url = naming.url("conformance") if conformance else None
        dashboard_path.write_text(
            wallet_frontend_dashboard_html(env, android_identities, apple_app_ids, conformance_url, naming=naming,
                                           env_admin=spec.env_admin))
        deploy_args += [
            "--file-local", f"/etc/nginx/conf.d/default.conf={conf_path}",
            "--file-local", f"/usr/share/nginx/startup.html={dashboard_path}",
        ]
        if spec.env_admin:
            # The Storage card - the very same file the local dashboard mounts.
            deploy_args += ["--file-local", f"/usr/share/nginx/storage-card.js={resources.root / 'dashboard' / 'storage-card.js'}"]
        deploy_args += _wallet_frontend_env(ctx, android_identities)
    elif name == "conformance-server":
        deploy_args += [
            "--env", f"BASE_URL={naming.url('conformance')}",
            "--env", f"MONGODB_HOST={naming.internal('conformance-mongodb')}",
            # Matches docker-compose.conformance.yml exactly - devmode means
            # no real OAuth login is needed, so these never actually get used.
            "--env", "SPRING_PROFILES_ACTIVE=",
            "--env", "FINTECHLABS_DEVMODE=true",
            "--env", "OIDC_GOOGLE_CLIENTID=google-client",
            "--env", "OIDC_GOOGLE_SECRET=google-secret",
            "--env", "OIDC_GITLAB_CLIENTID=gitlab-client",
            "--env", "OIDC_GITLAB_SECRET=gitlab-secret",
        ]
    elif name == "conformance":
        # conformance-suite-nginx's baked-in nginx.conf hardcodes
        # `proxy_pass http://server:8080` (no env var to retarget it -
        # confirmed via `docker run --entrypoint cat ... nginx.conf`) - "server"
        # isn't a real Fly hostname, so it's resolved via a /etc/hosts entry
        # instead, using conformance-server's actual 6PN IP (static proxy_pass
        # targets resolve via the system resolver at nginx startup, which
        # checks /etc/hosts before the image's own `resolver 127.0.0.11`
        # directive even applies - that directive only matters for
        # variable-based proxy_pass targets, not this static one).
        server_ip = fly.machine_private_ip(naming.app("conformance-server"))
        if not server_ip:
            raise DeployError(
                f"Could not determine {naming.app('conformance-server')}'s private IP - "
                "it must be deployed (and have a running machine) before 'conformance'."
            )
        hosts_path = out_dir / "conformance-hosts"
        hosts_path.write_text(f"{server_ip} server\n")
        deploy_args += ["--file-local", f"/etc/hosts={hosts_path}"]
    elif name == "env-admin":
        # sirosid-dev's own image (env-admin/Dockerfile). The pin comes from
        # values-fly.yaml like mini-oidc's; until the publish workflow has
        # pushed that tag (first release), or when testing a local change,
        # build it here and push into this app's registry.fly.io namespace -
        # the same path `IMAGES=<local tag>` already takes.
        if name not in image_overrides and not fly.image_pullable(image):
            say(f"env-admin: {image} is not pullable - building env-admin/Dockerfile locally instead")
            local_tag = "sirosid-env-admin:local"
            fly.docker("build", "-q", "-f", "env-admin/Dockerfile", "-t", local_tag, ".", cwd=resources.root)
            image = fly.push_local_image(app, local_tag)
            deploy_args[deploy_args.index("-i") + 1] = image
        # One app-scoped deploy token per Mongo consumer, minted fresh every
        # run: enough for the Machines API on that app, nothing else in the
        # org. Stored as ONE secret (a JSON map) so env-admin's config stays a
        # single file.
        consumers = [c for c in ["wallet-backend", "vc-registry", "vc-issuer", "vc-verifier", "vc-apigw"]]
        if conformance:
            consumers.append("conformance-server")
        tokens = {naming.app(c): fly.create_deploy_token(naming.app(c)) for c in consumers if fly.app_exists(naming.app(c))}
        fly.ensure_secret(app, "flyApiTokens", json.dumps(tokens), force=True)
        fly.ensure_secret(app, "envAdminToken", persistent_secret(out_dir, "adminToken"))
        fly.ensure_secret(app, "mongoUri",
                      f"mongodb://root:{mongo_password}@{naming.addr('mongodb')}/?authSource=admin",
                      force=True)
        deploy_args += [
            "--env", "ENV_ADMIN_PLATFORM=fly",
            "--env", f"ENV_ADMIN_ENV_NAME={env}",
            "--env", "ENV_ADMIN_TOKEN_FILE=/run/secrets/envAdminToken",
            "--env", "MONGO_URI_FILE=/run/secrets/mongoUri",
            "--env", "FLY_API_TOKENS_FILE=/run/secrets/flyApiTokens",
            # Every non-system database - this Mongo serves only this environment.
            "--env", "MONGO_DATABASES=*",
            "--env", "CONSUMERS=" + json.dumps([{"name": c, "target": naming.app(c)} for c in consumers]),
            # Bootstrap after a reset - the same three values
            # register_vc_services() uses at deploy time.
            "--env", f"ADMIN_URL={naming.url('wallet-proxy')}",
            "--env", f"ISSUER_URL={naming.url('vc-apigw')}",
            "--env", f"VERIFIER_URL={naming.url('vc-verifier')}",
            "--file-secret", "/run/secrets/envAdminToken=envAdminToken",
            "--file-secret", "/run/secrets/mongoUri=mongoUri",
            "--file-secret", "/run/secrets/flyApiTokens=flyApiTokens",
        ]
        if "siros-verifier" in spec.images:
            additional = [{"name": "SIROS Verifier", "url": naming.url("siros-verifier")}]
            deploy_args += ["--env", "ADDITIONAL_VERIFIERS=" + json.dumps(additional)]
    elif name == "conformance-runner":
        # Same FRONTEND_URL/ADMIN_URL/ADMIN_TOKEN values already printed in
        # main()'s "run sirosid-tests manually" summary block below - this
        # just automates the same thing sirosid-tests' own Makefile targets
        # do by hand, from the dashboard. ADMIN_TOKEN goes through
        # fly.ensure_secret() (becomes a real env var once set via `flyctl
        # secrets set`, same as jwtSecret/adminToken on wallet-backend) -
        # not --env, since it's a credential, not a plain URL.
        fly.ensure_secret(app, "ADMIN_TOKEN", persistent_secret(out_dir, "adminToken"))
        deploy_args += [
            "--env", f"CONFORMANCE_URL={naming.url('conformance')}",
            "--env", f"FRONTEND_URL={naming.url('wallet-frontend')}",
            "--env", f"ADMIN_URL={naming.url('wallet-proxy')}",
            # helpers/vc-services.ts's checkVCServicesHealth() (used by the
            # issuer/verifier specs) defaults to localhost:900x - meaningless
            # from inside a Fly machine. Override with 6PN .internal
            # addresses (reachable regardless of whether the target has a
            # public Fly URL too - vc-issuer doesn't, see COMPONENTS).
            # KNOWN BUG, left as-is on purpose: vc-issuer's HTTP API is on 8081
            # (naming.addr('vc-issuer')), not 8080. Fixing it changes the
            # conformance characterization golden, so it needs its own reviewed
            # change; conformance is refused in the single-machine layout.
            "--env", f"VC_ISSUER_URL=http://{naming.internal('vc-issuer')}:8080",
            "--env", f"VC_VERIFIER_URL=http://{naming.internal('vc-verifier')}:8080",
            "--env", f"VC_APIGW_URL=http://{naming.internal('vc-apigw')}:8080",
            # Conformance suite's self-signed cert - matches docker-compose.conformance.yml locally.
            "--env", "NODE_TLS_REJECT_UNAUTHORIZED=0",
        ]

    fly.deploy(deploy_args, cwd=resources.root)
    if "mount" in comp:
        fly.assert_volume_mounted(app, comp["mount"]["volume"])
    fly.ensure_running(app)

    if "internal_check" in comp:
        # Components with no public [http_service] (mongodb, vc-issuer, pdp,
        # wallet-backend) get no health check to block a plain `fly deploy`
        # on - it returns as soon as the machine reports "started," before
        # confirming the process inside is actually ready. The very next
        # component in COMPONENTS order calls several of these directly over
        # 6PN (vc-registry -> mongodb, vc-verifier/vc-apigw -> vc-issuer,
        # wallet-backend -> pdp, wallet-proxy -> wallet-backend), so wait for
        # write_fly_toml's machine-level check to actually report healthy
        # first (was a mongodb-only fixed sleep, generalized after a real
        # "connection refused" crash-loop was observed there once).
        fly.wait_for_checks(app)

    if primary_public_port is not None or tcp_passthrough_port is not None:
        say(f"{name}: {naming.url(name)}")


def _fresh_flow_integrator_jwk() -> str:
    """A fresh EC P-256 integrator key for flow-core (RFC 7523 shape,
    COMPLETE JWK — the public x/y members included: jose-rs signs from
    the file and demands them).

    One per environment, persisted under fixtures/rendered/fly-<env>/
    so a redeploy reuses it (the embedded issuer's client registry
    knows this key — rotating it silently would break the flow's own
    backend assertions).
    """
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
    import base64 as b64mod

    def b64u(b):
        return b64mod.urlsafe_b64encode(b).decode().rstrip("=")

    key = ec.generate_private_key(ec.SECP256R1())
    d = key.private_numbers().private_value.to_bytes(32, "big")
    point = key.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
    return json.dumps({
        "kty": "EC", "crv": "P-256",
        "d": b64u(d), "x": b64u(point[1:33]), "y": b64u(point[33:]),
        "kid": f"flow-integrator-{int(time.time())}", "alg": "ES256", "use": "sig",
    })


def _pem_to_jwk(pem_path: Path) -> str:
    """A PKCS8 EC private PEM as a JWK JSON string (node:crypto's native JWK
    export — jose imports keys non-extractable, so it cannot round-trip
    this). Deterministic: the same key every time, so no state file — the
    PEM is the state. (The realeyes deploy's helper, verbatim.)"""
    script = (
        "const { createPrivateKey } = require('node:crypto');\n"
        "const pem = require('node:fs').readFileSync(process.argv[1], 'utf8');\n"
        "const jwk = createPrivateKey(pem).export({ format: 'jwk' });\n"
        "jwk.kty = 'EC'; jwk.crv = 'P-256'; jwk.alg = 'ES256'; jwk.use = 'sig';\n"
        "process.stdout.write(JSON.stringify(jwk));\n"
    )
    result = subprocess.run(["node", "-e", script, str(pem_path)],
                           capture_output=True, text=True)
    if result.returncode != 0 or not result.stdout.strip().startswith("{"):
        raise DeployError(f"could not convert {pem_path} to a JWK: {result.stderr.strip()}")
    return result.stdout.strip()


def _siros_issuer_config(naming: Naming, resources: Resources) -> str:
    """Render fixtures/siros-issuer/config.fly.toml for one environment.

    The Rust issuer does no env expansion of its own (unlike the Rust
    verifier's proxy.toml), so every ${VAR} is substituted here, at deploy
    time — the same single-source-of-truth approach as _flow_core_config,
    keeping the fixture file as the editable shape.
    """
    values = {
        "SIROS_ISSUER_BASE_URL": naming.url("siros-issuer"),
        "SIROS_ISSUER_PDP_ENDPOINT": f"http://{naming.addr('pdp')}/evaluation",
        # The siros-status-service test instance (the operator's directive:
        # no status service bundled in the environment — the shared test
        # deployment). The SPLIT the real service's shape demands: the AS
        # (auth.t — the /token endpoint takes the RFC 7523 client
        # assertion) and the ingestion (api.t — the ingress-router fronts
        # the farm with the access-token bearer). Both verified live with a
        # throwaway-key probe: the token issued, the index allocated.
        "SIROS_ISSUER_STATUS_AS_URL": "https://auth.t.status.siros.org",
        "SIROS_ISSUER_STATUS_INGESTION_URL": "https://api.t.status.siros.org",
    }
    fixture = resources.root / "fixtures" / "siros-issuer" / "config.fly.toml"
    text = fixture.read_text()
    for var, value in values.items():
        text = text.replace("${" + var + "}", value)
    # Only the KNOWN keys must be gone: the template's own comments may
    # mention ${...} (its header explains the substitution), and a stray
    # in a comment is inert (the service does no expansion of its own).
    for var in values:
        if "${" + var + "}" in text:
            raise DeployError(f"siros-issuer config template still carries an unsubstituted ${{{var}}}")
    return text


def _flow_core_config(naming: Naming) -> str:
    """The flow-core config as this environment renders it.

    The service runs its shipped definitions (flows/ baked into the
    image — reviewed with the repo, not a deploy-time file); the PDP
    is this environment's own go-trust over the 6PN address (real
    trust, nothing disabled — the exact same decision surface the
    vc-verifier and siros-verifier consult); the embedded issuer
    serves on this app's public URL.
    """
    url = naming.url("flow-core")
    return f"""# Rendered by fly-up for the {naming.env} environment (deploy.py).

pdp = "http://{naming.addr('pdp')}/evaluation"

[service]
public_url = "{url}"

[definitions]
# The reviewed definitions baked into the image (flows/ in the repo —
# never a deploy-time file; the deployment selects the set by image
# choice, same as the suites).
dir = "/etc/siros-flow/flows"

[signing]
# The family's key shape: create-pki.sh's PKCS#8 EC P-256 PEM, mounted
# from the Fly secret (jwk_path would expect JWK JSON).
pem_path = "/etc/siros-flow/signing.pem"
cert_chain_path = "/etc/siros-flow/verifier-chain.pem"

# The token plugin the shipped flow 4 (token-sourced-attestation)
# references: the environment's asserting party. The mini-oidc mints a
# FRESH signing key every boot, so it can never be a static pin —
# discovery (jwks_uri, fetched + cached) is the only honest wiring.
[[plugins.token]]
name = "idp"
issuer = "{naming.url('mini-oidc')}"
jwks_uri = "{naming.url('mini-oidc')}/jwks"
audience = "{url}"

[issuer]
status_mode = "local"
# The integrator identity the flow's issuance steps present to the embedded
# issuer backend: the deployment's OWN URL — the identity the PDP whitelists
# as a pid-issuer. ONE deployment, ONE key: the integrator key IS the
# embedded issuer's credential-signing key (both roles are the same party —
# the deployment — so the PDP's entity-to-key binding, resolved from the
# issuer's own JWKS, matches the backend assertion's key).
integrator_id = "{naming.url('flow-core')}"
integrator_key_path = "/etc/siros-flow/issuer-signing.pem"

[embedded.issuer]
url = "{url}"

# The embedded issuer resolves its credential types from the SIROS
# registry (the environment's own source of truth — the same registry
# wallet-frontend loads its catalog from; EHIC and the PID generations
# are published there). The mirror is the FULL schemas.json endpoint —
# issuer-core appends only the pagination params.
[embedded.catalog]
mirrors = ["https://registry.siros.org/api/v1/schemas.json"]
refresh_seconds = 300

[embedded.signing]
# The PEM (create-pki.sh's shape) — the app detects the PEM header.
jwk_path = "/etc/siros-flow/issuer-signing.pem"
# The embedded issuer's x5c chain (its credentials carry it; a trusting
# wallet resolves the issuer keys from the leaf).
cert_chain_path = "/etc/siros-flow/issuer-chain.pem"

# The dev wallet client (LOCAL TEST ONLY — the suite-shaped fixture the
# conformance stacks register; the token endpoint demands client auth).
[embedded.authorization.clients.suite-wallet]
jwks = [{{ kty = "EC", x = "MpY3glbcq9njtQLM1hCREOrfQqPgOKyGOl7xkMwHsSI", y = "ZDT-zr7lt2R12MaFbXuapq4eXS5hprKjegb5yq3UlXE", crv = "P-256", kid = "test-client-key-1", alg = "ES256", use = "sig" }}]
allow_any_redirect_uri = false

[embedded.issuance]
credential_validity_seconds = 3600
"""


def register_vc_services(naming: Naming, admin_token: str, register, say=print, sleep=None, admin_url: str = "",
                         additional_verifiers: list = None):
    """Register this instance's vc-apigw and vc-verifier with wallet-backend's
    default tenant, through the caller's `register` callable (scripts/bootstrap.py
    in the CLI - the same code `make up` and env-admin's storage reset run, so the
    three cannot drift).

    Why it matters: PDP's whitelist governs who is TRUSTED to issue/verify; it
    does not populate the wallet's own list of available issuers/verifiers. An
    instance with nothing registered looks completely healthy and fails only when
    a user tries to add a credential.

    "Already registered" is the normal outcome of a redeploy, not a failure -
    `register` handles it. It retries for a while since wallet-proxy's public
    DNS/TLS can take a few seconds to become reachable right after its own deploy
    returns. Loud and fatal when it gives up: wallet-backend crash-looping while
    this ran once made registration silently do nothing and the deploy still
    reported success.
    """
    env = naming.env
    # admin_url: where wallet-backend's admin routes are reachable from HERE when
    # that is not the wallet-proxy host (a single-machine instance whose hostnames
    # are not in DNS yet still answers on <app>.fly.dev).
    proxy_url = admin_url or naming.url("wallet-proxy")
    apigw_url = naming.url("vc-apigw")
    verifier_url = naming.url("vc-verifier")
    last_err = None
    for _ in range(15):
        try:
            if additional_verifiers:
                summary = register(proxy_url, admin_token, apigw_url, verifier_url,
                                   additional_verifiers=additional_verifiers)
            else:
                summary = register(proxy_url, admin_token, apigw_url, verifier_url)
            say(f"vc-apigw ({apigw_url}): {summary['issuer']}; vc-verifier ({verifier_url}): {summary['verifier']}")
            for verifier in additional_verifiers or []:
                status = summary.get("additional_verifiers", {}).get(verifier["url"])
                say(f"{verifier['name']} ({verifier['url']}): {status}")
            return summary
        except RegistrationError as e:
            last_err = e
            (sleep or time.sleep)(4)
    raise DeployError(
        f"\nERROR: could not register VC services with wallet-backend after retries ({last_err}).\n"
        f"  The environment is deployed but the wallet may have NO issuers or verifiers, so signup and\n"
        f"  credential issuance will fail. Check wallet-backend is actually serving:\n"
        f"    flyctl logs -a {naming.app('wallet-backend')}\n"
        f"  then re-run the deploy (idempotent), or register by hand:\n"
        f"    python3 scripts/bootstrap.py --admin-url {proxy_url} --admin-token <adminToken> "
        f"--issuer-url {apigw_url} --verifier-url {verifier_url}")


def resolve_image(comp: dict, spec: InstanceSpec, docs: list, mongo_version: str) -> str:
    """The image a component would run: an explicit override, else the merged
    `images` values, else the component's own default."""
    name = comp["name"]
    if name in spec.images:
        return spec.images[name]
    if "image_from_values" in comp:
        return extract_image(docs, comp["image_from_values"])
    return comp["image"].format(mongo_version=mongo_version)


def deploy_order(components: list, conformance: bool, env_admin: bool = True) -> list:
    """Deploy order. There is no `depends_on` on Fly, so components go strictly in
    sequence and each `fly deploy` blocks until its machine is healthy.

    With conformance the three conformance apps are interleaved: they must exist
    before wallet-frontend (its nginx statically proxy_passes to
    conformance-server and conformance-runner, and a static target that does not
    resolve stops nginx starting AT ALL), env-admin goes after them (it mints a
    deploy token for conformance-server), and the public `conformance` nginx front
    goes last (it needs conformance-server's machine to look up its private IP).
    """
    if not env_admin:
        components = [c for c in components if c["name"] != "env-admin"]
    if not conformance:
        return list(components)
    non_frontend = [c for c in components if c["name"] not in ("wallet-frontend", "env-admin")]
    env_admin = [c for c in components if c["name"] == "env-admin"]
    frontend = [c for c in components if c["name"] == "wallet-frontend"]
    conf_before, conf_after = [], []
    for c in CONFORMANCE_COMPONENTS:
        (conf_after if c["name"] == "conformance" else conf_before).append(c)
    return non_frontend + conf_before + env_admin + frontend + conf_after


def deploy_instance(spec: InstanceSpec, fly: FlyClient, naming: Naming, resources: Resources, *,
                    chart_dir: Path = None, rendered_root: Path = None, identities: list = None,
                    components: list = None, register=None, progress=print,
                    render_only: bool = False, secrets_dir: Path = None) -> DeployResult:
    """Deploy the instance `spec` describes.

    identities: Android signing identities (from identities_from_entries or the
    CLI's local files); default is spec.android_apps alone. components: the
    registry to deploy, default built from the pins in values-fly.yaml.
    render_only: render config and resolve images, deploy nothing.
    secrets_dir: where the vc services' generated secrets (state.VC_SECRETS_DIR's
    files) are kept. Default: resources.rendered_secrets, the CLI's one directory
    shared by every target - right for a developer, wrong for a service, where
    resources are read-only and instances must not share secrets: a service
    passes <rendered_root>/fly-<env>/vc-secrets, which state.py saves.

    Idempotent: a redeploy reuses the state in rendered_root/fly-<env> (see
    state.py), creates nothing that exists and never rotates a generated secret.
    Raises DeployError; components that already deployed are left running (each
    is independently a working app; only the sequence is incomplete), and
    DeployError.deployed says which.
    """
    say = progress or (lambda msg: None)
    if not spec.region:
        raise DeployError("InstanceSpec.region is empty - resolve a region before deploying")
    env = naming.env
    rendered_root = Path(rendered_root) if rendered_root else resources.rendered
    out_dir = rendered_root / f"fly-{env}"
    out_dir.mkdir(parents=True, exist_ok=True)
    if identities is None:
        try:
            identities = identities_from_entries(spec.android_apps)
        except ValueError as e:
            raise DeployError(str(e)) from e
    if components is None:
        components = build_components(
            resources.image_pin("miniOidc", "ghcr.io/sirosfoundation/mini-oidc:0.0.4"),
            resources.image_pin("envAdmin", "ghcr.io/sirosfoundation/sirosid-env-admin:0.1.0"))
    components = with_optional_components(components, spec.images)

    # Persisted per environment: the Mongo volume's data was initialised with it
    # and MONGO_INITDB_ROOT_* never re-applies to a non-empty /data/db.
    mongo_password = resolve_mongo_password(fly, naming, out_dir, say)

    # siros-verifier-core uses the signing leaf's x509_hash as its client_id.
    # Generate/reuse the environment PKI before rendering the PDP whitelist so
    # a certificate reissue updates the trust identity atomically with the app.
    pki_dir = None
    trusted_verifiers = list(spec.trusted_verifiers)
    if any(n in spec.images for n in ("siros-verifier", "siros-verifier-ts12", "flow-core")):
        say("=== Generating per-environment PKI ===")
        pki_ctx = DeployContext(fly=fly, naming=naming, resources=resources, spec=spec, say=say,
                                docs=[], out_dir=out_dir, mongo_password=mongo_password)
        pki_dir = generate_pki(pki_ctx)
        # Both additional verifiers derive their x509_hash client
        # identity from their OWN dedicated leaf; the deploy computes
        # it (never hard-coded — reissuing a leaf changes it).
        if any(n in spec.images for n in ("siros-verifier", "siros-verifier-ts12")):
            # The TS12 verifier shares the siros-verifier's signing leaf,
            # so both apps answer for the SAME x509_hash identity.
            identity = x509_hash_identity(pki_dir / "verifier_ec.crt")
            if identity not in trusted_verifiers:
                trusted_verifiers.append(identity)
        if "flow-core" in spec.images:
            identity = x509_hash_identity(pki_dir / "flow_ec.crt")
            if identity not in trusted_verifiers:
                trusted_verifiers.append(identity)

    say(f"=== Rendering config for environment '{env}' ===")
    # docs is the full rendered manifest (not just wallet-backend/pdp) - reused
    # below for image refs, the mongo version and wallet-frontend's Android/iOS
    # wellknown values, instead of a second `helm template` call. Each identity's
    # own origin is added to wallet-backend's rp_origins (the server-side
    # WebAuthn accept-list) - NOT the same thing as assetlinks.json, generated
    # below; a debug/sideloaded build's passkeys need both.
    try:
        docs = render("fly", Path(chart_dir) if chart_dir else resources.chart_dir, env=env,
                      android_apk_key_hashes=[i["apk_key_hash"] for i in identities],
                      out_dir=rendered_root, mongo_password=mongo_password,
                      conformance=spec.conformance, extra_trusted_issuers=spec.trusted_issuers,
                      wallet_attestation=spec.wallet_attestation, extra_trusted_verifiers=trusted_verifiers,
                      extra_trusted_verifier_roots=spec.trusted_verifier_roots,
                      rical_provider_url=spec.rical_provider_url or None,
                      rical_root_certificate_pem=spec.rical_root_pem or None,
                      zk_circuits_sources=spec.zk_circuits_sources, dc_api_enable=spec.dc_api_enable,
                      credential_registries=spec.credential_registries, env_values=spec.values,
                      bbs_secret_key=spec.bbs_secret_key or None, naming=naming, resources=resources,
                      say=say, warn=say, secrets_dir=secrets_dir)
    except HelmError as e:
        raise DeployError(str(e)) from e
    mongo_version = extract_image(docs, "mongoCommunityVersion")
    all_components = deploy_order(components, spec.conformance, spec.env_admin)
    images = {c["name"]: resolve_image(c, spec, docs, mongo_version) for c in all_components}
    result = DeployResult(out_dir=out_dir, docs=docs, images=images, mongo_password=mongo_password)
    if render_only:
        result.rendered_only = True
        return result

    ctx = DeployContext(fly=fly, naming=naming, resources=resources, spec=spec, say=say, docs=docs,
                        mongo_version=mongo_version, out_dir=out_dir, mongo_password=mongo_password)
    if pki_dir is None:
        say("=== Generating per-environment PKI ===")
        pki_dir = generate_pki(ctx)
    ctx.pki_dir = pki_dir
    say("=== Generating Android assetlinks.json ===")
    # No separate iOS asset: wallet-frontend's own image generates its complete
    # apple-app-site-association from WELLKNOWN_APPLE_APPIDS (_wallet_frontend_env),
    # served at its own domain.
    ctx.assetlinks_path = generate_android_assets(ctx, identities)
    if spec.images:
        say(f"=== Image overrides for this environment: {spec.images} ===")

    say(f"=== Deploying {len(all_components)} apps to Fly (org: {fly.org}) ===")
    for comp in all_components:
        say(f"--- {comp['name']} ---")
        try:
            deploy_component(ctx, comp)
        except FlyDeployError as e:
            raise DeployError(f"Deploy failed at '{comp['name']}' (exit {e.returncode})", component=comp["name"],
                              deployed=result.deployed, returncode=e.returncode) from e
        except (FlyError, DeployError) as e:
            raise DeployError(str(e), component=comp["name"], deployed=result.deployed) from e
        result.deployed.append(comp["name"])

    result.admin_token = persistent_secret(out_dir, "adminToken")
    if register is not None:
        say("=== Registering VC services with wallet-backend's default tenant ===")
        additional = ([{"name": "SIROS Verifier", "url": naming.url("siros-verifier")}]
                      if "siros-verifier" in spec.images else None)
        if "siros-verifier-ts12" in spec.images:
            additional = (additional or []) + [
                {"name": "SIROS TS12 Verifier", "url": naming.url("siros-verifier-ts12")}]
        if "flow-core" in spec.images:
            additional = (additional or []) + [
                {"name": "SIROS Flow Core", "url": naming.url("flow-core")}]
        register_vc_services(naming, result.admin_token, register, say, additional_verifiers=additional)
    for comp in all_components:
        if any(p["public"] for p in comp["ports"]):
            result.urls[comp["name"]] = naming.url(comp["name"])
    return result
