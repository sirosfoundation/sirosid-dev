"""InstanceSpec - everything that distinguishes one sirosid-dev instance from
another, as plain data.

It holds CONTENT, never paths: a trusted-verifier root is the PEM text, not the
file it came from; the BBS key is the key, not `bbs_secret_key_file`. The CLI
(scripts/fly-up.py) reads those files and builds a spec; a service builds one
from a validated request. Either way the deploy code below it sees the same
thing and never touches a developer's disk to find out what to deploy.

`from_dict` is strict - an unknown key is an error, not ignored. That is
deliberate: the upstream chart silently ignoring unknown values keys produced
stacks that booted with the wrong config, and the same failure in a saved-config
format would be worse. `to_dict`/`from_dict` round-trip, which is what makes a
spec saveable.

What a spec does NOT decide: who may deploy what. Policy (image allowlists, URL
checks, quotas) belongs to the caller; `validate()` here only checks that the
spec is internally consistent.
"""
from dataclasses import dataclass, field, fields

from .naming import LAYOUT_APPS, LAYOUTS, Naming

# The wallet-frontend transports an environment may choose (wallet-frontend's
# ALLOWED_TRANSPORTS names): websocket (go-wallet-backend's engine),
# core_local (siros-wallet-core in the browser) and core_remote
# (siros-wallet-core's engine server, the wmp-engine component).
WALLET_TRANSPORTS = ("websocket", "core_local", "core_remote")

# Keys of InstanceSpec that carry a secret. Callers that log or persist a spec
# for display must use redacted().
SECRET_FIELDS = ("bbs_secret_key",)


@dataclass
class InstanceSpec:
    env: str
    # Fly region, already resolved (pinned or detected). "" means "caller has
    # not decided yet"; deploying needs a non-empty value.
    region: str = ""
    # component name -> image reference, overriding the pinned defaults.
    images: dict = field(default_factory=dict)
    conformance: bool = False
    wallet_attestation: bool = False
    trusted_issuers: list = field(default_factory=list)
    trusted_verifiers: list = field(default_factory=list)
    # PEM text of CA certificates merged into the PDP's root pool.
    trusted_verifier_roots: list = field(default_factory=list)
    zk_circuits_sources: list = field(default_factory=list)
    # RICAL reader-trust list: URL and the PEM of the cert that signs it. Both
    # or neither.
    rical_provider_url: str = ""
    rical_root_pem: str = ""
    # "", "true" or "false": overrides verifier.digital_credentials.enable.
    dc_api_enable: str = ""
    # The wallet-frontend's transports, comma-separated in order of
    # preference (e.g. "core_remote,core_local,websocket"): what
    # ALLOWED_TRANSPORTS and TRANSPORT_PREFERENCE are set to on deploy.
    # "" keeps the frontend's default (websocket). core_remote needs the
    # wmp-engine component (images: wmp-engine).
    wallet_transports: str = ""
    # The headless holder's participant id (the org's EUID,
    # ebcore:iso6523:...): what HOLDER_PARTICIPANT_ID is set to on deploy -
    # the identity the holder presents as (business-wallet design P3). ""
    # means the holder's /status carries no participant and the round
    # operator sets it before the join.
    headless_holder_participant_id: str = ""
    # The headless holder's standing amr policy (EC TS12 v1.0.1 §3.6):
    # comma-separated `category:method` pairs naming the factors the
    # deployment's custody and policy posture back — what
    # HOLDER_AMR_FACTORS is set to on deploy, claimed by every TS12
    # presentation's KB-JWT. "" (the default) is the unconfigured state:
    # the holder refuses every TS12 present fail-closed (it claims no
    # factor it cannot back). Any non-empty value must cover at least
    # two of §3.6's categories (knowledge/possession/inherence) — the
    # holder's own load-time parse refuses anything else.
    headless_holder_amr_factors: str = ""
    # Ordered; later registries override earlier ones for the same vct/doctype.
    credential_registries: list = field(default_factory=list)
    # "package=fingerprint" entries, as accepted by scripts/android_apps.py.
    android_apps: list = field(default_factory=list)
    # Free-form chart values deep-merged last (the escape hatch).
    values: dict = field(default_factory=dict)
    # The issuer's blind-BBS secret key. Secret: see SECRET_FIELDS.
    bbs_secret_key: str = ""
    # How this instance's apps and public hostnames are named (see naming.py).
    # The defaults are sirosid-dev's historical scheme. A hosted service sets
    # these itself and must not let a user's saved config choose them.
    app_prefix: str = "sirosid"
    host_pattern: str = "{app}.fly.dev"
    # Per-environment siros-verifier fixture directory (under fixtures/),
    # for environments whose verifier config differs from the shared default
    # (the WRPAC drill's intermediary deployment). Empty = the shared
    # fixtures/siros-verifier.
    siros_verifier_fixture: str = ""
    # Scale to zero as a unit. When set, no machine wakes itself on traffic: only
    # start_instance() brings the instance up (see lifecycle.py for why per-app
    # autostop cannot work for this stack). A hosted service sets this; the CLI
    # leaves it off, where every machine just stays running.
    scale_to_zero: bool = False
    # Deploy env-admin (the per-instance 'Clear all data' actor)? It needs one app-scoped
    # Fly deploy token per consumer, which an org-scoped credential cannot mint, so a hosted
    # service sets this False and resets an instance itself (ControlPlane.reset_instance).
    env_admin: bool = True
    # "apps" (one Fly app per component) or "single-machine" (one app, one
    # multi-container machine: sirosid_core/singlemachine.py). Platform-chosen.
    layout: str = LAYOUT_APPS
    # Single-machine only: give the app public IPs (<app>.fly.dev answers).
    # False for an instance reached only through a shared edge app that
    # fly-replays to it: no public IPs, the org's default network, and the front
    # nginx then trusts the edge's forwarded headers and refuses unknown hosts.
    public_ips: bool = True

    def wallet_transport_list(self) -> list:
        """wallet_transports as a list, in order of preference; [] when unset."""
        return [t.strip() for t in self.wallet_transports.split(",") if t.strip()]

    def naming(self) -> Naming:
        return Naming(self.env, app_prefix=self.app_prefix, host_pattern=self.host_pattern, layout=self.layout)

    def validate(self, known_components=None):
        """Raise ValueError if the spec contradicts itself. Does not apply policy."""
        problems = []
        if not self.env:
            problems.append("env is required")
        if bool(self.rical_provider_url) != bool(self.rical_root_pem):
            problems.append("rical_provider_url and rical_root_pem must both be set, or neither")
        if self.layout not in LAYOUTS:
            problems.append(f"layout must be one of {', '.join(LAYOUTS)}, got {self.layout!r}")
        if self.dc_api_enable not in ("", "true", "false"):
            problems.append(f"dc_api_enable must be '', 'true' or 'false', got {self.dc_api_enable!r}")
        transports = self.wallet_transport_list()
        unknown_transports = [t for t in transports if t not in WALLET_TRANSPORTS]
        if unknown_transports:
            problems.append(f"wallet_transports names unknown transport(s): {', '.join(unknown_transports)} "
                            f"(known: {', '.join(WALLET_TRANSPORTS)})")
        if "core_remote" in transports and known_components is not None and "wmp-engine" not in self.images:
            problems.append("wallet_transports core_remote needs the wmp-engine component (images: wmp-engine)")
        if "core_remote" in transports and self.layout != LAYOUT_APPS:
            problems.append("wallet_transports core_remote needs the apps layout (the single machine has no wmp-engine)")
        if known_components is not None:
            unknown = sorted(set(self.images) - set(known_components))
            if unknown:
                problems.append(f"images names unknown component(s): {', '.join(unknown)}")
        if problems:
            raise ValueError("invalid instance spec: " + "; ".join(problems))
        return self

    def to_dict(self, include_secrets=True):
        out = {f.name: getattr(self, f.name) for f in fields(self)}
        if not include_secrets:
            for k in SECRET_FIELDS:
                if out.get(k):
                    out[k] = "<redacted>"
        return out

    def redacted(self):
        return self.to_dict(include_secrets=False)

    @classmethod
    def from_dict(cls, data):
        if not isinstance(data, dict):
            raise ValueError(f"instance spec must be a mapping, got {type(data).__name__}")
        known = {f.name: f for f in fields(cls)}
        unknown = sorted(set(data) - set(known))
        if unknown:
            raise ValueError(f"unknown instance spec key(s): {', '.join(unknown)}")
        kinds = {"images": dict, "values": dict, "conformance": bool, "wallet_attestation": bool,
                 "trusted_issuers": list, "trusted_verifiers": list, "trusted_verifier_roots": list,
                 "zk_circuits_sources": list, "credential_registries": list, "android_apps": list,
                 "env": str, "region": str, "rical_provider_url": str, "rical_root_pem": str,
                 "dc_api_enable": str, "wallet_transports": str, "bbs_secret_key": str, "app_prefix": str, "host_pattern": str, "siros_verifier_fixture": str, "scale_to_zero": bool, "env_admin": bool,
                 "headless_holder_participant_id": str,
                 "headless_holder_amr_factors": str,
                 "layout": str, "public_ips": bool}
        for key, value in data.items():
            if not isinstance(value, kinds[key]):
                raise ValueError(f"instance spec key {key!r} must be {kinds[key].__name__}, "
                                 f"got {type(value).__name__}")
        spec = cls(**{k: (list(v) if isinstance(v, list) else dict(v) if isinstance(v, dict) else v)
                      for k, v in data.items()})
        return spec
