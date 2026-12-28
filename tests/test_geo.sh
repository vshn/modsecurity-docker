#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR=$(realpath "$(dirname "$0")")
COMPOSE=(docker compose -f "${SCRIPT_DIR}/compose.geo.mmdb.test.yml" -p modsec-geo-mmdb-test)
IMAGE=modsec-geo-mmdb-test:local

cleanup() {
  "${COMPOSE[@]}" down -v >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Every country assertion is driven by X-Forwarded-For with an IP pinned inside the
# committed fixture's ranges (10.20.0.0/24=CH, 10.30.0.0/24=DE, 203.0.113.0/24=US,
# 2001:db8:20::/64=CH, 2001:db8:30::/64=DE, 2001:db8:113::/64=US,
# 2001:db8:114::/64=US; anything else unmapped). The fixture is an IPv6-tree DB,
# so the same country rules must resolve for IPv4 and IPv6 clients. No assertion may
# key off a docker-assigned container IP.
code_of() { # <client> <url> <xff-ip> -> http code
  "${COMPOSE[@]}" exec -T "$1" curl -s -o /dev/null -w '%{http_code}' -H "X-Forwarded-For: $3" "$2" 2>/dev/null || true
}

assert_code() { # <client> <url> <xff-ip> <expect> <label>
  local code
  code="$(code_of "$1" "$2" "$3")"
  echo "    $5: XFF=$3 -> ${code} (want $4)"
  [ "${code}" = "$4" ] || { echo "FAIL: $5: XFF $3 got ${code}, want $4" >&2; exit 1; }
}

echo "==> starting stack (geo active; MOD_QOS_ENABLED unset except the waf-coexist service)"
"${COMPOSE[@]}" up --force-recreate -d --wait --build

echo "==> independence: geo enforced without mod_qos"
if "${COMPOSE[@]}" exec -T waf-allow httpd -M 2>/dev/null | grep -q qos_module; then
  echo "FAIL: qos_module is loaded although MOD_QOS_ENABLED is unset" >&2
  exit 1
fi
echo "    qos_module not loaded; geo enforced by mod_authz alone (healthcheck green via Require local)"

echo "==> coexistence: MOD_QOS_ENABLED=on AND geo active (waf-coexist)"
if ! "${COMPOSE[@]}" exec -T waf-coexist httpd -M 2>/dev/null | grep -q qos_module; then
  echo "FAIL: qos_module is NOT loaded on waf-coexist although MOD_QOS_ENABLED=on" >&2
  exit 1
fi
echo "    qos_module loaded on waf-coexist (mirror of the absence check above)"
assert_code client http://waf-coexist:8080/anything 10.20.0.7 200 "CH allowed with qos on"
assert_code client http://waf-coexist:8080/anything 203.0.113.5 403 "US still geo-denied with qos on"
assert_code client http://waf-coexist:8080/anything 2001:db8:20::7 200 "v6 CH allowed with qos on"
assert_code client http://waf-coexist:8080/anything 2001:db8:113::5 403 "v6 US still geo-denied with qos on"

echo "==> allow-list (MMDB_ALLOW=CH,DE)"
assert_code client http://waf-allow:8080/anything 10.20.0.7 200 "CH allowed"
assert_code client http://waf-allow:8080/anything 10.30.0.5 200 "DE allowed"
assert_code client http://waf-allow:8080/anything 203.0.113.5 403 "US not in allow-list"
assert_code client http://waf-allow:8080/anything 198.51.100.9 403 "unmapped denied (fail-closed)"

echo "==> allow-list over IPv6 (XFF is v6, same country rules must resolve)"
assert_code client http://waf-allow:8080/anything 2001:db8:20::7 200 "v6 CH allowed"
assert_code client http://waf-allow:8080/anything 2001:db8:30::5 200 "v6 DE allowed"
assert_code client http://waf-allow:8080/anything 2001:db8:113::5 403 "v6 US not in allow-list"
assert_code client http://waf-allow:8080/anything 2001:db8:ff::1 403 "v6 unmapped denied (fail-closed)"

echo "==> deny-list (MMDB_DENY=US)"
assert_code client http://waf-deny:8080/anything 203.0.113.5 403 "US denied"
assert_code client http://waf-deny:8080/anything 10.20.0.7 200 "CH still allowed"
assert_code client http://waf-deny:8080/anything 198.51.100.9 200 "unmapped passes (fail-open)"

echo "==> deny-list over IPv6"
assert_code client http://waf-deny:8080/anything 2001:db8:113::5 403 "v6 US denied"
assert_code client http://waf-deny:8080/anything 2001:db8:20::7 200 "v6 CH still allowed"
assert_code client http://waf-deny:8080/anything 2001:db8:ff::1 200 "v6 unmapped passes (fail-open)"

echo "==> negative control: both lists set -> mutually exclusive, startup aborts (rc!=0)"
rc=0
out="$(docker run --rm -e MMDB_ALLOW=CH,DE -e MMDB_DENY=US -e MMDB_FILE=/geoip/country-test.mmdb "${IMAGE}" 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || { echo "FAIL: both-lists run exited 0 (MMDB_ALLOW/MMDB_DENY are mutually exclusive)" >&2; exit 1; }
printf '%s\n' "${out}" | grep -qF 'ERROR: MMDB_ALLOW and MMDB_DENY are mutually exclusive — configure one (or neither)' \
  || { echo "FAIL: both-lists run did not report the MMDB_* mutual-exclusion error, got:" >&2; printf '%s\n' "${out}" | tail -5 >&2; exit 1; }
echo "    both-lists run: rc=${rc}, MMDB_* mutual-exclusion error"

echo "==> MMDB_ALLOW_IP beats country in allow mode (MMDB_ALLOW=CH,DE)"
assert_code client http://waf-exact:8080/anything 203.0.113.5 200 "excluded US IP allowed"
assert_code client http://waf-exact:8080/anything 203.0.113.99 403 "non-excluded US IP still denied"
assert_code client http://waf-exact:8080/anything 2001:db8:113::5 200 "excluded v6 US IP allowed"
assert_code client http://waf-exact:8080/anything 2001:db8:113::99 403 "non-excluded v6 US IP still denied"

echo "==> MMDB_ALLOW_IP CIDR beats country in allow mode (MMDB_ALLOW=CH,DE)"
assert_code client http://waf-cidr:8080/anything 203.0.113.99 200 "US IP inside excluded CIDR allowed"
assert_code client http://waf-cidr:8080/anything 198.51.100.9 403 "IP outside excluded CIDR still denied"
assert_code client http://waf-cidr:8080/anything 2001:db8:113:1::9 200 "v6 US IP inside excluded CIDR allowed"
assert_code client http://waf-cidr:8080/anything 2001:db8:114::5 403 "v6 US IP outside excluded CIDR still denied"

echo "==> MMDB_ALLOW_IP beats country in deny mode (MMDB_DENY=US)"
assert_code client http://waf-deny-exact:8080/anything 203.0.113.5 200 "excluded US IP allowed"
assert_code client http://waf-deny-exact:8080/anything 203.0.113.99 403 "non-excluded US IP still denied"
assert_code client http://waf-deny-exact:8080/anything 2001:db8:113::5 200 "excluded v6 US IP allowed"
assert_code client http://waf-deny-exact:8080/anything 2001:db8:113::99 403 "non-excluded v6 US IP still denied"

echo "==> MMDB_ALLOW_IP CIDR beats country in deny mode (MMDB_DENY=US)"
assert_code client http://waf-deny-cidr:8080/anything 203.0.113.99 200 "US IP inside excluded CIDR allowed"
assert_code client http://waf-deny-cidr:8080/anything 10.20.0.7 200 "non-US IP unaffected by deny-mode exception"
assert_code client http://waf-deny-cidr:8080/anything 2001:db8:113:1::9 200 "v6 US IP inside excluded CIDR allowed"
assert_code client http://waf-deny-cidr:8080/anything 2001:db8:114::5 403 "v6 US IP outside excluded CIDR still denied"

echo "==> MMDB_DENY_IP beats MMDB_ALLOW_IP and country (MMDB_ALLOW=CH,DE)"
assert_code client http://waf-dnip-exact:8080/anything 10.30.0.5 403 "deny-listed IP blocked despite allowed country"
assert_code client http://waf-dnip-exact:8080/anything 10.20.0.7 403 "MMDB_DENY_IP beats MMDB_ALLOW_IP"
assert_code client http://waf-dnip-exact:8080/anything 10.20.0.9 200 "CH control still allowed"
assert_code client http://waf-dnip-exact:8080/anything 203.0.113.5 403 "country rule intact"
assert_code client http://waf-dnip-exact:8080/anything 2001:db8:20::7 403 "deny-listed v6 IP blocked despite allowed country"
assert_code client http://waf-dnip-exact:8080/anything 2001:db8:30::9 403 "MMDB_DENY_IP beats MMDB_ALLOW_IP over IPv6"
assert_code client http://waf-dnip-exact:8080/anything 2001:db8:30::5 200 "v6 control still allowed"

echo "==> MMDB_DENY_IP CIDR beats country in deny mode (MMDB_DENY=US)"
assert_code client http://waf-dnip-cidr:8080/anything 10.20.0.7 403 "IP inside blocked CIDR denied"
assert_code client http://waf-dnip-cidr:8080/anything 10.30.0.5 200 "IP outside blocked CIDR unaffected"
assert_code client http://waf-dnip-cidr:8080/anything 203.0.113.5 403 "country deny intact"
assert_code client http://waf-dnip-cidr:8080/anything 2001:db8:20::7 403 "v6 IP inside blocked CIDR denied"
assert_code client http://waf-dnip-cidr:8080/anything 2001:db8:30::5 200 "v6 IP outside blocked CIDR unaffected"

echo "==> negative control: list set but no DB mounted -> startup aborts (rc!=0)"
rc=0
out="$(docker run --rm -e MMDB_ALLOW=CH "${IMAGE}" 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || { echo "FAIL: missing-MMDB_FILE run exited 0 (startup should abort)" >&2; exit 1; }
printf '%s\n' "${out}" | grep -qF 'ERROR: MMDB_ALLOW/MMDB_DENY set but MMDB_FILE is empty; a strict allow-list would deny all traffic. Set MMDB_FILE to the MaxMind DB (.mmdb) file.' \
  || { echo "FAIL: missing-MMDB_FILE run did not report the MMDB_* startup error, got:" >&2; printf '%s\n' "${out}" | tail -5 >&2; exit 1; }
echo "    missing-MMDB_FILE run: rc=${rc}, error names MMDB_ALLOW/MMDB_DENY/MMDB_FILE"

echo "==> negative control: invalid list (MMDB_ALLOW=CHE) -> startup aborts (rc!=0)"
rc=0
out="$(docker run --rm -e MMDB_ALLOW=CHE "${IMAGE}" 2>&1)" || rc=$?
[ "${rc}" -ne 0 ] || { echo "FAIL: invalid-list run exited 0 (an invalid list must abort startup)" >&2; exit 1; }
printf '%s\n' "${out}" | grep -qF "ERROR: invalid MMDB_ALLOW country list 'CHE'" \
  || { echo "FAIL: invalid-list run did not report the MMDB_ALLOW validation error, got:" >&2; printf '%s\n' "${out}" | tail -5 >&2; exit 1; }
echo "    invalid-list run: rc=${rc}, error names MMDB_ALLOW and the bad list"

echo "PASS: geo allow OR deny (mutually exclusive) enforced via XFF + committed .mmdb without mod_qos for IPv4 and IPv6 clients; MMDB_ALLOW_IP exact+CIDR beat country in both modes and both families; MMDB_DENY_IP exact+CIDR always block (beats MMDB_ALLOW_IP and country); mod_qos + geo coexist (qos_module loaded, v4+v6 country 403 still fires); missing-DB, both-lists-set and invalid-list abort startup"
