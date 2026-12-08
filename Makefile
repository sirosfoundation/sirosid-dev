# sirosid-dev Makefile
#
# Local development environment for SIROS ID wallet ecosystem.
#
# Quick Start:
#   make up               # Start default stack (go-trust allow-all PDP)
#   make up VC=1           # Add production-like VC services
#   make up PDP=deny       # Use deny-all PDP for negative testing
#   make up AS_RULES=baseline  # Test against the real AS SPOCP policy
#   make status            # Check service health
#   make down              # Stop all services

# Truthy value check: treat 1, yes, on, up as true
_truthy = $(filter 1 yes on up,$(1))

# Wallet display name
WALLET_NAME ?= SIROS ID (dev)

.PHONY: help setup up down logs status status-vc \
        ensure-conformance-hosts ensure-local-hosts fetch-golden-env \
        register-mocks register-vc-services clean show-branches show-images build-info pki \
        bbs-keys \
        render-helm-config vc-config-parity fly-up fly-down fly-stop fly-start fly-status \
        plan _print-compose-files storage-status storage-clear fly-storage-clear boot \
        datastore-token datastore-search datastore-upload \
	android-setup android-config android-up android-down android-full android-restart android-launch android-logs android-test \
	usb-android-setup usb-android-config usb-android-up usb-android-down usb-android-full usb-android-restart usb-android-launch usb-android-logs usb-android-status usb-android-test \
	usb-android-test-wsca \
	usb-android-conformance publish-conformance-results \
	tunnel tunnel-stop tunnel-status restart-with-tunnels ensure-tunnels

# =============================================================================
# Configuration
# =============================================================================

# GitHub org - https, not ssh: works in CI (no ssh creds/agent there) as well
# as local dev, for cloning these public sibling repos with zero auth.
# Override to an ssh remote if you need push access to a sibling clone.
GITHUB_ORG ?= https://github.com/sirosfoundation

# Workspace paths - defaults assume sibling directories
FRONTEND_PATH ?= ../wallet-frontend
BACKEND_PATH ?= ../go-wallet-backend
WALLET_CORE_PATH ?= ../siros-wallet-core
FACETEC_PATH ?= ../facetec-api
GO_TRUST_PATH ?= ../go-trust
CHART_PATH ?= chart

# Docker compose files
PRIMARY_COMPOSE := docker-compose.test.yml
GO_TRUST_COMPOSE := docker-compose.go-trust.yml
GO_TRUST_ALLOW_COMPOSE := docker-compose.go-trust-allow.yml
GO_TRUST_WHITELIST_COMPOSE := docker-compose.go-trust-whitelist.yml
GO_TRUST_DENY_COMPOSE := docker-compose.go-trust-deny.yml
HELM_CONFIG_COMPOSE := docker-compose.helm-config.yml
AS_RULES_BASELINE_COMPOSE := docker-compose.as-rules-baseline.yml
VC_SERVICES_COMPOSE := docker-compose.vc-services.yml
SIROS_VERIFIER_COMPOSE := docker-compose.siros-verifier.yml
MONGODB_COMPOSE := docker-compose.mongodb.yml
VC_GO_TRUST_COMPOSE := docker-compose.vc-go-trust.yml
CONFORMANCE_COMPOSE := docker-compose.conformance.yml
HTTP_TRANSPORT_COMPOSE := docker-compose.http-transport.yml
WMP_TRANSPORT_COMPOSE := docker-compose.wmp-transport.yml
WMP_ENGINE_COMPOSE := docker-compose.wmp-engine.yml
R2PS_COMPOSE := docker-compose.r2ps.yml
DOMAIN_COMPOSE := docker-compose.domain.yml
TUNNEL_COMPOSE := docker-compose.tunnel.yml
FACETEC_COMPOSE := docker-compose.facetec.yml
GOLDEN_COMPOSE := docker-compose.golden.yml
GOLDEN_GO_TRUST_COMPOSE := docker-compose.golden-go-trust.yml
GOLDEN_VC_COMPOSE := docker-compose.golden-vc.yml

# Stack options (override on command line)
# Credential type metadata source.
#
#   vendored  (default, today) - each scope resolves its VCTM/MDDL from a
#             document in fixtures/vc-metadata, rendered into the chart's
#             vctms ConfigMap and mounted into vc-issuer/vc-apigw/vc-verifier.
#   external  - scopes resolve by identifier (vct for sd-jwt, doctype for
#             mso_mdoc) from a TS11 registry instead, and wallet-backend's own
#             VCTM registry reads the same list. Nothing is vendored.
#
# Opt-in while both paths are supported; the intent is to invert this once
# external is the proven default. Honored identically by `make up` and
# `make fly-up`.
REGISTRY ?= vendored

# Ordered, comma-separated list of TS11 registries. Later entries override
# earlier ones for the same vct/doctype, which is how a deployment-local
# registry extends or overrides a shared upstream one. Mirrors within a single
# registry are raced (first hit wins); distinct registries are not.
CREDENTIAL_REGISTRIES ?= https://registry.siros.org

_REGISTRY_EXTERNAL := $(filter external,$(REGISTRY))
ifeq ($(REGISTRY),vendored)
  _REGISTRY_LABEL := vendored (fixtures/vc-metadata)
else ifeq ($(REGISTRY),external)
  _REGISTRY_LABEL := external ($(CREDENTIAL_REGISTRIES))
else
  $(error Unknown REGISTRY mode '$(REGISTRY)'. Use: vendored, external)
endif

PDP ?= allow
AS_RULES ?= allow-all
VC ?=
# Verifier implementation when VC services are enabled: upstream vc or siros-verifier-core.
VERIFIER_IMPL ?= vc
export VERIFIER_CORE_PATH ?= ../siros-verifier-core
TRANSPORT ?=
WMP_ENGINE ?=
CONFORMANCE ?=
R2PS ?=
DOMAIN ?=
TUNNELS ?=
GOLDEN ?=
REBUILD ?=
FACETEC ?=
# W3C Digital Credentials API on the verifier. Off by default: the verifier's
# UI only attempts navigator.credentials.get() when this is on, and the
# browser can only answer that if something is registered as a credential
# provider - i.e. wallet-companion is installed. On a plain browser setup
# that's a dead end reached before the QR/redirect path is offered, so it
# only makes sense to opt in.
DC_API ?= no

# environments/<name>.yaml may carry a `local:` block with defaults for the
# options above (see scripts/stack.py). Applied here as plain assignments,
# which is exactly the precedence wanted: a make variable given on the
# command line can never be overridden by a makefile assignment, so
# `make up ENV=alice PDP=deny` still wins over the file's pdp: helm.
ifneq ($(ENV),)
  # stack.py is silent for a missing file or one without a local: block, and
  # prints a one-line diagnostic + exits 1 for an invalid key - so stderr is
  # left alone (a redirect would turn "your defaults were ignored" into a
  # silent no-op) and a rejected file stops the build here.
  _ENV_LOCAL_DEFAULTS := $(shell python3 scripts/stack.py make-args --env "$(ENV)" --file-only)
  ifneq ($(.SHELLSTATUS),0)
    $(error environments/$(ENV).yaml has an invalid local: block (see above))
  endif
  $(foreach kv,$(_ENV_LOCAL_DEFAULTS),$(eval $(kv)))
endif

# Golden release configuration
GOLDEN_RELEASES_URL := https://raw.githubusercontent.com/sirosfoundation/siros-conformance/main/golden-releases.yaml
GOLDEN_RELEASES_CACHE := .golden-releases.yaml

# Host for URL construction (localhost or DOMAIN if set)
_HOST := $(if $(DOMAIN),$(DOMAIN),localhost)

# Service URLs (published for use by sirosid-tests)
export FRONTEND_URL ?= http://$(_HOST):3000
export BACKEND_URL ?= http://$(_HOST):8080
export ENGINE_URL ?= http://$(_HOST):8082
export ADMIN_URL ?= http://$(_HOST):8081
export MOCK_VERIFIER_URL ?= http://$(_HOST):9011
export MOCK_PDP_URL ?= http://$(_HOST):9081
export VCTM_REGISTRY_URL ?= http://$(_HOST):8080/registry
export FACETEC_API_URL ?= http://$(_HOST):8085

# R2PS service URLs
export R2PS_URL ?= http://$(_HOST):8443
export R2PS_ADMIN_URL ?= http://$(_HOST):8444
export R2PS_ADMIN_DEV_TOKEN ?= r2ps-e2e-dev-token-for-testing-only

# VC Services URLs (external, for health checks from host)
export VC_ISSUER_URL ?= http://$(_HOST):9000
export VC_VERIFIER_URL ?= http://$(_HOST):9001
export VC_APIGW_URL ?= http://$(_HOST):9003
export VC_REGISTRY_URL ?= http://$(_HOST):9004
# VC Services URLs (internal, for container-to-container registration)
VC_APIGW_INTERNAL_URL ?= http://vc-apigw:8080
VC_VERIFIER_INTERNAL_URL ?= http://vc-verifier:8080

# vc-apigw's public identity for plain `make up VC=yes` (no TUNNELS/CONFORMANCE).
#
# vc's apigw derives EVERY endpoint it advertises - credential_issuer,
# authorization_endpoint, token_endpoint, credential_endpoint, jwks_uri, PAR -
# from one config value (APIGW.PublicURL; see vc/internal/apigw/apiv1/client.go
# and vc/pkg/oauth2/metadata_generator.go). There's no separate knob for the
# browser-facing authorization_endpoint, so that single value has to be
# reachable BOTH from inside the compose network (wallet-backend resolving
# issuer metadata, exchanging the token, fetching the credential) AND from the
# host browser (the OAuth /authorize redirect is a real browser navigation).
#
# "vc-apigw:8080" only satisfies the first (browser: DNS failure) and
# "localhost:9003" only the second (containers: localhost is the container
# itself). The Docker bridge gateway + vc-apigw's published port satisfies
# both, since the gateway address is the host and 9003 is bound on 0.0.0.0 -
# the same trick fixtures/wallet-proxy.conf already documents for reaching the
# issuer from a physical Android device. TUNNELS=yes/CONFORMANCE=yes don't use
# this: each supplies its own genuinely public identity (tunnel URL, vc-proxy).
#
# The address is a *.localhost name carried by a docker network alias, NOT the
# bridge-gateway IP an earlier version of this used. Routing the browser hop
# through a host-published port made correctness depend on the daemon's default
# publish address: a host with `"ip": "127.0.0.1"` in daemon.json binds
# 9003 on loopback only, so a container dialling <gateway>:9003 gets an instant
# "connection refused" while the host's own curl succeeds - confirmed live on a
# second dev machine. The alias avoids the host round-trip entirely:
#   - containers: docker's embedded DNS resolves the alias to apigw's container
#     IP, so nothing traverses a published port and the daemon's bind address
#     is irrelevant.
#   - host browser: *.localhost resolves to 127.0.0.1 (RFC 6761) and hits the
#     published port. `ensure-local-hosts` below adds an /etc/hosts entry on the
#     machines whose resolver doesn't do this on its own (glibc getaddrinfo
#     doesn't; Chrome/Firefox/systemd-resolved do).
# This is why apigw's published and in-container ports must be the same number
# (9003:9003, with api_server.addr repointed in the generated config): one URL
# carries one port, and both sides have to be able to use it.
VC_APIGW_PORT ?= 9003
VC_APIGW_PUBLIC_URL ?= http://vc-apigw.localhost:$(VC_APIGW_PORT)

# vc-verifier needs the identical treatment, for the identical reason: an
# OpenID4VP presentation redirect sends the BROWSER to the verifier, while
# wallet-backend reaches it over the compose network. The base config splits
# these the wrong way round - verifier.public_url is "http://localhost:9001"
# (browser-only) while register-vc-services registers "http://vc-verifier:8080"
# (container-only) - so whichever one a given hop used, the other was broken.
# Must track wallet-frontend's BASE_PATH (docker-compose.test.yml): the wallet's
# routes, including the cb route the verifier links to, live under it.
WALLET_BASE_PATH ?= /id/default/

VC_VERIFIER_PORT ?= 9001
VC_VERIFIER_PUBLIC_URL ?= http://vc-verifier.localhost:$(VC_VERIFIER_PORT)

# mini-oidc (the IdP behind apigw's auth_providers.oidc, i.e. every
# authorization_code scope: pid/pid_1_5/pid_1_8/ehic/diploma) needs the same
# dual-reachable treatment for the same reason: the browser is redirected to
# its /authorize page, while vc-apigw does OIDC discovery against it
# server-side - and the issuer it advertises in its discovery document must
# equal the issuer_url apigw was configured with, or the flow fails issuer
# validation. Its compose default (http://mini-oidc:9005) is container-only.
# docker-compose.android*.yml still override ISSUER on the service itself for
# Waydroid, so those paths are unaffected. Same *.localhost alias mechanism as
# VC_APIGW_PUBLIC_URL above; mini-oidc already publishes 9005:9005 and 9006:9006,
# so its ports are aligned as-is and only the alias is needed.
export MINI_OIDC_ISSUER ?= http://mini-oidc.localhost:9005
export MINI_OIDC_RP_URL ?= http://mini-oidc-rp.localhost:9006

# mini-oidc is the ONLY local-stack image pulled from a registry rather than
# built from a sibling checkout, so it's the only one that can silently differ
# between two developers sitting on the same sirosid-dev commit: its compose
# default was an unpinned `:main`, and Docker never re-pulls a floating tag it
# has already cached. Two machines whose last pull happened months apart then
# run different binaries with no visible sign of it - which is exactly how a
# credential type that issues fine on one box fails at /credential on another.
#
# The pin is read out of values-fly.yaml rather than duplicated here, so the
# local stack and every Fly environment always run the identical build. That
# file already exists to be the single home for image pins (see its
# images.miniOidc comment); a second copy in this Makefile would just be the
# next thing to drift.
_MINI_OIDC_PIN := $(shell sed -n 's/^[[:space:]]*miniOidc:.*:\(.*\)".*/\1/p' values-fly.yaml 2>/dev/null)
export MINI_OIDC_VERSION ?= $(_MINI_OIDC_PIN)
export GO_TRUST_ALLOW_URL ?= http://$(_HOST):9095
export GO_TRUST_WHITELIST_URL ?= http://$(_HOST):9096
export GO_TRUST_DENY_URL ?= http://$(_HOST):9097

export ADMIN_TOKEN ?= e2e-test-admin-token-for-testing-purposes-only
# PDP=helm mounts a generated secret (fixtures/rendered-secrets/adminToken,
# render-helm-config.py's gen_secret) into wallet-backend instead of the fixed
# value above - so anything talking to the admin API on the developer's
# behalf (register-vc-services, env-admin) has to use that one in helm mode.
ifeq ($(PDP),helm)
  _EFFECTIVE_ADMIN_TOKEN = $(shell cat fixtures/rendered-secrets/adminToken 2>/dev/null || echo "$(ADMIN_TOKEN)")
else
  _EFFECTIVE_ADMIN_TOKEN = $(ADMIN_TOKEN)
endif
export ENV_ADMIN_TOKEN = $(_EFFECTIVE_ADMIN_TOKEN)
export ENV_ADMIN_ENV_NAME = $(if $(ENV),$(ENV),local)
# generate-build-info.py embeds this in build-info.json so the dashboard's
# "Clear all data" button can skip the token prompt. build-info.json is served
# by the frontend's nginx, which under TUNNELS=yes or DOMAIN=... is reachable
# from outside this machine - and /_admin/ is proxied right next to it, so
# the embedded token would let anyone holding the URL wipe the environment.
# Only hand the token over when the stack is loopback-only.
ifeq ($(call _truthy,$(TUNNELS))$(DOMAIN),)
  export BUILD_INFO_ADMIN_TOKEN = $(_EFFECTIVE_ADMIN_TOKEN)
endif
# What env-admin re-registers with wallet-backend after a storage reset -
# the same identities register-vc-services uses (TUNNELS=yes swaps in the
# tunnel URLs inside `up`, where .env.tunnel is sourced).
export ENV_ADMIN_ISSUER_URL ?= $(VC_APIGW_PUBLIC_URL)
export ENV_ADMIN_VERIFIER_URL ?= $(VC_VERIFIER_PUBLIC_URL)

# Colors for output
GREEN := \033[0;32m
YELLOW := \033[0;33m
RED := \033[0;31m
NC := \033[0m

# =============================================================================
# Compose file list builder
# =============================================================================
# Build the list of compose files based on PDP, VC, TRANSPORT, CONFORMANCE

COMPOSE_FILES := -f $(PRIMARY_COMPOSE)

# PDP selection
ifeq ($(PDP),allow)
  COMPOSE_FILES += -f $(GO_TRUST_COMPOSE) -f $(GO_TRUST_ALLOW_COMPOSE)
  _PDP_LABEL := go-trust allow-all
else ifeq ($(PDP),whitelist)
  COMPOSE_FILES += -f $(GO_TRUST_COMPOSE) -f $(GO_TRUST_WHITELIST_COMPOSE)
  _PDP_LABEL := go-trust whitelist
else ifeq ($(PDP),deny)
  COMPOSE_FILES += -f $(GO_TRUST_COMPOSE) -f $(GO_TRUST_DENY_COMPOSE)
  _PDP_LABEL := go-trust deny-all
else ifeq ($(PDP),mock)
  _PDP_LABEL := mock-trust-pdp
else ifeq ($(PDP),helm)
  # wallet-backend + PDP config rendered from this repo's chart/
  # (see scripts/render-helm-config.py) instead of hand-maintained env vars /
  # CLI flags. Transitional/opt-in step towards removing the latter entirely.
  COMPOSE_FILES += -f $(HELM_CONFIG_COMPOSE)
  _PDP_LABEL := go-trust (helm-rendered config)
else
  $(error Unknown PDP mode '$(PDP)'. Use: allow, whitelist, deny, mock, helm)
endif

# AS (Authorization Server) SPOCP rules. Default is allow-all
# (fixtures/as-rules/allow-all.rules) - `make up`'s job is to give every
# other feature a working AS out of the box, not to exercise the AS
# ruleset. AS_RULES=baseline swaps in go-wallet-backend's own real baseline
# policy (rules/default.rules) instead, for directly testing AS rule
# behavior - see docker-compose.as-rules-baseline.yml. Appended after the
# PDP block above so it always applies last, regardless of PDP mode
# (including PDP=helm's `environment: !override`).
ifeq ($(AS_RULES),allow-all)
  _AS_RULES_LABEL := allow-all (fixtures/as-rules) - default
else ifeq ($(AS_RULES),baseline)
  COMPOSE_FILES += -f $(AS_RULES_BASELINE_COMPOSE)
  _AS_RULES_LABEL := go-wallet-backend baseline (rules/default.rules) - AS ruleset testing
else
  $(error Unknown AS_RULES mode '$(AS_RULES)'. Use: allow-all, baseline)
endif

# VC services
ifneq ($(call _truthy,$(VC)),)
  COMPOSE_FILES += -f $(VC_SERVICES_COMPOSE)
  # Note: vc-go-trust.yml is intentionally NOT included here.
  # go-trust services (allow/deny/whitelist) are already provided by
  # docker-compose.go-trust.yml via the PDP selection above. Adding
  # vc-go-trust.yml alongside go-trust.yml redefines the same services
  # with different container_name values, which breaks Docker Compose
  # validation on macOS Docker Desktop.
  _VC_LABEL := yes
else
  _VC_LABEL := no
endif

# Select the verifier implementation without changing the default VC stack.
ifeq ($(VERIFIER_IMPL),siros)
  ifneq ($(call _truthy,$(VC)),)
    ifneq ($(PDP),allow)
      $(error VERIFIER_IMPL=siros currently requires PDP=allow)
    endif
    COMPOSE_FILES += -f $(SIROS_VERIFIER_COMPOSE)
  else
    $(error VERIFIER_IMPL=siros requires VC=yes)
  endif
else ifneq ($(VERIFIER_IMPL),vc)
  $(error Unknown VERIFIER_IMPL '$(VERIFIER_IMPL)'. Use: vc, siros)
endif

# facetec-api (FaceTec SDK <-> vc issuer bridge). Requires VC services for
# credential issuance via vc-apigw, so it implies VC=yes.
ifneq ($(call _truthy,$(FACETEC)),)
  # Set VC itself, not just the compose file: `up`'s VC pre-flight (config
  # render from the chart, gobuild image, PKI) is gated on $(VC), and without
  # it FACETEC=yes ran the vc services on stale or missing rendered config.
  VC := yes
  ifeq ($(findstring $(VC_SERVICES_COMPOSE),$(COMPOSE_FILES)),)
    COMPOSE_FILES += -f $(VC_SERVICES_COMPOSE)
    _VC_LABEL := yes (via facetec)
  endif
  COMPOSE_FILES += -f $(FACETEC_COMPOSE)
  _FACETEC_LABEL := yes
else
  _FACETEC_LABEL := no
endif

# Transport override
ifeq ($(TRANSPORT),wmp)
  COMPOSE_FILES += -f $(WMP_TRANSPORT_COMPOSE)
  _TRANSPORT_LABEL := WMP (JSON-RPC+SSE)
else ifeq ($(TRANSPORT),http)
  COMPOSE_FILES += -f $(HTTP_TRANSPORT_COMPOSE)
  _TRANSPORT_LABEL := HTTP proxy (deprecated)
else
  _TRANSPORT_LABEL := WebSocket (default)
endif

# The Rust WMP engine (siros-wallet-core) as a NEW engine endpoint beside
# the Go engine - the drop-in cloud engine for the native SDKs' remote
# mode. Nothing about wallet-backend changes (docker-compose.wmp-engine.yml).
ifneq ($(call _truthy,$(WMP_ENGINE)),)
  COMPOSE_FILES += -f $(WMP_ENGINE_COMPOSE)
  _WMP_ENGINE_LABEL := siros-wallet-core (WMP over HTTP+SSE, :8780)
else
  _WMP_ENGINE_LABEL := no (WMP_ENGINE=yes to add the Rust engine)
endif

# Conformance suite (implies VC + allow)
ifneq ($(call _truthy,$(CONFORMANCE)),)
  # Ensure required overlays are present
  ifeq ($(findstring $(VC_SERVICES_COMPOSE),$(COMPOSE_FILES)),)
    COMPOSE_FILES += -f $(VC_SERVICES_COMPOSE)
  endif
  ifeq ($(findstring $(VC_GO_TRUST_COMPOSE),$(COMPOSE_FILES)),)
    COMPOSE_FILES += -f $(VC_GO_TRUST_COMPOSE)
  endif
  COMPOSE_FILES += -f $(CONFORMANCE_COMPOSE)
  _CONFORMANCE_LABEL := yes
else
  _CONFORMANCE_LABEL := no
endif

# R2PS services (WSCD/WSCA via SoftHSM2)
ifneq ($(call _truthy,$(R2PS)),)
  COMPOSE_FILES += -f $(R2PS_COMPOSE)
  _R2PS_LABEL := yes
else
  _R2PS_LABEL := no
endif

# Custom domain (replaces localhost for mobile device access)
ifneq ($(DOMAIN),)
  COMPOSE_FILES += -f $(DOMAIN_COMPOSE)
  export DOMAIN
  _DOMAIN_LABEL := $(DOMAIN)
else
  _DOMAIN_LABEL := localhost (default)
endif

# Cloudflare quick tunnels (host-managed, not container-managed)
ifneq ($(call _truthy,$(TUNNELS)),)
	COMPOSE_FILES += -f $(TUNNEL_COMPOSE)
	_TUNNELS_LABEL := yes
	# The vc services need no compose overlay of their own under TUNNELS any
	# more: render-helm-config reads .env.tunnel and feeds the tunnel hosts to
	# the chart as `hostnames:`, so every one of them advertises a reachable
	# URL. The old overlay mounted a pre-patched config onto vc-apigw and
	# vc-issuer only, which silently left vc-verifier on localhost URLs.
	ifneq ($(findstring $(VC_SERVICES_COMPOSE),$(COMPOSE_FILES)),)
		_TUNNEL_VC_LABEL := yes
	else
		_TUNNEL_VC_LABEL := no
	endif
else
	_TUNNELS_LABEL := no
	_TUNNEL_VC_LABEL := no
endif

# Golden release: use pre-built images instead of local builds
ifneq ($(GOLDEN),)
  # Resolve the golden release: "yes" means default, anything else is a release name
  ifeq ($(filter yes 1 on up,$(GOLDEN)),)
    _GOLDEN_RELEASE := $(GOLDEN)
  else
    _GOLDEN_RELEASE := default
  endif
  _GOLDEN_LABEL := $(_GOLDEN_RELEASE)
  COMPOSE_FILES += -f $(GOLDEN_COMPOSE)
  ifneq ($(PDP),mock)
    COMPOSE_FILES += -f $(GOLDEN_GO_TRUST_COMPOSE)
  endif
  ifneq ($(call _truthy,$(VC)),)
    # Note: VC golden images are NOT used because fixtures/vc-config.yaml
    # is written for current source. VC services build from source even
    # in golden mode. Remove this guard when golden VC images and config
    # are version-aligned.
    # COMPOSE_FILES += -f $(GOLDEN_VC_COMPOSE)
  endif
else
  _GOLDEN_LABEL :=
endif

# mongodb rides along whenever something needs it: the VC services always,
# and wallet-backend under PDP=helm (its chart-rendered config points at
# mongodb://mongodb - before this overlay existed, `make up PDP=helm` without
# VC=yes pointed it at a host that was never started). Its data lives on the
# named volume sirosid-mongodb-data, which `make down` keeps and `make clean`
# / `make storage-clear` remove. scripts/stack.py mirrors this rule and
# tests/test_stack_parity.py keeps the two in step.
ifneq ($(findstring $(VC_SERVICES_COMPOSE),$(COMPOSE_FILES))$(filter helm,$(PDP)),)
  COMPOSE_FILES += -f $(MONGODB_COMPOSE)
endif

# Used by tests/test_stack_parity.py to compare the list above with
# scripts/stack.py's - the first step towards the Makefile calling the
# resolver instead of duplicating it.
_print-compose-files:
	@echo "$(COMPOSE_FILES)"

plan: ## Show what `make up` would do with these options (compose files, storage, pre-flight) - takes the same flags as `make up`, plus ENV=<name>
	@python3 scripts/stack.py plan $(if $(ENV),--env "$(ENV)") \
		$(foreach v,PDP AS_RULES VC VERIFIER_IMPL TRANSPORT WMP_ENGINE CONFORMANCE R2PS FACETEC DOMAIN TUNNELS GOLDEN DC_API REBUILD,$(if $($(v)),--set $(v)="$($(v))"))

# =============================================================================
# Help
# =============================================================================

help: ## Show this help
	@echo "$(GREEN)sirosid-dev$(NC) — Local Development Environment"
	@echo ""
	@echo "$(GREEN)Primary Targets:$(NC)"
	@echo "  make setup                           Bootstrap: clone sibling repos, install + launch the boot manager"
	@echo "  make boot                          Launch the boot manager (after make setup)"
	@echo "  make plan [STACK OPTIONS]            Show what 'make up' would do: compose files, storage, pre-flight"
	@echo "  make up [STACK OPTIONS]              Start the stack with selected overlays"
	@echo "  make down                            Stop stack containers"
	@echo "  make status                          Check core service health"
	@echo "  make logs                            View Docker logs"
	@echo "  make clean                           Remove containers, volumes, build cache"
	@echo ""
	@echo "$(GREEN)Storage Targets:$(NC)  (Mongo data survives 'make down' on the named volume sirosid-mongodb-data)"
	@echo "  make storage-status [ENV=<name>]     Show every store: mode, size, whether it persists"
	@echo "  make storage-clear [ENV=<name>]      Wipe the local stack's data (via env-admin if up, else the volumes) and re-register issuer/verifier"
	@echo "  make fly-storage-clear ENV=<name>    Same for a Fly environment (via its env-admin app)"
	@echo "  make fly-down ENV=<name> KEEP_DATA=yes  Tear down but keep the Mongo apps + volumes for the next fly-up"
	@echo "  make datastore-search [SCOPE=<scope>] [ENV=<name>]  List vc-apigw's datastore documents (authenticated admin API)"
	@echo "  make datastore-upload FILE=fixtures/vc-bootstrapping/<scope>.json [ENV=<name>]  Add documents to a live environment without a wipe"
	@echo "  make datastore-sync [DRY_RUN=yes] [SCOPE=<scope>] [ENV=<name>]  Make a live environment's documents and identity mappings match the fixtures"
	@echo "  make ts12-card-offer [ENV=<name>] [NETWORK=<network>]  The fake bank: mint the TS12 SCA-Card offer + the QR (the demo's issuance side)"
	@echo "  make datastore-offer SCOPE=<scope> [DOCUMENT_ID=<id>] [QR=yes] [ENV=<name>]  Pre-authorized credential offer for issuing to a wallet on another device"
	@echo "  make datastore-token [ENV=<name>]    Print a short-lived Bearer token for vc-apigw's /api/v1"
	@echo ""
	@echo "$(GREEN)Fly.io Targets:$(NC)  (named, shareable environments - see Fly.io Options below)"
	@echo "  make fly-up ENV=<name> [OPTIONS]     Deploy a named Fly.io environment"
	@echo "  make fly-status ENV=<name>           Show Fly app status for a named environment"
	@echo "  make fly-down ENV=<name>             Tear down a named Fly.io environment"
	@echo "  make fly-stop ENV=<name> [ORG=<org>]   Stop every machine, keep the apps and data (scale to zero, as a unit)"
	@echo "  make fly-start ENV=<name> [ORG=<org>]  Start a stopped environment in deploy order, waiting for health"
	@echo "  make env-show ENV=<name>             Print a named environment's persisted config (environments/<name>.yaml)"
	@echo ""
	@echo "$(GREEN)Config Chart Targets:$(NC)  (chart/ is this repo's own chart - see chart/README.md)"
	@echo "  make render-helm-config [ENV=<name>] Render wallet-backend/PDP/vc-services config from chart/ into fixtures/rendered/"
	@echo "  make vc-config-parity                Render chart/ for compose + fly-gdc and diff against fixtures/vc-config-golden (PARITY_ARGS=--update re-seeds)"
	@echo ""
	@echo "$(GREEN)Tunnel Targets:$(NC)"
	@echo "  make tunnel-status                   Show active tunnel URLs and host processes"
	@echo "  make tunnel-stop                     Stop Cloudflare tunnel processes and remove .env.tunnel"
	@echo "  make restart-with-tunnels            Deprecated alias for: make up TUNNELS=yes"
	@echo ""
	@echo "$(GREEN)Android Targets:$(NC)"
	@echo "  make android-setup [APP_PACKAGE=...] Generate assetlinks.json + .env.android and try ADB setup"
	@echo "  make android-config                  Generate Android-specific VC config overlay"
	@echo "  make android-up [SDK_REBUILD=yes]    Start Android overlay services (SDK_REBUILD=yes rebuilds Rust + SDK)"
	@echo "  make android-down                    Stop Android overlay services"
	@echo "  make android-full                    Full Android flow (config + build + deploy + launch)"
	@echo "  make android-restart                 Restart Android test services + relaunch app"
	@echo "  make android-launch                  Launch installed sample app + log snapshot"
	@echo "  make android-logs                    Follow Android app logs"
	@echo "  make android-test [CMD=...]          Build/deploy/test via subcommand (build|rebuild|deploy|launch|register|restart|logs|snapshot)"
	@echo ""
	@echo "$(GREEN)USB Android Targets (physical device):$(NC)"
	@echo "  make usb-android-setup               Set up port forwarding + assetlinks + config"
	@echo "  make usb-android-config              Generate USB-specific VC config (localhost via adb reverse)"
	@echo "  make usb-android-up [SDK_REBUILD=yes] Start USB Android overlay services"
	@echo "  make usb-android-down                Stop USB Android overlay + remove port forwarding"
	@echo "  make usb-android-full                Full USB flow (setup + build + deploy + launch)"
	@echo "  make usb-android-restart             Restart USB Android test services + relaunch app"
	@echo "  make usb-android-launch              Launch installed sample app on USB device"
	@echo "  make usb-android-logs                Follow Android app logs from USB device"
	@echo "  make usb-android-status              Show device info, port forwarding, app status"
	@echo "  make usb-android-test [CMD=...]      Build/deploy/test via subcommand (setup|teardown|status|build|rebuild|deploy|launch|register|restart|logs|snapshot|test-wsca)"
	@echo ""
	@echo "$(GREEN)USB Android WSCA Tests (physical device):$(NC)"
	@echo "  make usb-android-test-wsca           Run WSCA lifecycle conformance tests"
	@echo "    R2PS_URL=http://...                include R2PS plugin (default: auto from R2PS stack)"
	@echo "    FIDO2_ENABLED=true                 include FIDO2/YubiKey plugin"
	@echo ""
	@echo "$(GREEN)Stack Options:$(NC)  (pass on the make command line to 'make up')"
	@echo ""
	@echo "  $(YELLOW)ENV=$(NC)<name>          Layer environments/<name>.yaml: its 'local:' block supplies"
	@echo "                     defaults for every option below (flags on the command line win),"
	@echo "                     its trust/values config reaches the rendered chart config."
	@echo ""
	@echo "  $(YELLOW)PDP=$(NC)<allow|whitelist|deny|mock|helm>"
	@echo "                     Select trust policy provider"
	@echo "                     default: $(GREEN)allow$(NC)"
	@echo "                     helm is also the only mode where wallet-backend gets the persistent"
	@echo "                     Mongo volume; every other mode is an in-memory store."
	@echo "                     helm: wallet-backend + PDP config rendered from the"
	@echo "                     chart/ instead of hand-maintained"
	@echo "                     env vars/flags - chart at CHART_PATH (default: ./chart)"
	@echo ""
	@echo "  $(YELLOW)AS_RULES=$(NC)<allow-all|baseline>"
	@echo "                     Select the built-in Authorization Server's SPOCP ruleset"
	@echo "                     default: $(GREEN)allow-all$(NC) (fixtures/as-rules) - unconditionally"
	@echo "                     permissive, so every other feature gets a working AS for free"
	@echo "                     baseline: go-wallet-backend's own real policy (rules/default.rules) -"
	@echo "                     use only when directly testing AS rule behavior"
	@echo ""
	@echo "  $(YELLOW)REGISTRY=$(NC)<vendored|external>"
	@echo "                     Where credential type metadata comes from (also honored by fly-up)"
	@echo "                     default: $(GREEN)vendored$(NC) - documents in fixtures/vc-metadata"
	@echo "                     external: vc and wallet-backend both resolve types from"
	@echo "                     \$$(CREDENTIAL_REGISTRIES) instead - nothing vendored"
	@echo ""
	@echo "  $(YELLOW)CREDENTIAL_REGISTRIES=$(NC)<url,...>"
	@echo "                     Ordered registry list for REGISTRY=external (later overrides earlier)"
	@echo "                     default: $(GREEN)$(CREDENTIAL_REGISTRIES)$(NC)"
	@echo ""
	@echo "  $(YELLOW)VC=$(NC)<yes|no>"
	@echo "                     Enable production-like VC services"
	@echo "                     Adds issuer, verifier, apigw, registry, mongodb"
	@echo ""
	@echo "  $(YELLOW)TRANSPORT=$(NC)<websocket|wmp>"
	@echo "  $(YELLOW)WMP_ENGINE=$(NC)<yes|no>          the Rust WMP engine as an additional endpoint (default: no)"
	@echo "                     Select wallet transport mode"
	@echo "                     default: websocket (http is deprecated)"
	@echo ""
	@echo "  $(YELLOW)CONFORMANCE=$(NC)<yes|no>"
	@echo "                     Enable OpenID conformance suite"
	@echo "                     Implies: VC=yes PDP=allow"
	@echo ""
	@echo "  $(YELLOW)R2PS=$(NC)<yes|no>"
	@echo "                     Enable R2PS service + SoftHSM2"
	@echo ""
	@echo "  $(YELLOW)DOMAIN=$(NC)<hostname>"
	@echo "                     Replace localhost URLs with a local-network hostname"
	@echo ""
	@echo "  $(YELLOW)TUNNELS=$(NC)<yes|no>"
	@echo "                     Enable Cloudflare quick tunnel overlay"
	@echo "                     Auto-creates or reuses .env.tunnel via cloudflared"
	@echo ""
	@echo "  $(YELLOW)GOLDEN=$(NC)<yes|release-name>"
	@echo "                     Use pre-built images from golden releases"
	@echo ""
	@echo "  $(YELLOW)FACETEC=$(NC)<yes|no>"
	@echo "                     Enable facetec-api (FaceTec SDK <-> vc issuer bridge)"
	@echo "                     Implies VC=yes. Requires FACETEC_SERVER_URL to be exported"
	@echo "                     in your shell (a live credential — never committed here)."
	@echo ""
	@echo "  $(YELLOW)REBUILD=$(NC)<yes|no>"
	@echo "                     Force no-cache image rebuild before startup"
	@echo ""
	@echo "  $(YELLOW)ANDROID_APPS=$(NC)<pkg=fingerprint,...>"
	@echo "                     Extra Android package+signing-key pairs to trust (debug"
	@echo "                     builds and/or Play Store keys), on top of .android-apps"
	@echo "                     (see .android-apps.example) - honored by 'make up' (any"
	@echo "                     PDP mode) and 'make fly-up' alike. See scripts/android_apps.py."
	@echo ""
	@echo "$(GREEN)Fly.io Options:$(NC)  (pass on the make command line to 'make fly-up')"
	@echo ""
	@echo "  $(YELLOW)ENV=$(NC)<name>            Required. Environment name (sirosid-<name>-*.fly.dev apps)"
	@echo "                     If environments/<name>.yaml exists, its persisted"
	@echo "                     images/trusted-issuers/verifiers/etc. are merged in as"
	@echo "                     defaults automatically - see 'make env-show ENV=<name>'"
	@echo "                     and environments/README.md. Every option below adds to"
	@echo "                     (or, for IMAGES=, overrides per-component) that file for"
	@echo "                     this one run - it does not edit the file."
	@echo ""
	@echo "  $(YELLOW)IMAGES=$(NC)<component=ref,...>"
	@echo "                     Ad-hoc, per-environment image override, e.g. your own"
	@echo "                     branch build - a one-off run only unless also saved to"
	@echo "                     environments/<name>.yaml"
	@echo ""
	@echo "  $(YELLOW)CONFORMANCE=$(NC)<yes|no>"
	@echo "                     Also deploy the OpenID conformance suite (3 extra apps)"
	@echo ""
	@echo "  $(YELLOW)TRUSTED_ISSUERS=$(NC)<url,...>"
	@echo "                     Ad-hoc external issuers for interop testing - added to"
	@echo "                     pid_issuers only"
	@echo ""
	@echo "  $(YELLOW)TRUSTED_VERIFIERS=$(NC)<identity,...>"
	@echo "                     Ad-hoc external verifiers for interop testing (e.g. a"
	@echo "                     DC API conformance site) - added to verifiers only. Must"
	@echo "                     be the exact post-normalization Subject.ID string (see"
	@echo "                     scripts/fly-up.py --help for the x509_hash/x509_san_dns"
	@echo "                     normalization gotcha)"
	@echo ""
	@echo "  $(YELLOW)TRUSTED_VERIFIER_ROOTS=$(NC)<path,...>"
	@echo "                     Path(s) to PEM CA cert(s) to merge into PDP's system CA"
	@echo "                     pool (go-trust's additional_trusted_roots) - for a"
	@echo "                     verifier whose request-signing cert is issued by a"
	@echo "                     self-signed 'reader CA' root meant to be trusted"
	@echo "                     out-of-band (e.g. verifier.multipaz.org)"
	@echo ""
	@echo "  $(YELLOW)WALLET_ATTESTATION=$(NC)<yes|no>"
	@echo "                     Enable wallet-provider Key Attestation"
	@echo "                     default: $(GREEN)yes$(NC)"
	@echo ""
	@echo "  $(YELLOW)RICAL_PROVIDER_URL=$(NC)<url> $(YELLOW)RICAL_ROOT_CERT=$(NC)<path>"
	@echo "                     Registers PDP's mdocrical registry (ISO 18013-5 2nd ed."
	@echo "                     Annex F reader-trust) for BLE/NFC proximity presentation -"
	@echo "                     must both be set together. See fixtures/trusted-roots/README.md"
	@echo ""
	@echo "  $(YELLOW)DC_API_ENABLE=$(NC)<true|false>"
	@echo "                     Override verifier.digital_credentials.enable (W3C DC API"
	@echo "                     support) for this environment only - default (unset) leaves"
	@echo "                     fixtures/vc-config.yaml's own value (true) untouched"
	@echo ""
	@echo "  $(YELLOW)ANDROID_APPS=$(NC)<pkg=fingerprint,...>"
	@echo "                     Same option as 'make up' - see Stack Options above"
	@echo ""
	@echo "$(GREEN)Interaction Rules:$(NC)"
	@echo "  - $(YELLOW)TUNNELS=yes$(NC) and $(YELLOW)DOMAIN=...$(NC) are mutually exclusive"
	@echo "  - $(YELLOW)CONFORMANCE=yes$(NC) automatically enables VC services with allow-all trust"
	@echo "  - $(YELLOW)make down$(NC) stops containers but does not stop Cloudflare tunnel processes"
	@echo "  - $(YELLOW)make tunnel-stop$(NC) is required to remove active tunnel URLs"
	@echo "  - $(YELLOW)APP_PACKAGE=...$(NC) affects android-setup only; it is not a stack-wide option"
	@echo ""
	@echo "$(GREEN)Useful Examples:$(NC)"
	@echo "  make up"
	@echo "  make up VC=yes"
	@echo "  make up PDP=whitelist VC=yes"
	@echo "  make up CONFORMANCE=yes"
	@echo "  make up R2PS=yes VC=yes"
	@echo "  make up DOMAIN=myhost.local VC=yes"
	@echo "  make up TUNNELS=yes VC=yes"
	@echo "  make up GOLDEN=beta_r2 VC=yes"
	@echo "  FACETEC_SERVER_URL=https://user:pass@ft.example.org make up FACETEC=yes"
	@echo "  make android-setup APP_PACKAGE=com.example.app"
	@echo "  make fly-up ENV=alice"
	@echo "  make fly-up ENV=alice IMAGES=\"wallet-backend=ghcr.io/sirosfoundation/go-wallet-backend:pr-123\""
	@echo ""
	@echo "$(GREEN)Current Default URLs:$(NC)"
	@echo "  Frontend:      $(FRONTEND_URL)"
	@echo "  Backend API:   $(BACKEND_URL)"
	@echo "  Admin API:     $(ADMIN_URL)"
	@echo "  Engine:        $(ENGINE_URL)"
	@echo "  facetec-api:   $(FACETEC_API_URL)  (FACETEC=yes only)"
	@echo ""
	@echo "$(GREEN)Source Path Overrides:$(NC)"
	@echo ""
	@echo "  $(YELLOW)FRONTEND_PATH=$(NC)   wallet-frontend source  (default: $(GREEN)../wallet-frontend$(NC))"
	@echo "  $(YELLOW)BACKEND_PATH=$(NC)    go-wallet-backend source (default: $(GREEN)../go-wallet-backend$(NC))"
	@echo "  $(YELLOW)WALLET_CORE_PATH=$(NC) siros-wallet-core source, WMP_ENGINE= (default: $(GREEN)../siros-wallet-core$(NC))"
	@echo "  $(YELLOW)VC_PATH=$(NC)          vc services source     (default: $(GREEN)../vc$(NC))"
	@echo "  $(YELLOW)GO_TRUST_PATH=$(NC)    go-trust source        (default: $(GREEN)../go-trust$(NC))"
	@echo "  $(YELLOW)FACETEC_PATH=$(NC)     facetec-api source     (default: $(GREEN)../facetec-api$(NC))"
	@echo "  $(YELLOW)CHART_PATH=$(NC) config chart (default: $(GREEN)chart$(NC), in this repo) - PDP=helm only"
	@echo ""
	@echo "$(GREEN)Other Variables:$(NC)"
	@echo ""
	@echo "  $(YELLOW)WALLET_NAME=$(NC)      Wallet display name (default: $(GREEN)SIROS ID (dev)$(NC))"
	@echo "  $(YELLOW)APP_PACKAGE=$(NC)     Used by make android-setup (default: $(GREEN)org.siros.sdk.sample$(NC))"
	@echo ""
	@echo "$(GREEN)Integration:$(NC)"
	@echo "  Run tests with: cd ../sirosid-tests && make test"
	@echo ""

# =============================================================================
# Helpers
# =============================================================================
# Update all repos to their default upstream branches
update:
	@echo "$(GREEN)Force updating all SIROS repos...$(NC)"
	repos="sirosid-dev wallet-frontend go-wallet-backend go-trust wallet-common vc"; \
	for repo in $$repos; do \
	  branch=main; \
	  [ "$$repo" = "wallet-common" ] && branch=release/sirosid; \
	  [ "$$repo" = "wallet-frontend" ] && branch=release/sirosid; \
	  if [ -d "../$$repo/.git" ]; then \
	    echo "Updating $$repo to $$branch..."; \
	    git -C ../$$repo fetch origin; \
	    git -C ../$$repo checkout $$branch; \
	    git -C ../$$repo reset --hard origin/$$branch; \
	  fi; \
	done
	@echo "$(GREEN)All repos updated.$(NC)"
# Print the git branch for each locally-built repo
show-branches:
	@echo "$(GREEN)Local repo branches:$(NC)"
	@if [ -d "$(FRONTEND_PATH)/.git" ]; then \
		printf "  %-24s %s\n" "wallet-frontend:" "$$(git -C $(FRONTEND_PATH) branch --show-current)"; \
	fi
	@if [ -d "$(BACKEND_PATH)/.git" ]; then \
		printf "  %-24s %s\n" "go-wallet-backend:" "$$(git -C $(BACKEND_PATH) branch --show-current)"; \
	fi
	@if [ -d "$(FACETEC_PATH)/.git" ]; then \
		printf "  %-24s %s\n" "facetec-api:" "$$(git -C $(FACETEC_PATH) branch --show-current)"; \
	fi
	@echo ""

# Print docker images used by the running stack
show-images:
	@echo "$(GREEN)Docker images:$(NC)"
	@docker images --format 'table  {{.Repository}}:{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' \
		--filter "reference=*-e2e-test:local" 2>/dev/null | tail -n +2 || true
	@echo ""

# Generate build-info.json with git metadata from each component repo
build-info:
	@python3 scripts/generate-build-info.py

# =============================================================================
# Up / Down / Status
# =============================================================================

CONFORMANCE_HOSTNAME := localhost.emobix.co.uk

up: ## Start the stack (use PDP=, VC=, TRANSPORT=, CONFORMANCE=, GOLDEN=, AS_RULES=, WMP_ENGINE= to configure)
	@# Ensure .well-known/assetlinks.json exists (Docker bind mount requires it)
	@mkdir -p .well-known && [ -f .well-known/assetlinks.json ] || echo '[]' > .well-known/assetlinks.json
	@# Ensure the shared e2e-test-network exists
	@docker network inspect e2e-test-network >/dev/null 2>&1 || docker network create e2e-test-network
	@# Render the go-trust whitelist. Generated (not mounted straight from the
	@# checked-in fixture) purely because PDP=whitelist has to trust vc-apigw
	@# under the same bridge-gateway identity it advertises as its
	@# credential_issuer - see VC_APIGW_PUBLIC_URL above. Everything else comes
	@# verbatim from fixtures/go-trust-whitelist.txt, which stays the source of
	@# truth. Unconditional: docker-compose.go-trust.yml mounts this file in
	@# every PDP mode, not just PDP=whitelist.
	@python3 -c "import json,sys; \
p='fixtures/go-trust-whitelist.txt'; w=json.load(open(p)); \
u='$(VC_APIGW_PUBLIC_URL)'; \
w['issuers']=w['issuers']+[u] if u and u not in w['issuers'] else w['issuers']; \
v='$(VC_VERIFIER_PUBLIC_URL)'; \
w['verifiers']=w['verifiers']+[v] if v and v not in w['verifiers'] else w['verifiers']; \
json.dump(w, open('fixtures/go-trust-whitelist-local.json','w'), indent=2)"
ifneq ($(call _truthy,$(TUNNELS)),)
	@if [ -n "$(DOMAIN)" ]; then \
		echo "$(RED)Error: TUNNELS=yes cannot be combined with DOMAIN=$(DOMAIN).$(NC)"; \
		echo "  Use either Cloudflare quick tunnels or a local custom domain, not both."; \
		exit 1; \
	fi
	@$(MAKE) --no-print-directory ensure-tunnels
endif
ifneq ($(call _truthy,$(VC)),)
	@$(MAKE) --no-print-directory ensure-local-hosts
	@# Pre-flight: an empty pin would resolve to the image ref "mini-oidc:",
	@# which docker rejects with a confusing parse error rather than pointing
	@# at values-fly.yaml. Only reachable if that file was edited into a shape
	@# the extraction in this Makefile no longer matches.
	@if [ -z "$(MINI_OIDC_VERSION)" ]; then \
		echo "$(RED)Error: could not read images.miniOidc from values-fly.yaml$(NC)"; \
		echo "  Expected a line like: miniOidc: \"ghcr.io/sirosfoundation/mini-oidc:0.0.3\""; \
		echo "  Override for a one-off with: make up VC=yes MINI_OIDC_VERSION=<tag>"; \
		exit 1; \
	fi
	@# Pre-flight: ../vc must exist for VC service builds
	@if [ ! -d "$(VC_PATH:-../vc)" ] && [ ! -d "../vc" ]; then \
		echo "$(RED)Error: VC services require the 'vc' repo at ../vc$(NC)"; \
		echo "  Run: make setup   (clones all required sibling repos)"; \
		echo "  Or:  git clone https://github.com/SUNET/vc ../vc"; \
		exit 1; \
	fi
ifeq ($(VERIFIER_IMPL),siros)
	@# Pre-flight: the alternate verifier checkout must exist.
	@if [ ! -d "$(VERIFIER_CORE_PATH)" ]; then \
		echo "$(RED)Error: VERIFIER_IMPL=siros requires siros-verifier-core at $(VERIFIER_CORE_PATH)$(NC)"; \
		exit 1; \
	fi
endif
	@# Pre-flight: generate PKI if missing
	@if [ ! -f fixtures/vc-pki/rootCA.crt ]; then \
		echo "$(YELLOW)VC PKI not found — generating...$(NC)"; \
		$(MAKE) --no-print-directory pki; \
	fi
	@# Pre-flight: (re)build the gobuild base image from local ../vc source.
	@# The docker.sunet.se/iam_vc/gobuild:local image on the registry can lag
	@# behind ../vc's go.mod (observed: registry image had go1.26.1 while
	@# go.mod required go1.26.4), and dockerfiles/worker sets GOPROXY=off, so
	@# the mismatch fails as "toolchain not available" instead of downloading
	@# the right Go version. Building locally guarantees a matching toolchain
	@# on any architecture.
	@_VC_DIR="$${VC_PATH:-../vc}"; \
		echo "$(YELLOW)Building gobuild base image (ensures Go toolchain matches ../vc/go.mod)...$(NC)"; \
		docker build --quiet --tag docker.sunet.se/iam_vc/gobuild:local \
			--file "$$_VC_DIR/dockerfiles/gobuild" "$$_VC_DIR" >/dev/null
	@# Build the probe the vc services' healthchecks run: vc's
	@# dockerfiles/worker runtime stage is distroless, so there is no curl
	@# inside those containers.
	@$(MAKE) --no-print-directory healthcheck-bin
	@# Render every vc service's config from the in-repo chart, the same
	@# way PDP=helm already renders wallet-backend's and the PDP's. This
	@# replaced fixtures/vc-config.yaml and the four mechanically-patched
	@# copies of it (local/tunnel/android/android-usb) that had drifted apart
	@# in more than hostnames - see values-base.yaml's header.
	@$(MAKE) --no-print-directory render-helm-config
endif
ifeq ($(PDP),helm)
	@command -v helm >/dev/null 2>&1 || { echo "$(RED)Error: helm not found - PDP=helm renders config via 'helm template' - https://helm.sh/docs/intro/install/$(NC)"; exit 1; }
  ifeq ($(call _truthy,$(VC)),)
	@$(MAKE) --no-print-directory render-helm-config
  endif
endif
ifneq ($(call _truthy,$(FACETEC)),)
	@# Pre-flight: ../facetec-api must exist for the facetec-api build
	@if [ ! -d "$(FACETEC_PATH)" ]; then \
		echo "$(RED)Error: FACETEC=yes requires the 'facetec-api' repo at $(FACETEC_PATH)$(NC)"; \
		echo "  Run: make setup   (clones all required sibling repos)"; \
		echo "  Or:  git clone $(GITHUB_ORG)/facetec-api.git $(FACETEC_PATH)"; \
		exit 1; \
	fi
	@# Pre-flight: FACETEC_SERVER_URL is a live credential with no safe default;
	@# fail fast with a clear message rather than letting the container crash-loop.
	@if [ -z "$$FACETEC_SERVER_URL" ]; then \
		echo "$(RED)Error: FACETEC=yes requires FACETEC_SERVER_URL to be set.$(NC)"; \
		echo "  export FACETEC_SERVER_URL=\"https://user:pass@your-facetec-server.example.org\""; \
		exit 1; \
	fi
	@# vc-apigw's datastore API requires an admin JWT (scripts/api_auth.py);
	@# facetec-api reads a static one from ISSUER_API_KEY_PATH.
	@python3 scripts/facetec_issuer_token.py
endif
ifneq ($(call _truthy,$(CONFORMANCE)),)
	@$(MAKE) --no-print-directory ensure-conformance-hosts
endif
ifneq ($(GOLDEN),)
	@$(MAKE) --no-print-directory fetch-golden-env
endif
	@echo "$(GREEN)Starting sirosid-dev...$(NC)"
	@echo "  PDP:         $(_PDP_LABEL)"
	@echo "  AS rules:    $(_AS_RULES_LABEL)"
	@echo "  VC services: $(_VC_LABEL)"
	@echo "  Verifier:    $(VERIFIER_IMPL)"
	@echo "  Transport:   $(_TRANSPORT_LABEL)"
	@echo "  WMP engine:  $(_WMP_ENGINE_LABEL)"
	@echo "  Conformance: $(_CONFORMANCE_LABEL)"
	@echo "  R2PS:        $(_R2PS_LABEL)"
	@echo "  Domain:      $(_DOMAIN_LABEL)"
	@echo "  Tunnels:     $(_TUNNELS_LABEL)"
	@echo "  facetec-api: $(_FACETEC_LABEL)"
	@echo "  DC API:      $(if $(call _truthy,$(DC_API)),enabled,disabled (DC_API=yes to enable; needs wallet-companion))"
ifneq ($(call _truthy,$(TUNNELS)),)
	@echo "  vc-config:   $(_TUNNEL_VC_LABEL) (tunnel-patched credential_issuer/token_endpoint/CORS)"
endif
ifneq ($(GOLDEN),)
	@echo "  Golden:      $(_GOLDEN_LABEL)"
endif
	@echo ""
ifneq ($(GOLDEN),)
	@echo "$(GREEN)Golden release images:$(NC)"
	@cat .env.golden 2>/dev/null | while IFS='=' read -r k v; do \
		printf "  %-28s %s\n" "$$k" "$$v"; \
	done
	@echo ""
else
	@$(MAKE) --no-print-directory show-branches
endif
	@$(MAKE) --no-print-directory build-info
	@echo "$(YELLOW)Building and starting containers...$(NC)"
ifneq ($(GOLDEN),)
	set -a && . ./.env.golden && set +a && \
		{ [ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; } && \
		{ [ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; } && \
		{ [ -n "$${TUNNEL_VC_APIGW_URL:-}" ] && export ENV_ADMIN_ISSUER_URL="$$TUNNEL_VC_APIGW_URL" || true; } && \
		{ [ -n "$${TUNNEL_VC_VERIFIER_URL:-}" ] && export ENV_ADMIN_VERIFIER_URL="$$TUNNEL_VC_VERIFIER_URL" || true; } && \
		{ _ANDROID_ORIGINS=$$(python3 scripts/android_apps.py --rp-origins $(if $(ANDROID_APPS),--android-app "$(ANDROID_APPS)") 2>/dev/null); \
		  [ -n "$$_ANDROID_ORIGINS" ] && export WALLET_RP_ORIGINS="http://localhost:3000,$$_ANDROID_ORIGINS" WALLET_ANDROID_RP_ORIGINS="$$_ANDROID_ORIGINS" || true; } && \
	WALLET_NAME="$(WALLET_NAME)" \
		docker compose $(COMPOSE_FILES) up -d --pull always 2>&1 | \
		grep -E '^\s*(✔|=>|Pulling|Container|Network|Image)' || true
else
ifneq ($(call _truthy,$(REBUILD)),)
	@echo "$(YELLOW)Force-rebuilding all images (no cache)...$(NC)"
	FRONTEND_PATH=$(FRONTEND_PATH) BACKEND_PATH=$(BACKEND_PATH) FACETEC_PATH=$(FACETEC_PATH) \
		WALLET_NAME="$(WALLET_NAME)" \
		docker compose $(COMPOSE_FILES) build --no-cache 2>&1 | \
		grep -E '^\s*(✔|=>|Building|Container|Network|Image)' || true
endif
	@_LOG=$$(mktemp /tmp/compose.XXXXXX); \
	[ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; \
	[ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; \
	[ -n "$${TUNNEL_VC_APIGW_URL:-}" ] && export ENV_ADMIN_ISSUER_URL="$$TUNNEL_VC_APIGW_URL" || true; \
	[ -n "$${TUNNEL_VC_VERIFIER_URL:-}" ] && export ENV_ADMIN_VERIFIER_URL="$$TUNNEL_VC_VERIFIER_URL" || true; \
	_ANDROID_ORIGINS=$$(python3 scripts/android_apps.py --rp-origins $(if $(ANDROID_APPS),--android-app "$(ANDROID_APPS)") 2>/dev/null); \
	[ -n "$$_ANDROID_ORIGINS" ] && export WALLET_RP_ORIGINS="http://localhost:3000,$$_ANDROID_ORIGINS" WALLET_ANDROID_RP_ORIGINS="$$_ANDROID_ORIGINS" || true; \
	FRONTEND_PATH=$(FRONTEND_PATH) BACKEND_PATH=$(BACKEND_PATH) FACETEC_PATH=$(FACETEC_PATH) \
		WALLET_NAME="$(WALLET_NAME)" \
		docker compose $(COMPOSE_FILES) up -d --build >$$_LOG 2>&1; \
	_EXIT=$$?; \
	grep -E '^\s*(✔|=>|Building|Container|Network|Image)' $$_LOG || true; \
	if [ $$_EXIT -ne 0 ]; then \
		echo ""; \
		echo "$(RED)docker compose failed (exit $$_EXIT). Full output:$(NC)"; \
		cat $$_LOG; \
		rm -f $$_LOG; \
		exit $$_EXIT; \
	fi; \
	rm -f $$_LOG
endif
ifneq ($(call _truthy,$(VC)),)
	@# vc-apigw/vc-issuer read their whole config from a bind-mounted file that
	@# this target regenerates on every run (fixtures/rendered/vc-*.yaml, or
	@# -tunnel.yaml under TUNNELS=yes). `docker compose up -d` only diffs the
	@# compose *service definition* - never the CONTENT of a mounted file - so
	@# an otherwise-unchanged spec leaves the old containers running with the
	@# previous config, silently. That's not cosmetic: a stale vc-apigw keeps
	@# advertising the previous credential_issuer and keeps retrying OIDC
	@# discovery against the previous issuer_url ("OIDC RP not ready"), so the
	@# regenerated config appears to have had no effect at all. Force-recreate
	@# them so a config change always takes. Deliberately not --no-deps: these
	@# two have real depends_on ordering (mongodb/vc-registry healthy, then
	@# vc-issuer healthy, then vc-apigw) that compose should still honor.
	@echo "$(YELLOW)Applying regenerated vc-config (recreating vc-issuer/vc-apigw)...$(NC)"
	@_LOG=$$(mktemp /tmp/compose-vc.XXXXXX); \
	if ! docker compose $(COMPOSE_FILES) up -d --force-recreate vc-issuer vc-apigw vc-verifier >$$_LOG 2>&1; then \
		echo "$(RED)Failed to recreate vc-issuer/vc-apigw:$(NC)"; \
		cat $$_LOG; \
		rm -f $$_LOG; \
		exit 1; \
	fi; \
	rm -f $$_LOG
endif
ifneq ($(findstring $(GO_TRUST_COMPOSE),$(COMPOSE_FILES)),)
	@# Same reason as the vc services above, for the same class of bug: the
	@# whitelist is regenerated on every `up`, but go-trust parses it ONCE at
	@# startup into an in-memory registry. A bind mount makes the new file
	@# visible inside the container immediately, which is exactly what makes
	@# this so easy to miss - `docker exec ... cat /app/whitelist.txt` shows the
	@# correct, current content while the running process is still evaluating
	@# against what it read at boot, and the only symptom is an inexplicable
	@# "not trusted" for an entity plainly listed in the file.
	@_LOG=$$(mktemp /tmp/compose-pdp.XXXXXX); \
	if ! docker compose $(COMPOSE_FILES) up -d --force-recreate go-trust-whitelist >$$_LOG 2>&1; then \
		echo "$(RED)Failed to recreate go-trust-whitelist:$(NC)"; \
		cat $$_LOG; \
		rm -f $$_LOG; \
		exit 1; \
	fi; \
	rm -f $$_LOG
endif
	@# Regenerate now that containers are up: the earlier `build-info` call
	@# (before compose) can only fill in the git side - the image provenance
	@# section reads the RUNNING containers, so it would be empty at that point.
	@python3 scripts/generate-build-info.py >/dev/null 2>&1 || true
	@if [ "$(call _truthy,$(TUNNELS))" != "" ] && [ -f .env.tunnel ]; then \
		. ./.env.tunnel; \
		echo ""; \
		echo "$(GREEN)Tunnel URLs:$(NC)"; \
		echo "  Frontend:    $$TUNNEL_FRONTEND_URL"; \
		echo "  Backend:     $$TUNNEL_BACKEND_URL"; \
		echo "  Engine:      $$TUNNEL_ENGINE_URL"; \
		if [ -n "$${TUNNEL_VC_VERIFIER_URL:-}" ]; then \
			echo "  VC Verifier: $$TUNNEL_VC_VERIFIER_URL"; \
		fi; \
		echo "  facetec-api: $$TUNNEL_FACETEC_API_URL"; \
		echo "  vc-apigw:    $$TUNNEL_VC_APIGW_URL"; \
	fi
	@$(MAKE) --no-print-directory show-images
	@$(MAKE) --no-print-directory status
ifneq ($(call _truthy,$(VC)),)
	@$(MAKE) --no-print-directory status-vc
	@$(MAKE) --no-print-directory register-vc-services
endif
ifneq ($(call _truthy,$(CONFORMANCE)),)
	@echo ""
	@echo "$(GREEN)Waiting for conformance suite to start (this may take 60s+)...$(NC)"
	@for i in $$(seq 1 30); do \
		curl -fsk https://$(CONFORMANCE_HOSTNAME):8443/api/runner/available >/dev/null 2>&1 && break; \
		sleep 5; \
	done
	@curl -fsk https://$(CONFORMANCE_HOSTNAME):8443/api/runner/available >/dev/null 2>&1 && \
		echo "$(GREEN)✓ Conformance suite ready at https://$(CONFORMANCE_HOSTNAME):8443/$(NC)" || \
		echo "$(YELLOW)○ Conformance suite still starting... check: docker logs conformance-suite-server$(NC)"
endif
	@if [ "$(call _truthy,$(TUNNELS))" != "" ]; then \
		echo ""; \
		echo "$(GREEN)Refreshing Android passkey setup for tunnel usage...$(NC)"; \
		$(MAKE) --no-print-directory android-setup APP_PACKAGE=$(APP_PACKAGE) 2>/dev/null || true; \
		echo ""; \
		echo "$(YELLOW)Tunnel note:$(NC) tunnel processes are host-side and stay running after 'make down'."; \
		echo "  Use 'make tunnel-stop' when you want to tear them down."; \
	fi
	@echo ""
	@echo "$(GREEN)Environment ready!$(NC)"
	@echo "  Frontend: $(FRONTEND_URL)"
	@echo "  Backend:  $(BACKEND_URL)"
ifneq ($(call _truthy,$(FACETEC)),)
	@echo "  facetec-api: $(FACETEC_API_URL)"
endif
	@echo ""

down: ## Stop all services
	@echo "$(YELLOW)Stopping all services...$(NC)"
	-@{ [ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; \
		[ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; \
		docker compose $(COMPOSE_FILES) down; }
	@echo "$(GREEN)Done.$(NC)"

logs: ## View service logs
	@{ [ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; \
		[ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; \
		docker compose $(COMPOSE_FILES) logs -f; }

status: ## Check core service health
	@echo "$(GREEN)Service Status:$(NC)"
	@echo ""
	@printf "  %-20s %s\n" "Service" "Status"
	@printf "  %-20s %s\n" "-------" "------"
	@curl -sf $(FRONTEND_URL) >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "wallet-frontend" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "wallet-frontend" "✗ not running"
	@curl -sf $(BACKEND_URL)/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "wallet-backend" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "wallet-backend" "✗ not running"
	@curl -sf $(ADMIN_URL)/admin/status >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "wallet-admin" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "wallet-admin" "✗ not running"
	@curl -sf $(GO_TRUST_ALLOW_URL)/healthz >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "go-trust-allow" "✓ running" || true
	@curl -sf $(GO_TRUST_WHITELIST_URL)/healthz >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "go-trust-whitelist" "✓ running" || true
	@curl -sf $(GO_TRUST_DENY_URL)/healthz >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "go-trust-deny" "✓ running" || true
	@curl -sf $(MOCK_PDP_URL)/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "mock-trust-pdp" "✓ running" || true
	@curl -sf $(MOCK_VERIFIER_URL)/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "mock-verifier" "✓ running" || true
	@curl -sf $(VCTM_REGISTRY_URL)/status >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "vctm-registry" "✓ running" || true
	@curl -sf $(FACETEC_API_URL)/livez >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "facetec-api" "✓ running" || true
	@# env-admin is published on loopback only (docker-compose.test.yml), so
	@# probe localhost even under DOMAIN=... where _HOST is the domain.
	@curl -sf http://localhost:3002/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "env-admin" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "env-admin" "✗ not running"
	@echo ""

status-vc: ## Check VC service health
	@echo "$(GREEN)VC Service Status:$(NC)"
	@echo ""
	@printf "  %-20s %s\n" "Service" "Status"
	@printf "  %-20s %s\n" "-------" "------"
	@curl -sf $(VC_ISSUER_URL)/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "vc-issuer" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "vc-issuer" "✗ not running"
	@if [ "$(VERIFIER_IMPL)" = "siros" ]; then \
		curl -sf $(VC_VERIFIER_URL)/health; \
	else \
		curl -sf $(VC_VERIFIER_URL)/.well-known/openid-configuration; \
	fi >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "vc-verifier" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "vc-verifier" "✗ not running"
	@curl -sf $(VC_APIGW_URL)/.well-known/oauth-authorization-server >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "vc-apigw" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "vc-apigw" "✗ not running"
	@curl -sf $(VC_REGISTRY_URL)/health >/dev/null 2>&1 && \
		printf "  %-20s $(GREEN)%s$(NC)\n" "vc-registry" "✓ running" || \
		printf "  %-20s $(RED)%s$(NC)\n" "vc-registry" "✗ not running"
	@echo ""

# =============================================================================
# Conformance helpers
# =============================================================================

ensure-conformance-hosts: ## Ensure /etc/hosts has the conformance suite entry
	@if grep -q '$(CONFORMANCE_HOSTNAME)' /etc/hosts; then \
		echo "$(GREEN)✓ /etc/hosts already has $(CONFORMANCE_HOSTNAME)$(NC)"; \
	else \
		echo "$(YELLOW)Adding 127.0.0.1 $(CONFORMANCE_HOSTNAME) to /etc/hosts (requires sudo)...$(NC)"; \
		echo '127.0.0.1 $(CONFORMANCE_HOSTNAME)' | sudo tee -a /etc/hosts >/dev/null; \
		echo "$(GREEN)✓ Added $(CONFORMANCE_HOSTNAME) to /etc/hosts$(NC)"; \
	fi

# Hostnames the browser must resolve to loopback for the VC=yes flow (see
# VC_APIGW_PUBLIC_URL). Only touches /etc/hosts on machines whose resolver
# doesn't already handle *.localhost per RFC 6761 - Chrome, Firefox and
# systemd-resolved do, plain glibc getaddrinfo does not - so on most Linux
# desktops this is a no-op that never asks for sudo.
LOCAL_HOSTNAMES := vc-apigw.localhost vc-verifier.localhost mini-oidc.localhost mini-oidc-rp.localhost

ensure-local-hosts: ## Ensure *.localhost names used by VC=yes resolve to 127.0.0.1
	@for h in $(LOCAL_HOSTNAMES); do \
		if getent hosts "$$h" >/dev/null 2>&1; then \
			continue; \
		fi; \
		if grep -q "[[:space:]]$$h\([[:space:]]\|$$\)" /etc/hosts 2>/dev/null; then \
			continue; \
		fi; \
		echo "$(YELLOW)$$h does not resolve - adding 127.0.0.1 $$h to /etc/hosts (requires sudo)...$(NC)"; \
		echo "127.0.0.1 $$h" | sudo tee -a /etc/hosts >/dev/null && \
			echo "  $(GREEN)✓ added $$h$(NC)" || \
			echo "  $(RED)Could not add $$h - the browser may fail to reach the issuer$(NC)"; \
	done

# =============================================================================
# Mock Registration
# =============================================================================

TENANT_ID ?= default

register-mocks: ## Register mock verifier with backend
	@echo "$(GREEN)Registering mock services...$(NC)"
	@curl -sf -X POST $(ADMIN_URL)/admin/tenants/$(TENANT_ID)/verifiers \
		-H "Authorization: Bearer $(ADMIN_TOKEN)" \
		-H "Content-Type: application/json" \
		-d '{"name":"Mock Verifier","url":"$(MOCK_VERIFIER_URL)"}' && \
		echo "  Mock verifier registered" || \
		echo "  $(YELLOW)Warning: Could not register mock verifier$(NC)"

# client_id is required, not cosmetic: without it, wallet-backend's engine
# defaults to the OID4VCI §7.1 "unregistered client" convention
# (client_id = redirect_uri), which vc-apigw's static clients map (keyed by
# name, e.g. "e2e-test-client") never matches - every web-initiated
# authorization_code credential (any auth_provider: oidc scope) then fails
# vc-apigw's PAR endpoint with invalid_client. "e2e-test-client" is the same
# client fixtures/vc-config.yaml's redirect_uri list is kept in sync with
# (see its own comment) - matches fly-up.py's register_vc_services() (Fly
# environments hit and fixed the identical bug independently).
register-vc-services: ## Register VC issuer and verifier with backend (scripts/bootstrap.py - shared with fly-up and env-admin's storage reset)
	@echo "$(GREEN)Registering VC services with wallet backend...$(NC)"
	@# The issuer must be registered under the SAME identity vc-apigw puts in
	@# its own metadata's "credential_issuer" (OpenID4VCI requires the two to
	@# match): VC_APIGW_PUBLIC_URL for the plain VC=yes path (see its
	@# definition above), the tunnel URL under TUNNELS=yes.
	@_VC_APIGW_REG_URL="$(VC_APIGW_PUBLIC_URL)"; \
	_VC_VERIFIER_REG_URL="$(VC_VERIFIER_PUBLIC_URL)"; \
	if [ -f .env.tunnel ]; then \
		. ./.env.tunnel; \
		if [ -n "$${TUNNEL_VC_APIGW_URL:-}" ]; then _VC_APIGW_REG_URL="$$TUNNEL_VC_APIGW_URL"; fi; \
		if [ -n "$${TUNNEL_VC_VERIFIER_URL:-}" ]; then _VC_VERIFIER_REG_URL="$$TUNNEL_VC_VERIFIER_URL"; fi; \
	fi; \
	python3 scripts/bootstrap.py --admin-url "$(ADMIN_URL)" --admin-token "$(_EFFECTIVE_ADMIN_TOKEN)" \
		--issuer-url "$$_VC_APIGW_REG_URL" --verifier-url "$$_VC_VERIFIER_REG_URL" --tenant "$(TENANT_ID)" || \
		echo "  $(YELLOW)Warning: VC service registration failed - the wallet has no issuer/verifier until it succeeds$(NC)"

# =============================================================================
# Golden Release Resolution
# =============================================================================
# Fetches golden-releases.yaml from siros-conformance and generates .env.golden
# with image env vars for docker compose.

# Service → env var / image registry mapping (matches siros-conformance)
define GOLDEN_AWK
BEGIN { in_release=0; in_images=0 }
/^default:/ { default_release=$$2 }
/^  [a-z]/ {
  sub(/:$$/, "", $$1);
  current_release=$$1;
  if (release == "default" && current_release == default_release) in_release=1;
  else if (current_release == release) in_release=1;
  else in_release=0;
  in_images=0;
}
in_release && /images:/ { in_images=1; next }
in_images && /^      [a-z]/ {
  sub(/:$$/, "", $$1);
  gsub(/^ +/, "", $$1);
  svc=$$1; tag=$$2;
  gsub(/"/, "", tag);
  if (svc == "wallet-frontend")   printf "WALLET_FRONTEND_IMAGE=ghcr.io/sirosfoundation/wallet-frontend:%s\n", tag;
  if (svc == "go-wallet-backend") printf "WALLET_BACKEND_IMAGE=ghcr.io/sirosfoundation/go-wallet-backend:%s\n", tag;
  if (svc == "go-trust")          printf "GO_TRUST_IMAGE=ghcr.io/sirosfoundation/go-trust:%s\n", tag;
  if (svc == "vc-issuer")         printf "VC_ISSUER_IMAGE=ghcr.io/sirosfoundation/vc/issuer:%s\n", tag;
  if (svc == "vc-verifier")       printf "VC_VERIFIER_IMAGE=ghcr.io/sirosfoundation/vc/verifier:%s\n", tag;
  if (svc == "vc-apigw")          printf "VC_APIGW_IMAGE=ghcr.io/sirosfoundation/vc/apigw:%s\n", tag;
  if (svc == "vc-registry")       printf "VC_REGISTRY_IMAGE=ghcr.io/sirosfoundation/vc/registry:%s\n", tag;
}
in_images && /^    [a-z]/ { in_images=0 }
endef
export GOLDEN_AWK

fetch-golden-env:
	@echo "$(GREEN)Fetching golden release ($(_GOLDEN_RELEASE))...$(NC)"
	@curl -sfL "$(GOLDEN_RELEASES_URL)" -o $(GOLDEN_RELEASES_CACHE) || \
		{ echo "$(RED)Failed to fetch golden-releases.yaml$(NC)"; exit 1; }
	@awk -v release="$(_GOLDEN_RELEASE)" "$$GOLDEN_AWK" $(GOLDEN_RELEASES_CACHE) > .env.golden
	@if [ ! -s .env.golden ]; then \
		echo "$(RED)No images found for release '$(_GOLDEN_RELEASE)'.$(NC)"; \
		echo "Available releases:"; \
		awk '/^  [a-z].*:$$/ { sub(/:$$/, "", $$1); printf "  %s\n", $$1 }' $(GOLDEN_RELEASES_CACHE); \
		rm -f .env.golden; \
		exit 1; \
	fi

# =============================================================================
# Cleanup
# =============================================================================

clean: ## Remove all containers, volumes and build cache
	@echo "$(YELLOW)Cleaning up...$(NC)"
	-@{ [ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; \
		[ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; \
		docker compose $(COMPOSE_FILES) down -v --remove-orphans; }
	-@{ [ -f .env.tunnel ] && . ./.env.tunnel && export TUNNEL_FRONTEND_URL TUNNEL_BACKEND_URL TUNNEL_ENGINE_URL TUNNEL_RPID TUNNEL_VC_VERIFIER_URL TUNNEL_VC_APIGW_URL || true; \
		[ -f .env.android ] && . ./.env.android && export APK_KEY_HASH || true; \
		docker compose $(COMPOSE_FILES) down -v --remove-orphans 2>/dev/null; }
	@echo "$(YELLOW)Pruning build cache for project images...$(NC)"
	-docker builder prune -f --filter label=com.docker.compose.project 2>/dev/null || true
	@echo "$(GREEN)Done. Run 'make up' to rebuild from scratch.$(NC)"

# =============================================================================
# PKI Generation
# =============================================================================

pki: ## Generate fresh PKI (signing keys and certificates)
	@echo "$(GREEN)Generating PKI...$(NC)"
	cd fixtures && ./create-pki.sh

# WRPAC/WRPRC material comes from siros-wrpac-tool, a separate repo: under CIR
# (EU) 2025/848 issuers and verifiers alike are registered wallet-relying
# parties, each holding an access certificate and a registration certificate.
# create-pki.sh cannot produce these - a WRPRC is a signed JWT against a
# register, not something openssl can mint.
#
# Publishes the anchors as both a TS 119 602 LoTE and a TS 119 612 TSL, because
# go-trust reads either and a real deployment has to support both.
wrpac-pki: ## Generate WRPAC/WRPRC trust anchors and client certificates (needs ../siros-wrpac-tool)
	@echo "$(GREEN)Generating WRPAC/WRPRC material...$(NC)"
	cd fixtures && ./create-wrpac-pki.sh

# Blind BBS needs its own key pair, and it cannot come from create-pki.sh:
# a BBS secret is a BLS12-381 scalar consumed inside the signing algebra,
# not an ECDSA key that signs a digest, so openssl cannot make one and no
# PKCS#11 HSM can hold one. zk-cred-bbs ships the generator.
#
# Both halves land in the gitignored fixtures/vc-pki/, like every other
# private key here, and an environment picks them up from there via its
# bbs_public_key_file / bbs_secret_key_file keys (see environments/bbs.yaml)
# - nothing has to be pasted anywhere afterwards.
bbs-keys: ## Generate the issuer's blind BBS key pair into fixtures/vc-pki/
	@echo "$(GREEN)Generating blind BBS issuer key pair...$(NC)"
	cd fixtures && ./create-bbs-keys.sh

# =============================================================================
# Helm-rendered config (PDP=helm) — see scripts/render-helm-config.py
# =============================================================================

vc-config-parity: ## Render chart/ for compose + fly-gdc and diff against fixtures/vc-config-golden (--update re-seeds; read the diff first)
	@command -v helm >/dev/null 2>&1 || { echo "$(RED)Error: helm not found - https://helm.sh/docs/intro/install/$(NC)"; exit 1; }
	python3 scripts/vc-config-parity.py --chart-dir "$(CHART_PATH)" $(PARITY_ARGS)

# fixtures/bin/healthcheck - the probe docker-compose.vc-services.yml runs
# as each vc service's healthcheck. vc builds every service from
# dockerfiles/worker, whose runtime stage is gcr.io/distroless/cc-debian12:
# no shell, no curl, so a ["CMD", "curl", ...] healthcheck cannot execute
# and the container never reports healthy. Built for the Docker daemon's
# own OS/arch so it still runs when the daemon is a different platform.
healthcheck-bin: ## Build fixtures/bin/healthcheck (static probe for the distroless vc images)
	@command -v go >/dev/null 2>&1 || { echo "$(RED)Error: go not found - needed to build fixtures/bin/healthcheck$(NC)"; exit 1; }
	@_OS=$$(docker version --format '{{.Server.Os}}' 2>/dev/null || echo linux); \
	_ARCH=$$(docker version --format '{{.Server.Arch}}' 2>/dev/null || echo amd64); \
	if [ ! -x fixtures/bin/healthcheck ] || [ tools/healthcheck/main.go -nt fixtures/bin/healthcheck ]; then \
		echo "$(YELLOW)Building healthcheck probe for $$_OS/$$_ARCH...$(NC)"; \
		mkdir -p fixtures/bin; \
		( cd tools/healthcheck && CGO_ENABLED=0 GOOS="$$_OS" GOARCH="$$_ARCH" GOWORK=off \
			go build -trimpath -ldflags '-w -s' -o ../../fixtures/bin/healthcheck . ) || exit 1; \
		chmod 0755 fixtures/bin/healthcheck; \
	fi
render-helm-config: ## Render wallet-backend/PDP/vc-services config from the in-repo chart (chart/) (ANDROID_APPS=pkg=fingerprint,... adds debug/Play Store keys; ENV=<name> layers environments/<name>.yaml)
	@command -v helm >/dev/null 2>&1 || { echo "$(RED)Error: helm not found - this renders config via 'helm template' - https://helm.sh/docs/intro/install/$(NC)"; exit 1; }
	@_HASHES=$$(python3 scripts/android_apps.py --apk-key-hashes $(if $(ANDROID_APPS),--android-app "$(ANDROID_APPS)") 2>/dev/null); \
	_FLAGS=""; \
	for h in $$_HASHES; do _FLAGS="$$_FLAGS --android-apk-key-hash $$h"; done; \
	for h in $(VC_HOSTNAMES); do _FLAGS="$$_FLAGS --hostname $$h"; done; \
	$(if $(call _truthy,$(CONFORMANCE)),_FLAGS="$$_FLAGS --hostname issuer=vc-proxy:8443 --hostname issuerRegistry=vc-proxy:8445";) \
	if [ -n "$(call _truthy,$(TUNNELS))" ] && [ -f .env.tunnel ]; then \
		. ./.env.tunnel; \
		for h in "issuer=$${TUNNEL_VC_APIGW_URL#https://}" \
		         "verifier=$${TUNNEL_VC_VERIFIER_URL#https://}" \
		         "walletFrontend=$${TUNNEL_FRONTEND_URL#https://}" \
		         "walletBackend=$${TUNNEL_BACKEND_URL#https://}"; do \
			case "$$h" in *=) ;; *) _FLAGS="$$_FLAGS --hostname $$h" ;; esac; \
		done; \
	fi; \
	python3 scripts/render-helm-config.py --chart-dir "$(CHART_PATH)" $$_FLAGS \
		--dc-api-enable "$(if $(call _truthy,$(DC_API)),true,false)" \
		$(if $(MINI_OIDC_URL),--mini-oidc-url "$(MINI_OIDC_URL)") \
		$(if $(_REGISTRY_EXTERNAL),--credential-registries "$(CREDENTIAL_REGISTRIES)") \
		$(if $(ENV),--env "$(ENV)" --env-values) \
		$(if $(ZK_CIRCUITS_SOURCES),--zk-circuits-source "$(ZK_CIRCUITS_SOURCES)")

# =============================================================================
# Fly.io — named ephemeral environments (see scripts/fly-up.py, fly-down.py)
# =============================================================================

WALLET_ATTESTATION ?= yes

fly-up: ## Deploy a named Fly.io environment (make fly-up ENV=<name> [REGION=<code>] [IMAGES=comp=ref,...] [ANDROID_APPS=pkg=fingerprint,...] [CONFORMANCE=yes] [TRUSTED_ISSUERS=url,...] [TRUSTED_VERIFIERS=identity,...] [TRUSTED_VERIFIER_ROOTS=path,...] [ZK_CIRCUITS_SOURCES=url,...] [RICAL_PROVIDER_URL=url] [RICAL_ROOT_CERT=path] [WALLET_ATTESTATION=no, default: yes] [DC_API_ENABLE=true|false]) - if environments/<name>.yaml exists, its persisted defaults are merged in first (see `make env-show ENV=<name>`); CLI flags here add to/override it for this run only
	@if [ -z "$(ENV)" ]; then \
		echo "$(RED)Error: ENV=<name> is required, e.g. make fly-up ENV=demo1$(NC)"; \
		exit 1; \
	fi
	@command -v flyctl >/dev/null 2>&1 || { echo "$(RED)Error: flyctl not found - https://fly.io/docs/flyctl/install/$(NC)"; exit 1; }
	@command -v helm >/dev/null 2>&1 || { echo "$(RED)Error: helm not found - fly-up renders config via 'helm template' - https://helm.sh/docs/intro/install/$(NC)"; exit 1; }
	python3 scripts/fly-up.py --env "$(ENV)" --chart-dir "$(CHART_PATH)" --images "$(IMAGES)" \
		$(if $(ANDROID_APPS),--android-app "$(ANDROID_APPS)") \
		$(if $(call _truthy,$(CONFORMANCE)),--conformance) \
		$(if $(TRUSTED_ISSUERS),--trusted-issuer "$(TRUSTED_ISSUERS)") \
		$(if $(TRUSTED_VERIFIERS),--trusted-verifier "$(TRUSTED_VERIFIERS)") \
		$(if $(TRUSTED_VERIFIER_ROOTS),--trusted-verifier-root "$(TRUSTED_VERIFIER_ROOTS)") \
		$(if $(ZK_CIRCUITS_SOURCES),--zk-circuits-source "$(ZK_CIRCUITS_SOURCES)") \
		$(if $(RICAL_PROVIDER_URL),--rical-provider-url "$(RICAL_PROVIDER_URL)") \
		$(if $(RICAL_ROOT_CERT),--rical-root-cert "$(RICAL_ROOT_CERT)") \
		$(if $(call _truthy,$(WALLET_ATTESTATION)),--wallet-attestation) \
		$(if $(DC_API_ENABLE),--dc-api-enable "$(DC_API_ENABLE)") \
		$(if $(call _truthy,$(SINGLE_MACHINE)),--single-machine) \
		$(if $(_REGISTRY_EXTERNAL),--credential-registries "$(CREDENTIAL_REGISTRIES)")
		$(if $(REGION),--region "$(REGION)")

fly-stop: ## Stop every machine of a Fly environment but keep its apps and data (make fly-stop ENV=<name> [ORG=<org>]); fly-start brings it back
	@if [ -z "$(ENV)" ]; then echo "$(RED)Error: ENV=<name> is required$(NC)"; exit 1; fi
	python3 scripts/fly-power.py stop --env "$(ENV)" $(if $(ORG),--org "$(ORG)") $(if $(call _truthy,$(SINGLE_MACHINE)),--single-machine)

fly-start: ## Start a stopped Fly environment, in deploy order, waiting for health (make fly-start ENV=<name> [ORG=<org>])
	@if [ -z "$(ENV)" ]; then echo "$(RED)Error: ENV=<name> is required$(NC)"; exit 1; fi
	python3 scripts/fly-power.py start --env "$(ENV)" $(if $(ORG),--org "$(ORG)") $(if $(call _truthy,$(SINGLE_MACHINE)),--single-machine)

fly-down: ## Tear down a named Fly.io environment (make fly-down ENV=<name> [KEEP_DATA=yes] - KEEP_DATA leaves the Mongo apps and their volumes, machines stopped, so the next fly-up finds the data again)
	@if [ -z "$(ENV)" ]; then \
		echo "$(RED)Error: ENV=<name> is required, e.g. make fly-down ENV=demo1$(NC)"; \
		exit 1; \
	fi
	python3 scripts/fly-down.py --env "$(ENV)" $(if $(call _truthy,$(KEEP_DATA)),--keep-data) $(if $(call _truthy,$(SINGLE_MACHINE)),--single-machine)

fly-storage-clear: ## Wipe a Fly environment's data through its env-admin app and re-register issuer/verifier (make fly-storage-clear ENV=<name>)
	@if [ -z "$(ENV)" ]; then \
		echo "$(RED)Error: ENV=<name> is required, e.g. make fly-storage-clear ENV=demo1$(NC)"; \
		exit 1; \
	fi
	python3 scripts/storage.py clear --target fly --env "$(ENV)" $(if $(call _truthy,$(YES)),--yes)

fly-status: ## Show Fly app status for a named environment (make fly-status ENV=<name>)
	@if [ -z "$(ENV)" ]; then \
		echo "$(RED)Error: ENV=<name> is required, e.g. make fly-status ENV=demo1$(NC)"; \
		exit 1; \
	fi
	@for c in $$(python3 -c "import sys; sys.path.insert(0, 'scripts'); from fly_common import COMPONENTS, CONFORMANCE_COMPONENTS, with_optional_components; from env_config import load_environment_config; cfg=load_environment_config('$(ENV)'); print(' '.join(c['name'] for c in with_optional_components(COMPONENTS, cfg['images']) + CONFORMANCE_COMPONENTS))"); do \
		flyctl status -a "sirosid-$(ENV)-$$c" 2>&1 | head -5; \
		echo ""; \
	done

env-show: ## Print a named environment's persisted config (make env-show ENV=<name>) - what `make fly-up ENV=<name>` will merge in from environments/<name>.yaml, if any
	@if [ -z "$(ENV)" ]; then \
		echo "$(RED)Error: ENV=<name> is required, e.g. make env-show ENV=gdc$(NC)"; \
		exit 1; \
	fi
	python3 scripts/env_config.py --env "$(ENV)"

# =============================================================================
# Setup — clone sibling repositories
# =============================================================================

# repo:branch pairs — override GITHUB_ORG to use a different remote
SETUP_REPOS := \
	wallet-frontend:release/sirosid \
	wallet-common:release/sirosid \
	go-wallet-backend:main \
	go-trust:main \
	vc:main \
	facetec-api:main

setup: ## Bootstrap a checkout: clone the sibling repos, install the boot manager into .venv and launch it (NO_LAUNCH=yes to skip the launch)
	@echo "$(GREEN)Setting up sibling repositories...$(NC)"
	@for entry in $(SETUP_REPOS); do \
		repo=$${entry%%:*}; \
		branch=$${entry#*:}; \
		dir="../$${repo}"; \
		if [ -d "$$dir" ]; then \
			printf "  %-24s $(YELLOW)exists$(NC) (%s)\n" "$$repo" "$$(git -C $$dir branch --show-current 2>/dev/null || echo 'not a git repo')"; \
		else \
			echo "  Cloning $$repo (branch $$branch)..."; \
			git clone -b "$$branch" "$(GITHUB_ORG)/$$repo.git" "$$dir" && \
				printf "  %-24s $(GREEN)cloned$(NC) ($$branch)\n" "$$repo" || \
				printf "  %-24s $(RED)failed$(NC)\n" "$$repo"; \
		fi; \
	done
	@$(MAKE) --no-print-directory _install-bootmgr
	@echo ""
	@echo "$(GREEN)Done.$(NC) Launch the boot manager any time with 'make boot', or 'make up' to start the stack directly."
	@if [ -t 0 ] && [ -z "$(NO_LAUNCH)" ]; then "$(VENV)/bin/sirosid-dev"; fi

# The boot manager (bootmgr/, a Textual TUI over everything in this Makefile)
# is part of `make setup` - one bootstrap target, not two. Kept as its own
# hidden step so setup's clone loop and the venv install stay readable.
VENV ?= .venv

_install-bootmgr:
	@command -v python3 >/dev/null 2>&1 || { echo "$(RED)Error: python3 not found$(NC)"; exit 1; }
	@if [ ! -x "$(VENV)/bin/python" ]; then \
		echo "$(GREEN)Creating $(VENV)...$(NC)"; \
		python3 -m venv "$(VENV)" || { echo "$(RED)python3 -m venv failed - on Debian/Ubuntu: sudo apt install python3-venv$(NC)"; exit 1; }; \
	fi
	@echo "$(GREEN)Installing the boot manager into $(VENV)...$(NC)"
	@"$(VENV)/bin/pip" install --quiet --upgrade pip
	@"$(VENV)/bin/pip" install --quiet -e ./bootmgr
	@echo "$(GREEN)Boot manager installed$(NC) ($(VENV)/bin/sirosid-dev)"

boot: ## Launch the boot manager (run `make setup` first)
	@if [ ! -x "$(VENV)/bin/sirosid-dev" ]; then \
		echo "$(RED)Boot manager not installed - run: make setup$(NC)"; exit 1; \
	fi
	@"$(VENV)/bin/sirosid-dev"

storage-status: ## Show every store the local stack has: mode (volume/memory), size, whether it persists (ENV=<name> to use that environment's options)
	@python3 scripts/storage.py status --target local $(if $(ENV),--env "$(ENV)")

storage-clear: ## Wipe the local stack's data and re-register issuer/verifier - via env-admin while the stack is up (no restart of the stack needed), via the volumes when it is down (YES=yes skips the prompt)
	@python3 scripts/storage.py clear --target local $(if $(ENV),--env "$(ENV)") $(if $(call _truthy,$(YES)),--yes)

# vc-apigw's datastore API (/api/v1/datastore/*) takes a Bearer JWT signed
# with the per-target key scripts/api_auth.py generates at render time;
# these mint it from the rendered config. ENV=<name> targets that Fly
# environment, otherwise the local stack.
datastore-token: ## Print a short-lived admin token for vc-apigw's /api/v1 (ENV=<name> for a Fly environment)
	@python3 scripts/datastore.py $(if $(ENV),--env "$(ENV)") token

datastore-search: ## List vc-apigw datastore documents (SCOPE=<scope> to filter, ENV=<name> for a Fly environment)
	@python3 scripts/datastore.py $(if $(ENV),--env "$(ENV)") search $(if $(SCOPE),--scope "$(SCOPE)")

datastore-upload: ## Add bootstrapping documents to a running environment without a wipe: FILE=fixtures/vc-bootstrapping/<scope>.json (ENV=<name> for a Fly environment)
	@test -n "$(FILE)" || { echo "usage: make datastore-upload FILE=fixtures/vc-bootstrapping/<scope>.json [ENV=<name>]"; exit 2; }
	@python3 scripts/datastore.py $(if $(ENV),--env "$(ENV)") upload "$(FILE)"

ts12-card-offer: ## The fake bank's on-demand TS12 SCA-Card offer: [ENV=<name>] [NETWORK=<network>] - mints and prints the QR the Pixel scans
	@python3 scripts/ts12_card_offer.py $(if $(ENV),--env $(ENV),) $(if $(NETWORK),--network $(NETWORK),)

datastore-offer: ## Mint a pre-authorized credential offer for cross-device issuance: SCOPE=<scope> [DOCUMENT_ID=<id>] [QR=yes] [ENV=<name>]
	@test -n "$(SCOPE)" || { echo "usage: make datastore-offer SCOPE=<scope> [DOCUMENT_ID=<id>] [QR=yes] [ENV=<name>]"; exit 2; }
	@python3 scripts/datastore.py $(if $(ENV),--env "$(ENV)") offer --scope "$(SCOPE)" $(if $(DOCUMENT_ID),--document-id "$(DOCUMENT_ID)") $(if $(QR),--qr)

datastore-sync: ## Make a running environment's datastore and identity mappings match fixtures/vc-bootstrapping (DRY_RUN=yes to preview, SCOPE=<scope> to narrow, ENV=<name> for a Fly environment)
	@python3 scripts/datastore.py $(if $(ENV),--env "$(ENV)") sync $(if $(SCOPE),--scope "$(SCOPE)") $(if $(DRY_RUN),--dry-run)

# =============================================================================
# R2PS Service
# =============================================================================

r2ps-setup: ## Verify R2PS service health and show status
	@./scripts/setup-r2ps.sh

# =============================================================================
# Cloudflare Tunnels (on-demand TLS domains for mobile/external testing)
# =============================================================================

ensure-tunnels: ## Ensure Cloudflare quick tunnels exist for TUNNELS=yes
	@./scripts/tunnel.sh ensure

tunnel: ## Start Cloudflare quick tunnels (no account needed) and show URLs
	@./scripts/tunnel.sh start

tunnel-stop: ## Stop Cloudflare tunnels and clean up
	@./scripts/tunnel.sh stop

tunnel-status: ## Show active tunnel URLs and process status
	@./scripts/tunnel.sh status

restart-with-tunnels: ## Restart the stack using Cloudflare tunnel URLs
	@echo "$(YELLOW)restart-with-tunnels is deprecated.$(NC)"
	@echo "  Use: make up TUNNELS=yes [your other options]"
	@$(MAKE) --no-print-directory up TUNNELS=yes

# =============================================================================
# Android SDK Development
# =============================================================================

SDK_PATH ?= ../siros-sdk-kotlin
APP_PACKAGE ?= org.siros.sdk.sample

android-setup: ## Configure local env for Android SDK testing (generates assetlinks.json, configures ADB)
	@./scripts/setup-android.sh --package $(APP_PACKAGE)

android-config: ## Generate Android-specific VC config overlay file
	@./scripts/android-test.sh config

android-up: android-config ## Start Android overlay services (SDK_REBUILD=yes to rebuild Rust crates + SDK first)
	@docker network inspect e2e-test-network >/dev/null 2>&1 || docker network create e2e-test-network
	$(if $(call _truthy,$(SDK_REBUILD)),@./scripts/android-test.sh rebuild)
	@docker compose -f docker-compose.test.yml \
		-f docker-compose.vc-services.yml \
		-f docker-compose.mongodb.yml \
		-f docker-compose.go-trust.yml \
		-f docker-compose.go-trust-allow.yml \
		$(if $(call _truthy,$(R2PS)),-f docker-compose.r2ps.yml) \
		-f docker-compose.android.yml \
		up -d

android-down: ## Stop Android overlay services
	@docker compose -f docker-compose.test.yml \
		-f docker-compose.vc-services.yml \
		-f docker-compose.mongodb.yml \
		-f docker-compose.go-trust.yml \
		-f docker-compose.go-trust-allow.yml \
		$(if $(call _truthy,$(R2PS)),-f docker-compose.r2ps.yml) \
		-f docker-compose.android.yml \
		down

android-full: ## Run full Android test flow (config + build + deploy + register + launch)
	@SDK_REBUILD=$(SDK_REBUILD) ./scripts/android-test.sh full

android-restart: ## Restart Android test services and relaunch app
	@./scripts/android-test.sh restart

android-launch: ## Launch the installed Android sample app and print a log snapshot
	@./scripts/android-test.sh launch

android-logs: ## Follow Android sample app logs
	@./scripts/android-test.sh logs

android-test: ## Build, deploy, and test Android SDK sample app (use CMD= for subcommands: build|rebuild|deploy|launch|register|restart|logs|snapshot)
	@./scripts/android-test.sh $(CMD)

# =============================================================================
# USB Android Device Development (physical device via USB)
# =============================================================================

usb-android-setup: ## Set up USB device: port forwarding + assetlinks + config
	@./scripts/setup-android.sh --package $(APP_PACKAGE)
	@./scripts/usb-android-test.sh setup
	@./scripts/usb-android-test.sh config

usb-android-config: ## Generate USB-specific VC config overlay (localhost via adb reverse)
	@./scripts/usb-android-test.sh config

usb-android-up: usb-android-config ## Start USB Android overlay services (SDK_REBUILD=yes to rebuild)
	@docker network inspect e2e-test-network >/dev/null 2>&1 || docker network create e2e-test-network
	$(if $(call _truthy,$(SDK_REBUILD)),@./scripts/usb-android-test.sh rebuild)
	@docker compose -f docker-compose.test.yml \
		-f docker-compose.vc-services.yml \
		-f docker-compose.mongodb.yml \
		-f docker-compose.go-trust.yml \
		-f docker-compose.go-trust-allow.yml \
		$(if $(call _truthy,$(R2PS)),-f docker-compose.r2ps.yml) \
		-f docker-compose.android-usb.yml \
		up -d
	@./scripts/usb-android-test.sh setup

usb-android-down: ## Stop USB Android overlay services
	@docker compose -f docker-compose.test.yml \
		-f docker-compose.vc-services.yml \
		-f docker-compose.mongodb.yml \
		-f docker-compose.go-trust.yml \
		-f docker-compose.go-trust-allow.yml \
		$(if $(call _truthy,$(R2PS)),-f docker-compose.r2ps.yml) \
		-f docker-compose.android-usb.yml \
		down
	@./scripts/usb-android-test.sh teardown

usb-android-full: ## Run full USB Android test flow (setup + build + deploy + register + launch)
	@SDK_REBUILD=$(SDK_REBUILD) ./scripts/usb-android-test.sh full

usb-android-restart: ## Restart USB Android test services and relaunch app
	@./scripts/usb-android-test.sh restart

usb-android-launch: ## Launch the installed Android sample app on USB device
	@./scripts/usb-android-test.sh launch

usb-android-logs: ## Follow Android sample app logs from USB device
	@./scripts/usb-android-test.sh logs

usb-android-status: ## Show USB device info, port forwarding, and app status
	@./scripts/usb-android-test.sh status

usb-android-test: ## Build, deploy, and test on USB device (use CMD= for subcommands: setup|teardown|status|build|rebuild|deploy|launch|register|restart|logs|snapshot|test-wsca)
	@./scripts/usb-android-test.sh $(CMD)

usb-android-test-wsca: ## Run WSCA lifecycle conformance tests on USB device (R2PS_URL / FIDO2_ENABLED)
	@./scripts/usb-android-test.sh test-wsca

# =============================================================================
# Conformance Results
# =============================================================================

CONFORMANCE_RESULTS_DIR ?= ./conformance-results
SIROS_CONFORMANCE_DIR ?= ../siros-conformance

usb-android-conformance: ## Run OID4VCI/VP conformance tests on USB device (PLAN=vci|vp|all)
	node run-android-usb-conformance.mjs --plan $(or $(PLAN),all) --results-dir $(CONFORMANCE_RESULTS_DIR)

publish-conformance-results: ## Publish conformance results to siros-conformance GitHub Pages
	@test -d "$(CONFORMANCE_RESULTS_DIR)" || { echo "ERROR: No results in $(CONFORMANCE_RESULTS_DIR). Run 'make usb-android-conformance' first."; exit 1; }
	@test -d "$(SIROS_CONFORMANCE_DIR)" || { echo "ERROR: siros-conformance repo not found at $(SIROS_CONFORMANCE_DIR)"; exit 1; }
	cd $(SIROS_CONFORMANCE_DIR) && node scripts/publish-pages.mjs \
		$(abspath $(CONFORMANCE_RESULTS_DIR)) \
		--run-id "local-$$(date +%Y%m%d-%H%M%S)" \
		--run-url ""
