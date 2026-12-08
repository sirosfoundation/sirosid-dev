#!/usr/bin/env bash
#
# Create PKI certificates and keys for E2E testing with VC services.
#
# This script generates:
# - Root CA certificate and key
# - EC P-256 signing keys with certificate chain (for SD-JWT signing)
# - EC P-256 wallet-provider key attestation signing key + cert chain
#
# Usage:
#   ./create-pki.sh
#   PKI_DIR_OVERRIDE=/path/to/env-pki ./create-pki.sh   # e.g. per Fly environment
#   SIGNING_CERT_ISSUER_URL=https://issuer.example ./create-pki.sh
#   SIGNING_CERT_VERIFIER_HOST=verifier.example ./create-pki.sh
#
# SIGNING_CERT_ISSUER_URL adds a URI SAN naming the credential issuer to the
# signing certificate. mdoc verifiers derive an mDL's issuer identity from its
# DS certificate (vc's extractMDocIssuerID: URI SAN first, then DNS SAN), and
# trust decisions key on that identity - on Fly the PDP's mdociaca allowlist
# holds the environment's public vc-apigw URL. Without it, the first DNS SAN
# (localhost) wins and every mDL this PKI signs is "issued by
# https://localhost": the wallet warns at issuance and the environment's own
# vc-verifier rejects the presentation with "issuer not trusted". Unset for
# the docker-compose stack, where localhost IS the identity.
#
# SIGNING_CERT_VERIFIER_HOST adds a DNS SAN naming the vc-verifier's public host. The verifier's OpenID4VP
# client_id is `x509_san_dns:<that host>` and it signs its request objects with this same certificate (the key
# is shared with the issuer's DS certificate), so a strict wallet or relying party checking the client_id against
# the request's x5c leaf rejects it when the SAN is missing. Re-issued from the existing key and CA exactly like
# the issuer URI: neither the key nor the root changes, so already-issued credentials keep verifying. A test or
# demo shortcut: a deployment that signs credentials for real should keep separate issuer and verifier keys.
#
# Each artifact group is independently guarded by its own file-existence
# check, so re-running after adding a new artifact group only generates what's
# missing - existing keys already relied upon elsewhere (hardcoded thumbprints,
# mounted volumes) are never regenerated/invalidated.
#
# The generated keys are for testing only and should not be used in production.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKI_DIR="${PKI_DIR_OVERRIDE:-${SCRIPT_DIR}/vc-pki}"

echo "Creating PKI directory: ${PKI_DIR}"
mkdir -p "${PKI_DIR}"

if [ -f "${PKI_DIR}/rootCA.key" ]; then
    echo "Root CA key already exists, skipping."
else
    echo "Generating Root CA key..."
    openssl genrsa -out "${PKI_DIR}/rootCA.key" 2048
fi

# The root certificate is re-issued from the existing key whenever it lacks
# basicConstraints CA:TRUE. Earlier versions of this script self-signed a v3
# certificate with no extensions at all, and Go's x509 (go-trust's mdociaca
# registry, go-wallet-backend) refuses such a parent outright - "parent
# certificate cannot sign this kind of certificate" - so nothing chaining to
# it ever validated there, however the leaves were shaped. Same key, same
# subject, so the key-id-based AuthorityKeyIdentifier on every leaf already
# issued keeps chaining to the new certificate; only the certificate file
# (public, rewritten on every deploy) changes.
root_ca_current() {
    [ -f "${PKI_DIR}/rootCA.crt" ] || return 1
    openssl x509 -in "${PKI_DIR}/rootCA.crt" -noout -ext basicConstraints 2>/dev/null | grep -q "CA:TRUE"
}
if root_ca_current; then
    echo "Root CA certificate already current, skipping."
else
    if [ -f "${PKI_DIR}/rootCA.crt" ]; then
        echo "Re-issuing Root CA certificate (basicConstraints CA:TRUE) from the existing key..."
    else
        echo "Issuing Root CA certificate..."
    fi
    cat > /tmp/ca.conf <<EOF
[req]
default_bits       = 2048
prompt             = no
default_md         = sha256
distinguished_name = dn
x509_extensions    = v3_ca

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = Test PKI
CN = E2E Test Root CA

[v3_ca]
basicConstraints       = critical, CA:TRUE
keyUsage               = critical, keyCertSign, cRLSign
subjectKeyIdentifier   = hash
EOF

    openssl req -x509 -new -nodes -key "${PKI_DIR}/rootCA.key" -sha256 -days 3650 -out "${PKI_DIR}/rootCA.crt" -config /tmp/ca.conf
    rm -f /tmp/ca.conf
    # Chain files embed the root; rebuild the ones that exist so they carry
    # the certificate that was just issued rather than the one it replaced.
    if [ -f "${PKI_DIR}/signing_ec.crt" ]; then
        cat "${PKI_DIR}/signing_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/signing_ec_chain.pem"
    fi
    if [ -f "${PKI_DIR}/verifier_ec.crt" ]; then
        cat "${PKI_DIR}/verifier_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/verifier_ec_chain.pem"
    fi
fi

if [ -f "${PKI_DIR}/signing_ec_private.pem" ]; then
    echo "EC signing key pair already exists, skipping."
else
    echo "Generating EC P-256 signing key pair..."
    # Generate EC private key in PKCS8 format
    openssl ecparam -name prime256v1 -genkey -noout -out /tmp/signing_ec_raw.pem
    openssl pkcs8 -topk8 -nocrypt -in /tmp/signing_ec_raw.pem -out "${PKI_DIR}/signing_ec_private.pem"
    openssl ec -in "${PKI_DIR}/signing_ec_private.pem" -pubout -out "${PKI_DIR}/signing_ec_public.pem"
    # openssl defaults to 0600; make this world-readable so containers running
    # as a different uid (e.g. the E2E image's non-root user) can actually read
    # the bind-mounted file - test-only key material, no confidentiality need
    # within the local fixtures dir.
    chmod a+r "${PKI_DIR}/signing_ec_private.pem"
    rm -f /tmp/signing_ec_raw.pem
fi

# Re-issued (from the existing key) whenever the cert is missing or does not
# carry the requested issuer URI SAN - the key is what everything deployed
# depends on (Fly secrets, thumbprints); the certificate is a public file
# rewritten on every deploy, so changing it is safe.
SIGNING_CERT_URI_SAN_LINE=""
if [ -n "${SIGNING_CERT_ISSUER_URL:-}" ]; then
    SIGNING_CERT_URI_SAN_LINE="URI.1 = ${SIGNING_CERT_ISSUER_URL}"
fi
SIGNING_CERT_VERIFIER_SAN_LINE=""
if [ -n "${SIGNING_CERT_VERIFIER_HOST:-}" ]; then
    SIGNING_CERT_VERIFIER_SAN_LINE="DNS.4 = ${SIGNING_CERT_VERIFIER_HOST}"
fi
SIGNING_CERT_APIGW_SAN_LINE=""
if [ -n "${SIGNING_CERT_APIGW_HOST:-}" ]; then
    SIGNING_CERT_APIGW_SAN_LINE="DNS.5 = ${SIGNING_CERT_APIGW_HOST}"
fi
signing_cert_current() {
    [ -f "${PKI_DIR}/signing_ec.crt" ] || return 1
    local sans
    sans=$(openssl x509 -in "${PKI_DIR}/signing_ec.crt" -noout -ext subjectAltName 2>/dev/null)
    if [ -n "${SIGNING_CERT_ISSUER_URL:-}" ]; then
        grep -qF "URI:${SIGNING_CERT_ISSUER_URL}" <<<"$sans" || return 1
    fi
    if [ -n "${SIGNING_CERT_VERIFIER_HOST:-}" ]; then
        # ", " or line start before and ", " or line end after, so `verifier.example` does not match `x.verifier.example`.
        grep -qE "(^|[ ,])DNS:${SIGNING_CERT_VERIFIER_HOST//./\\.}(,|$)" <<<"$sans" || return 1
    fi
    if [ -n "${SIGNING_CERT_APIGW_HOST:-}" ]; then
        grep -qE "(^|[ ,])DNS:${SIGNING_CERT_APIGW_HOST//./\\.}(,|$)" <<<"$sans" || return 1
    fi
    return 0
}
if signing_cert_current; then
    echo "EC signing certificate already current, skipping."
else
    if [ -f "${PKI_DIR}/signing_ec.crt" ]; then
        echo "Re-issuing EC signing certificate (issuer URI SAN '${SIGNING_CERT_ISSUER_URL:-}', verifier DNS SAN '${SIGNING_CERT_VERIFIER_HOST:-}', apigw DNS SAN '${SIGNING_CERT_APIGW_HOST:-}') from the existing key..."
    else
        echo "Issuing EC signing certificate..."
    fi

    # Create CSR config for signing certificate
    cat > /tmp/signing_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = Credential Signing
CN = E2E Test Credential Signer
EOF

    # Create extension file for signing certificate
    cat > /tmp/signing_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
subjectAltName = @alt_names

[alt_names]
DNS.1 = localhost
DNS.2 = vc-issuer
DNS.3 = vc-verifier
${SIGNING_CERT_VERIFIER_SAN_LINE}
${SIGNING_CERT_APIGW_SAN_LINE}
${SIGNING_CERT_URI_SAN_LINE}
EOF

    # Generate CSR and sign with rootCA
    openssl req -new -key "${PKI_DIR}/signing_ec_private.pem" -out /tmp/signing_ec.csr -config /tmp/signing_ec.conf
    openssl x509 -req -in /tmp/signing_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
        -CAcreateserial -out "${PKI_DIR}/signing_ec.crt" -days 730 -sha256 -extfile /tmp/signing_ec.ext

    # Create certificate chain PEM (cert + CA)
    cat "${PKI_DIR}/signing_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/signing_ec_chain.pem"

    # Clean up signing temp files
    rm -f /tmp/signing_ec.csr /tmp/signing_ec.conf /tmp/signing_ec.ext
fi

# Dedicated SIROS verifier key: separate from the credential issuer's DS key.
if [ -f "${PKI_DIR}/verifier_ec_private.pem" ]; then
    echo "EC verifier key pair already exists, skipping."
else
    echo "Generating dedicated EC P-256 verifier key pair..."
    openssl ecparam -name prime256v1 -genkey -noout -out /tmp/verifier_ec_raw.pem
    openssl pkcs8 -topk8 -nocrypt -in /tmp/verifier_ec_raw.pem -out "${PKI_DIR}/verifier_ec_private.pem"
    openssl ec -in "${PKI_DIR}/verifier_ec_private.pem" -pubout -out "${PKI_DIR}/verifier_ec_public.pem"
    chmod a+r "${PKI_DIR}/verifier_ec_private.pem"
    rm -f /tmp/verifier_ec_raw.pem
fi

SIROS_VERIFIER_SAN_LINE=""
SIROS_VERIFIER_SAN_SECTION=""
if [ -n "${SIROS_VERIFIER_HOST:-}" ]; then
    SIROS_VERIFIER_SAN_LINE="DNS.1 = ${SIROS_VERIFIER_HOST}"
    SIROS_VERIFIER_SAN_SECTION="subjectAltName = @alt_names

[alt_names]
${SIROS_VERIFIER_SAN_LINE}"
fi
verifier_cert_current() {
    [ -f "${PKI_DIR}/verifier_ec.crt" ] || return 1
    if [ -n "${SIROS_VERIFIER_HOST:-}" ]; then
        openssl x509 -in "${PKI_DIR}/verifier_ec.crt" -noout -ext subjectAltName 2>/dev/null | grep -qE "(^|[ ,])DNS:${SIROS_VERIFIER_HOST//./\\.}(,|$)" || return 1
    fi
    return 0
}
if verifier_cert_current; then
    echo "EC verifier certificate already current, skipping."
else
    echo "Issuing dedicated EC verifier certificate..."
    cat > /tmp/verifier_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = SIROS Verifier
CN = E2E Test SIROS Verifier
EOF

    cat > /tmp/verifier_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
${SIROS_VERIFIER_SAN_SECTION}
EOF

    openssl req -new -key "${PKI_DIR}/verifier_ec_private.pem" -out /tmp/verifier_ec.csr -config /tmp/verifier_ec.conf
    openssl x509 -req -in /tmp/verifier_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
        -CAcreateserial -out "${PKI_DIR}/verifier_ec.crt" -days 730 -sha256 -extfile /tmp/verifier_ec.ext
    cat "${PKI_DIR}/verifier_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/verifier_ec_chain.pem"
    rm -f /tmp/verifier_ec.csr /tmp/verifier_ec.conf /tmp/verifier_ec.ext
fi

# Dedicated flow-core verifier key (siros-flow-core's OID4VP request
# signing): its own identity, separate from both the credential issuer's
# DS key and the siros-verifier's, chained to the SAME per-environment
# rootCA so a wallet that already trusts this environment trusts it.
if [ -n "${FLOW_CORE_HOST:-}" ]; then
    if [ ! -f "${PKI_DIR}/flow_ec_private.pem" ]; then
        echo "Generating dedicated EC P-256 flow-core verifier key pair..."
        openssl ecparam -name prime256v1 -genkey -noout -out /tmp/flow_ec_raw.pem
        openssl pkcs8 -topk8 -nocrypt -in /tmp/flow_ec_raw.pem -out "${PKI_DIR}/flow_ec_private.pem"
        chmod a+r "${PKI_DIR}/flow_ec_private.pem"
        rm -f /tmp/flow_ec_raw.pem
    fi
    flow_cert_current() {
        [ -f "${PKI_DIR}/flow_ec.crt" ] || return 1
        openssl x509 -in "${PKI_DIR}/flow_ec.crt" -noout -ext subjectAltName 2>/dev/null \
            | grep -qE "(^|[ ,])DNS:${FLOW_CORE_HOST//./\\.}(,|$)" || return 1
        return 0
    }
    if flow_cert_current; then
        echo "EC flow-core verifier certificate already current, skipping."
    else
        echo "Issuing dedicated EC flow-core verifier certificate..."
        cat > /tmp/flow_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST  = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = SIROS Flow Core
CN = E2E Test SIROS Flow Core
EOF
        cat > /tmp/flow_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${FLOW_CORE_HOST}
EOF
        openssl req -new -key "${PKI_DIR}/flow_ec_private.pem" -out /tmp/flow_ec.csr -config /tmp/flow_ec.conf
        openssl x509 -req -in /tmp/flow_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
            -CAcreateserial -out "${PKI_DIR}/flow_ec.crt" -days 730 -sha256 -extfile /tmp/flow_ec.ext
        cat "${PKI_DIR}/flow_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/flow_ec_chain.pem"
        rm -f /tmp/flow_ec.csr /tmp/flow_ec.conf /tmp/flow_ec.ext
    fi
    # The embedded issuer's credential-signing key: SEPARATE identity
    # (the siros-verifier rule — the request-signing key is never the
    # credential-signing key).
    if [ ! -f "${PKI_DIR}/flow_issuer_ec_private.pem" ]; then
        echo "Generating EC P-256 flow-core issuer signing key..."
        openssl ecparam -name prime256v1 -genkey -noout -out /tmp/flow_issuer_ec_raw.pem
        openssl pkcs8 -topk8 -nocrypt -in /tmp/flow_issuer_ec_raw.pem -out "${PKI_DIR}/flow_issuer_ec_private.pem"
        chmod a+r "${PKI_DIR}/flow_issuer_ec_private.pem"
        rm -f /tmp/flow_issuer_ec_raw.pem
    fi
    # Its leaf: x5c-carried in every credential the embedded issuer
    # signs (verifier-core resolves the issuer keys from it; the chain
    # to this environment's rootCA is what a trusting wallet verifies).
    if [ ! -f "${PKI_DIR}/flow_issuer_ec.crt" ]; then
        echo "Issuing EC flow-core embedded-issuer certificate..."
        cat > /tmp/flow_issuer_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST  = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = SIROS Flow Core Issuer
CN = E2E Test SIROS Flow Core Issuer
EOF
        cat > /tmp/flow_issuer_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${FLOW_CORE_HOST}
EOF
        openssl req -new -key "${PKI_DIR}/flow_issuer_ec_private.pem" -out /tmp/flow_issuer_ec.csr -config /tmp/flow_issuer_ec.conf
        openssl x509 -req -in /tmp/flow_issuer_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
            -CAcreateserial -out "${PKI_DIR}/flow_issuer_ec.crt" -days 730 -sha256 -extfile /tmp/flow_issuer_ec.ext
        cat "${PKI_DIR}/flow_issuer_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/flow_issuer_ec_chain.pem"
        rm -f /tmp/flow_issuer_ec.csr /tmp/flow_issuer_ec.conf /tmp/flow_issuer_ec.ext
    fi
fi

if [ -n "${SCA_ISSUER_HOST:-}" ]; then
    if [ ! -f "${PKI_DIR}/sca_issuer_ec_private.pem" ]; then
        echo "Generating EC P-256 TS12 SCA issuer signing key..."
        openssl ecparam -name prime256v1 -genkey -noout -out /tmp/sca_issuer_ec_raw.pem
        openssl pkcs8 -topk8 -nocrypt -in /tmp/sca_issuer_ec_raw.pem -out "${PKI_DIR}/sca_issuer_ec_private.pem"
        chmod a+r "${PKI_DIR}/sca_issuer_ec_private.pem"
        rm -f /tmp/sca_issuer_ec_raw.pem
    fi
    # The Document Signer leaf: a URI SAN naming this issuer's public URL -
    # wallets and the PDP derive the SD-JWT issuer identity from the DS
    # certificate's URI SAN (the realeyes deployment's shape).
    if [ ! -f "${PKI_DIR}/sca_issuer_ec.crt" ]; then
        echo "Issuing EC TS12 SCA issuer certificate..."
        cat > /tmp/sca_issuer_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = SIROS TS12 SCA Issuer
CN = E2E Test SIROS TS12 SCA Issuer
EOF
        cat > /tmp/sca_issuer_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
subjectAltName = @alt_names

[alt_names]
URI.1 = https://${SCA_ISSUER_HOST}
EOF
        openssl req -new -key "${PKI_DIR}/sca_issuer_ec_private.pem" -out /tmp/sca_issuer_ec.csr -config /tmp/sca_issuer_ec.conf
        openssl x509 -req -in /tmp/sca_issuer_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
            -CAcreateserial -out "${PKI_DIR}/sca_issuer_ec.crt" -days 730 -sha256 -extfile /tmp/sca_issuer_ec.ext
        cat "${PKI_DIR}/sca_issuer_ec.crt" "${PKI_DIR}/rootCA.crt" > "${PKI_DIR}/sca_issuer_ec_chain.pem"
        rm -f /tmp/sca_issuer_ec.csr /tmp/sca_issuer_ec.conf /tmp/sca_issuer_ec.ext
    fi
fi

if [ -f "${PKI_DIR}/wallet_provider_ec_private.pem" ]; then
    echo "EC wallet-provider key pair already exists, skipping."
else
    echo "Generating EC P-256 wallet-provider key attestation signing key..."
    # Generate EC private key in the "EC PRIVATE KEY" (SEC1) form that
    # go-wallet-backend's WalletProviderService.loadKeys expects (it also
    # accepts PKCS8 "PRIVATE KEY", but SEC1 matches this openssl default).
    openssl ecparam -name prime256v1 -genkey -noout -out "${PKI_DIR}/wallet_provider_ec_private.pem"
    # openssl defaults to 0600; match signing_ec_private.pem's world-readable
    # permissions so containers running as a different uid (e.g. the E2E
    # image's non-root user) can actually read the bind-mounted file - test-only
    # key material, no confidentiality need within the local fixtures dir.
    chmod 644 "${PKI_DIR}/wallet_provider_ec_private.pem"

    cat > /tmp/wallet_provider_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = Wallet Provider Key Attestation
CN = E2E Test Wallet Provider
EOF

    cat > /tmp/wallet_provider_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
EOF

    openssl req -new -key "${PKI_DIR}/wallet_provider_ec_private.pem" -out /tmp/wallet_provider_ec.csr -config /tmp/wallet_provider_ec.conf
    openssl x509 -req -in /tmp/wallet_provider_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
        -CAcreateserial -out "${PKI_DIR}/wallet_provider_ec.crt" -days 730 -sha256 -extfile /tmp/wallet_provider_ec.ext

    rm -f /tmp/wallet_provider_ec.csr /tmp/wallet_provider_ec.conf /tmp/wallet_provider_ec.ext
fi

# The wallet-provider leaf's SAN (ETSI-model WIAs): an ETSI-shape WIA
# identifies its wallet provider by the x5c LEAF's SAN (DNS name first), and
# issuers on the Rust stack (siros-issuer-core's wallet_attestation)
# fail-closed with "x5c leaf has no SAN or CN to derive issuer identity" when
# the leaf carries neither - the gdc leaf above was SAN-less, so every
# ETSI-shape WIA from the gdc backend was unidentifiable. Re-issued from the
# SAME key and CA when WALLET_PROVIDER_SAN_HOST is set and the SAN is missing
# (deploy.py sets it to the wallet-proxy host); vc's x5c-based trust is
# unaffected (same key, same root, a SAN added).
WALLET_PROVIDER_SAN_LINE=""
if [ -n "${WALLET_PROVIDER_SAN_HOST:-}" ]; then
    WALLET_PROVIDER_SAN_LINE="DNS.1 = ${WALLET_PROVIDER_SAN_HOST}"
fi
wallet_provider_san_current() {
    [ -f "${PKI_DIR}/wallet_provider_ec.crt" ] || return 1
    [ -n "${WALLET_PROVIDER_SAN_HOST:-}" ] || return 0
    openssl x509 -in "${PKI_DIR}/wallet_provider_ec.crt" -noout -ext subjectAltName 2>/dev/null \
        | grep -qE "(^|[ ,])DNS:${WALLET_PROVIDER_SAN_HOST//./\\.}(,|$)" && return 0
    return 1
}
if wallet_provider_san_current; then
    echo "Wallet-provider certificate SAN already current, skipping."
elif [ -f "${PKI_DIR}/wallet_provider_ec_private.pem" ] && [ -n "${WALLET_PROVIDER_SAN_HOST:-}" ]; then
    echo "Re-issuing wallet-provider certificate with SAN '${WALLET_PROVIDER_SAN_HOST}' (same key and CA)..."
    cat > /tmp/wallet_provider_ec.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation
subjectAltName = @alt_names

[alt_names]
${WALLET_PROVIDER_SAN_LINE}
EOF
    openssl req -new -key "${PKI_DIR}/wallet_provider_ec_private.pem" -out /tmp/wallet_provider_ec.csr -config /tmp/wallet_provider_ec.conf 2>/dev/null \
        || { cat > /tmp/wallet_provider_ec.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = Wallet Provider Key Attestation
CN = E2E Test Wallet Provider
EOF
             openssl req -new -key "${PKI_DIR}/wallet_provider_ec_private.pem" -out /tmp/wallet_provider_ec.csr -config /tmp/wallet_provider_ec.conf; }
    openssl x509 -req -in /tmp/wallet_provider_ec.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
        -CAcreateserial -out "${PKI_DIR}/wallet_provider_ec.crt" -days 730 -sha256 -extfile /tmp/wallet_provider_ec.ext
    rm -f /tmp/wallet_provider_ec.csr /tmp/wallet_provider_ec.ext
fi

if [ -f "${PKI_DIR}/proxy_server.key" ]; then
    echo "TLS proxy server certificate already exists, skipping."
else
    echo "Generating TLS proxy server certificate..."
    # Server key for the vc-proxy (HTTPS reverse proxy for conformance testing)
    openssl ecparam -name prime256v1 -genkey -noout -out /tmp/proxy_raw.pem
    openssl pkcs8 -topk8 -nocrypt -in /tmp/proxy_raw.pem -out "${PKI_DIR}/proxy_server.key"
    rm -f /tmp/proxy_raw.pem

    cat > /tmp/proxy.conf <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn

[dn]
C  = SE
ST = Test
L  = E2E Testing
O  = Wallet E2E Test
OU = VC Proxy
CN = vc-proxy
EOF

    cat > /tmp/proxy.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = vc-proxy
DNS.2 = localhost
EOF

    openssl req -new -key "${PKI_DIR}/proxy_server.key" -out /tmp/proxy.csr -config /tmp/proxy.conf
    openssl x509 -req -in /tmp/proxy.csr -CA "${PKI_DIR}/rootCA.crt" -CAkey "${PKI_DIR}/rootCA.key" \
        -CAcreateserial -out "${PKI_DIR}/proxy_server.crt" -days 730 -sha256 -extfile /tmp/proxy.ext

    rm -f /tmp/proxy.csr /tmp/proxy.conf /tmp/proxy.ext
fi

echo ""
echo "PKI files in ${PKI_DIR}:"
ls -la "${PKI_DIR}"
echo ""
echo "Done! You can now use 'make up-vc' to start VC services."
