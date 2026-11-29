#!/usr/bin/env bash
# Issues nazgul's web-UI certificate NATIVELY through TrueNAS ACME (Let's Encrypt, DNS-01 via the route53 DNS authenticator already configured in TrueNAS),
# so TrueNAS renews it itself. Run from omen; it works over ssh and midclt on nazgul. Prints no key material.
#
# Why native and not certbot + import: TrueNAS's daily renewal job (middlewared plugins/crypto_/renew_certs.py) only renews certificates whose
# `acme` field is set. The previous certificate was made with certbot in a container and imported by hand, so TrueNAS never renewed it: it expired on
# 2026-07-04 and the UI quietly lost HTTPS until 2026-11-29. A natively issued cert is renewed when it has fewer than renew_days (30) days left, by
# re-issuing through the stored DNS mapping and reloading the UI. Backstop: the blackbox TLS probe of 192.168.89.2:443 and its alerts (home-network/monitoring.md).
#
# Usage:
#   scripts/nazgul-ui-acme-cert.sh --staging-test   issue a cert from Let's Encrypt STAGING and delete it again (proves the flow, changes nothing lasting)
#   scripts/nazgul-ui-acme-cert.sh --apply          issue a PRODUCTION cert, make it the UI certificate, restart the UI service (a brief UI blip)
# Needs: the TrueNAS DNS authenticator named route53 (id looked up), a public DNS zone for the name served by Route53, ssh to root@nazgul.
# Gotchas: system.general.update alone does not make nginx listen on 443; system.general.ui_restart does (done here). A cert made by CSR + ACME
# needs an acme registration, created automatically on first use. Nothing is deleted by --apply (old certificate, CSR object); --staging-test deletes only its own test objects.
set -euo pipefail
NAZGUL=${NAZGUL:-root@nazgul.taildd208.ts.net}; NAME_FQDN=${NAME_FQDN:-nazgul.home.skeptomai.com}; CERT_NAME=${CERT_NAME:-nazgul_le_acme}
MODE=${1:-}; case "$MODE" in --staging-test|--apply) ;; *) sed -n 2,20p "$0" >&2; exit 2;; esac
if [ "$MODE" = --apply ]; then DIR=https://acme-v02.api.letsencrypt.org/directory; PFX=$CERT_NAME; else DIR=https://acme-staging-v02.api.letsencrypt.org/directory; PFX=zz_staging_$$; fi
ssh "$NAZGUL" MODE="$MODE" DIR="$DIR" PFX="$PFX" FQDN="$NAME_FQDN" bash -s <<'REMOTE'
set -euo pipefail
# Prints only non-secret fields of a certificate object (the API returns private keys; never echo it raw).
pick() { python3 -c '
import json, sys
raw = sys.stdin.read(); i = raw.find("{\"id\"")
d, _ = json.JSONDecoder().raw_decode(raw[i:])
print(json.dumps({k: d.get(k) for k in ("id","name","common","until","renew_days","domains_authenticators")}))'; }
id_of() { midclt call certificate.query "[[\"name\",\"=\",\"$1\"]]" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[0]["id"] if r else "")'; }
AUTH=$(midclt call acme.dns.authenticator.query '[["name","=","route53"]]' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[0]["id"] if r else "")')
[ -n "$AUTH" ] || { echo "no DNS authenticator named route53 in TrueNAS" >&2; exit 1; }
[ -z "$(id_of "$PFX")" ] || { echo "a certificate named $PFX already exists; refusing to continue" >&2; exit 1; }
echo "1. CSR (EC P-256)"
midclt call -j certificate.create "{\"name\":\"${PFX}_csr\",\"create_type\":\"CERTIFICATE_CREATE_CSR\",\"key_type\":\"EC\",\"ec_curve\":\"SECP256R1\",\"common\":\"$FQDN\",\"san\":[\"$FQDN\"],\"digest_algorithm\":\"SHA256\"}" >/dev/null
CSR=$(id_of "${PFX}_csr")
echo "2. ACME certificate from $DIR (DNS-01 through authenticator $AUTH, renew_days 30)"
midclt call -j certificate.create "{\"name\":\"$PFX\",\"create_type\":\"CERTIFICATE_CREATE_ACME\",\"csr_id\":$CSR,\"tos\":true,\"acme_directory_uri\":\"$DIR\",\"dns_mapping\":{\"$FQDN\":$AUTH},\"renew_days\":30}" | pick
ID=$(id_of "$PFX")
if [ "$MODE" = --staging-test ]; then
  midclt call -j certificate.delete "$ID" >/dev/null; midclt call -j certificate.delete "$CSR" >/dev/null
  echo "staging test passed; the test certificate and CSR were deleted again"; exit 0
fi
echo "3. make it the UI certificate and restart the UI service"
midclt call system.general.update "{\"ui_certificate\": $ID}" >/dev/null
midclt call system.general.ui_restart >/dev/null
for _ in $(seq 1 30); do ss -ltnH | awk '{print $4}' | grep -q ':443$' && break; sleep 2; done
echo "4. verify what is served, against the system trust store, for $FQDN"
echo | openssl s_client -connect 127.0.0.1:443 -servername "$FQDN" -verify_hostname "$FQDN" -verify_return_error 2>&1 | grep -E "Verification|Verify return" | head -2
echo | openssl s_client -connect 127.0.0.1:443 -servername "$FQDN" 2>/dev/null | openssl x509 -noout -issuer -enddate
echo "done. Left in place on purpose: the previous certificate and the ${PFX}_csr object (both hold a private key; remove them by hand once you are satisfied)."
REMOTE
