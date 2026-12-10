#!/usr/bin/env bash
#
# Post-setup assertions for the setup-lxd action. Every check is optional and
# driven by environment variables so the same script serves all scenarios.
#
#   WANT_TRACKING      expected snap tracking channel, e.g. "5.21/stable"
#   WANT_VERSION       expected prefix of the LXD server version, e.g. "5.21"
#   WANT_POOL_DRIVER   expected driver of the "default" storage pool
#   WANT_COMPRESSION   expected images.compression_algorithm server setting
#   WANT_NETWORK       name of a managed network that must exist
#   CHECK_EGRESS       "true" to verify the instance can resolve external names
#   INSTANCE_IMAGE     image to boot (default: ubuntu-minimal:24.04)

set -Eeuo pipefail

INSTANCE_IMAGE="${INSTANCE_IMAGE:-ubuntu-minimal:24.04}"
INSTANCE_NAME="probe-${GITHUB_RUN_ATTEMPT:-0}-${RANDOM}"
failures=0

pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }

expect_eq() {
  local label="$1" want="$2" got="$3"
  if [[ "${got}" == "${want}" ]]; then
    pass "${label}: ${got}"
  else
    fail "${label}: wanted '${want}', got '${got}'"
  fi
}

expect_prefix() {
  local label="$1" want="$2" got="$3"
  if [[ "${got}" == "${want}"* ]]; then
    pass "${label}: ${got}"
  else
    fail "${label}: wanted prefix '${want}', got '${got}'"
  fi
}

echo "== Client access"
if [[ "$(id -u)" -eq 0 ]]; then
  fail "assertions must run as a non-root user"
fi
server_info="$(lxc query /1.0)"
expect_eq "API access as $(id -un)" "trusted" "$(jq -r '.auth' <<<"${server_info}")"

echo "== Snap"
tracking="$(snap list lxd | awk 'NR == 2 { print $4 }' | cut -d/ -f1-2)"
if [[ -n "${WANT_TRACKING:-}" ]]; then
  expect_eq "tracking channel" "${WANT_TRACKING}" "${tracking}"
fi
snap_version="$(snap list lxd | awk 'NR == 2 { print $2 }')"
server_version="$(jq -r '.environment.server_version' <<<"${server_info}")"
server_version="${server_version%% *}" # drop suffixes such as " LTS"
expect_prefix "server matches snap version" "${server_version}" "${snap_version}"
if [[ -n "${WANT_VERSION:-}" ]]; then
  expect_prefix "server version" "${WANT_VERSION}" "${server_version}"
fi

echo "== Server configuration"
if [[ -n "${WANT_POOL_DRIVER:-}" ]]; then
  expect_eq "default pool driver" "${WANT_POOL_DRIVER}" \
    "$(lxc query /1.0/storage-pools/default | jq -r '.driver')"
fi
if [[ -n "${WANT_COMPRESSION:-}" ]]; then
  expect_eq "image compression" "${WANT_COMPRESSION}" \
    "$(jq -r '.config["images.compression_algorithm"] // ""' <<<"${server_info}")"
fi
if [[ -n "${WANT_NETWORK:-}" ]]; then
  expect_eq "managed network ${WANT_NETWORK}" "true" \
    "$(lxc query "/1.0/networks/${WANT_NETWORK}" | jq -r '.managed')"
fi

echo "== Instance lifecycle (${INSTANCE_IMAGE})"
trap 'lxc delete --force "${INSTANCE_NAME}" >/dev/null 2>&1 || true' EXIT
if lxc launch "${INSTANCE_IMAGE}" "${INSTANCE_NAME}" --quiet; then
  pass "launched ${INSTANCE_NAME}"
  expect_eq "instance status" "Running" \
    "$(lxc query "/1.0/instances/${INSTANCE_NAME}/state" | jq -r '.status')"
  expect_eq "exec inside instance" "ok" "$(lxc exec "${INSTANCE_NAME}" -- sh -c 'echo ok')"

  if [[ "${CHECK_EGRESS:-false}" == "true" ]]; then
    resolved=""
    for _ in $(seq 1 45); do
      if resolved="$(lxc exec "${INSTANCE_NAME}" -- getent ahostsv4 canonical.com 2>/dev/null)"; then
        break
      fi
      sleep 2
    done
    if [[ -n "${resolved}" ]]; then
      pass "instance reached the network"
    else
      fail "instance could not resolve canonical.com"
    fi
  fi
else
  fail "could not launch ${INSTANCE_IMAGE}"
fi

echo
if (( failures > 0 )); then
  echo "::error::${failures} assertion(s) failed"
  exit 1
fi
echo "All assertions passed"
