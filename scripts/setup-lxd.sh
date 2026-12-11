#!/usr/bin/env bash
#
# Installs LXD from the snap store and prepares it for use by the runner user.
#
# Configuration is read from the environment:
#   LXD_SNAP_CHANNEL  snap channel to track (empty: let snapd decide)
#   LXD_SOCKET_GROUP  group granted access to the LXD unix socket
#   LXD_PRESEED       preseed YAML (empty: automatic initialisation)
#   LXD_BRIDGES       comma-separated bridge names to open in DOCKER-USER

set -Eeuo pipefail

readonly SNAP_NAME="lxd"
readonly REFRESH_HOLD="24h"
readonly SNAP_SETTLE_TIMEOUT_SECONDS=900

LXD_SNAP_CHANNEL="${LXD_SNAP_CHANNEL-latest/candidate}"
LXD_SOCKET_GROUP="${LXD_SOCKET_GROUP-adm}"
LXD_PRESEED="${LXD_PRESEED-}"
LXD_BRIDGES="${LXD_BRIDGES-lxdbr0}"

log() {
  printf '[setup-lxd] %s\n' "$*"
}

die() {
  printf '::error title=setup-lxd::%s\n' "$*" >&2
  exit 1
}

group_start() {
  printf '::group::%s\n' "$*"
}

group_end() {
  printf '::endgroup::\n'
}

# Runs a command with root privileges, avoiding sudo when already root.
as_root() {
  if [[ "${EUID}" -eq 0 ]]; then
    "$@"
  else
    sudo --non-interactive -- "$@"
  fi
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "${value}"
}

check_environment() {
  if [[ "${RUNNER_OS:-Linux}" != "Linux" || "$(uname -s)" != "Linux" ]]; then
    die "This action only supports Linux runners."
  fi

  local tool
  for tool in snap sudo; do
    command -v "${tool}" >/dev/null 2>&1 || die "Required command '${tool}' was not found on the runner."
  done
}

validate_inputs() {
  if [[ -n "${LXD_SNAP_CHANNEL}" && ! "${LXD_SNAP_CHANNEL}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
    die "Invalid 'channel' input: '${LXD_SNAP_CHANNEL}'."
  fi

  if [[ -z "${LXD_SOCKET_GROUP}" ]]; then
    die "The 'group' input must not be empty."
  fi
  if [[ ! "${LXD_SOCKET_GROUP}" =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ ]]; then
    die "Invalid 'group' input: '${LXD_SOCKET_GROUP}'."
  fi

  parse_bridges
}

# Splits LXD_BRIDGES into the global BRIDGE_NAMES array, dropping blanks.
BRIDGE_NAMES=()
parse_bridges() {
  local -a raw_list=()
  local raw name
  IFS=',' read -r -a raw_list <<<"${LXD_BRIDGES}"
  for raw in "${raw_list[@]}"; do
    name="$(trim "${raw}")"
    [[ -z "${name}" ]] && continue
    if [[ ! "${name}" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; then
      die "Invalid bridge name in 'bridges' input: '${name}'."
    fi
    BRIDGE_NAMES+=("${name}")
  done
}

snap_is_installed() {
  snap list "${SNAP_NAME}" >/dev/null 2>&1
}

install_or_refresh_lxd() {
  local -a args=("--cohort=+")
  if [[ -n "${LXD_SNAP_CHANNEL}" ]]; then
    args+=("--channel=${LXD_SNAP_CHANNEL}")
  fi

  if snap_is_installed; then
    log "Refreshing the ${SNAP_NAME} snap (channel: ${LXD_SNAP_CHANNEL:-<current>})"
    as_root snap refresh "${args[@]}" "${SNAP_NAME}"
  else
    log "Installing the ${SNAP_NAME} snap (channel: ${LXD_SNAP_CHANNEL:-<default>})"
    as_root snap install "${args[@]}" "${SNAP_NAME}"
  fi

  log "Holding automatic refreshes of ${SNAP_NAME} for ${REFRESH_HOLD}"
  as_root snap refresh --hold="${REFRESH_HOLD}" "${SNAP_NAME}"
}

# Prints the number of snap changes touching LXD that have not finished yet.
pending_snap_changes() {
  local listing
  if ! listing="$(snap changes "${SNAP_NAME}" 2>/dev/null)"; then
    # "snap changes" exits non-zero when there are no changes at all.
    printf '0'
    return
  fi
  awk 'NR > 1 && $2 != "Done" && $2 != "Error" && $2 != "Hold" && $2 != "Undone" { n++ } END { print n + 0 }' <<<"${listing}"
}

wait_for_snap_to_settle() {
  log "Waiting for pending ${SNAP_NAME} snap changes to complete"
  local deadline=$((SECONDS + SNAP_SETTLE_TIMEOUT_SECONDS))
  while (( $(pending_snap_changes) > 0 )); do
    if (( SECONDS >= deadline )); then
      snap changes "${SNAP_NAME}" || true
      die "Timed out after ${SNAP_SETTLE_TIMEOUT_SECONDS}s waiting for ${SNAP_NAME} snap changes to finish."
    fi
    sleep 1
  done
}

configure_socket_group() {
  log "Granting group '${LXD_SOCKET_GROUP}' access to the LXD socket"
  as_root snap set "${SNAP_NAME}" daemon.group="${LXD_SOCKET_GROUP}"
}

initialise_lxd() {
  log "Waiting for the LXD daemon to become ready"
  as_root lxd waitready

  if [[ -n "${LXD_PRESEED}" ]]; then
    log "Initialising LXD from the provided preseed"
    printf '%s\n' "${LXD_PRESEED}" | as_root lxd init --preseed
  else
    log "Initialising LXD with default settings"
    as_root lxd init --auto
    as_root lxc config set images.compression_algorithm none
  fi
}

# Docker sets the FORWARD policy to DROP; open DOCKER-USER for LXD bridges so
# that instances keep network connectivity when Docker is present.
allow_bridge_traffic() {
  if (( ${#BRIDGE_NAMES[@]} == 0 )); then
    log "No bridges given; leaving firewall rules untouched"
    return
  fi

  local tool bridge
  for tool in iptables ip6tables; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      log "${tool} not available; skipping"
      continue
    fi
    if ! as_root "${tool}" -w -n -L DOCKER-USER >/dev/null 2>&1; then
      log "${tool}: no DOCKER-USER chain; skipping"
      continue
    fi
    for bridge in "${BRIDGE_NAMES[@]}"; do
      log "${tool}: allowing traffic for bridge ${bridge}"
      as_root "${tool}" -w -I DOCKER-USER -o "${bridge}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
      as_root "${tool}" -w -I DOCKER-USER -i "${bridge}" -j ACCEPT
    done
  done
}

main() {
  check_environment
  validate_inputs

  group_start "Install LXD"
  install_or_refresh_lxd
  wait_for_snap_to_settle
  configure_socket_group
  group_end

  group_start "Initialise LXD"
  initialise_lxd
  group_end

  group_start "Configure firewall for LXD bridges"
  allow_bridge_traffic
  group_end

  log "LXD $(as_root lxd version) is ready"
}

main "$@"
