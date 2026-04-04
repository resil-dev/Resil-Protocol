#!/usr/bin/env bash
# =============================================================================
# Resil Protocol — Movement deployment pipeline
# =============================================================================
# 1. Remove Move build artifacts
# 2. Run `move test` (all package unit tests)
# 3. Run `move prove` (Move Prover)
# 4. On success: `movement move publish` (or `movement aptos move publish`) with profile + named addresses
# 5. Print explorer link for the committed transaction hash
#
# Prerequisites:
#   - `movement` (or `aptos`) on PATH — override with MOVE_CLI=aptos
#   - Aptos/Movement CLI profile configured (e.g. `movement aptos init` / `aptos init`)
#
# Environment (optional):
#   APTOS_PROFILE / MOVEMENT_PROFILE   default: default
#   NAMED_ADDRESSES                    override full map, e.g. "resil=0xabc..." or "resil=default"
#   RESIL_ADDRESS                      if set, named addresses become "resil=$RESIL_ADDRESS"
#   MOVE_CLI                           binary name (default: movement)
#   FORCE_PUBLISH=legacy               use `movement move publish` only (skip `movement aptos move publish`)
#   SKIP_PROVER=1                      skip Move Prover step (not recommended for production)
#   EXPLORER_TX_URL_PREFIX             default: https://explorer.movementnetwork.xyz/txn/
#   EXPLORER_NETWORK_QUERY             default: ?network=bardock+testnet
#   PACKAGE_DIR                        default: repository root (parent of scripts/)
# =============================================================================

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly ROOT_DIR="${PACKAGE_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
readonly MOVE_BIN="${MOVE_CLI:-movement}"
readonly PROFILE="${APTOS_PROFILE:-${MOVEMENT_PROFILE:-default}}"
readonly EXPLORER_PREFIX="${EXPLORER_TX_URL_PREFIX:-https://explorer.movementnetwork.xyz/txn/}"
readonly EXPLORER_QS="${EXPLORER_NETWORK_QUERY:-?network=bardock+testnet}"

# --- logging -----------------------------------------------------------------
if [[ -t 1 ]]; then
  _cyn='\033[36m'
  _grn='\033[32m'
  _red='\033[31m'
  _ylw='\033[33m'
  _rst='\033[0m'
else
  _cyn='' _grn='' _red='' _ylw='' _rst=''
fi

log_step() { printf '%b\n' "${_cyn}==>${_rst} $*"; }
log_ok()   { printf '%b\n' "${_grn}[ok]${_rst} $*"; }
log_warn() { printf '%b\n' "${_ylw}[warn]${_rst} $*"; }
log_err()  { printf '%b\n' "${_red}[error]${_rst} $*" >&2; }

die() { log_err "$*"; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: '$1' (install Movement CLI or set MOVE_CLI=aptos)"
}

# --- named addresses ---------------------------------------------------------
resolve_named_addresses() {
  if [[ -n "${NAMED_ADDRESSES:-}" ]]; then
    echo "${NAMED_ADDRESSES}"
    return
  fi
  if [[ -n "${RESIL_ADDRESS:-}" ]]; then
    echo "resil=${RESIL_ADDRESS}"
    return
  fi
  # Aptos/Movement CLI accepts a profile name; resolves to that profile's account address.
  echo "resil=${PROFILE}"
}

# --- publish subcommand ------------------------------------------------------
# Prefer `movement aptos move publish` when the CLI exposes it; otherwise `movement move publish` (Aptos-compatible).
run_move_publish() {
  local -a args=(--package-dir "${ROOT_DIR}" --profile "${PROFILE}" --named-addresses "${NAMED_ADDRS}" --assume-yes)
  if [[ "${FORCE_PUBLISH:-}" != "legacy" ]] && "${MOVE_BIN}" aptos move publish --help &>/dev/null; then
    log_step "Publishing via: ${MOVE_BIN} aptos move publish …"
    "${MOVE_BIN}" aptos move publish "${args[@]}" "$@"
  else
    log_step "Publishing via: ${MOVE_BIN} move publish …"
    "${MOVE_BIN}" move publish "${args[@]}" "$@"
  fi
}

# --- extract transaction hash from CLI output --------------------------------
extract_tx_hash() {
  local file="$1"
  # Common patterns: bare 64-hex, "Transaction hash: 0x...", JSON-like hashes
  local hash
  hash="$(grep -oE '0x[0-9a-f]{64}' "${file}" 2>/dev/null | tail -n 1 || true)"
  if [[ -z "${hash}" ]]; then
    hash="$(grep -oiE 'transaction[^0-9a-f]*0x[0-9a-f]{64}' "${file}" 2>/dev/null | grep -oE '0x[0-9a-f]{64}' | tail -n 1 || true)"
  fi
  echo "${hash}"
}

# =============================================================================
main() {
  log_step "Resil Protocol — Movement deploy pipeline"
  echo "  Package:    ${ROOT_DIR}"
  echo "  CLI:        ${MOVE_BIN}"
  echo "  Profile:    ${PROFILE}"
  require_cmd "${MOVE_BIN}"

  NAMED_ADDRS="$(resolve_named_addresses)"
  echo "  Named addr: ${NAMED_ADDRS}"
  echo ""

  # --- 1) Clean --------------------------------------------------------------
  log_step "[1/4] Cleaning build artifacts"
  rm -rf "${ROOT_DIR}/build"
  # Optional caches (safe to ignore if missing)
  rm -rf "${ROOT_DIR}/.movement" "${ROOT_DIR}/.aptos" 2>/dev/null || true
  log_ok "Removed build/ (and local .movement/.aptos if present)"

  # --- 2) Unit tests ---------------------------------------------------------
  log_step "[2/4] Running Move unit tests"
  if ! "${MOVE_BIN}" move test --package-dir "${ROOT_DIR}" --named-addresses "${NAMED_ADDRS}"; then
    die "Move unit tests failed — fix tests before publishing."
  fi
  log_ok "Move unit tests passed"

  # --- 3) Move Prover --------------------------------------------------------
  if [[ "${SKIP_PROVER:-0}" == "1" ]]; then
    log_warn "SKIP_PROVER=1 — skipping Move Prover"
  else
    log_step "[3/4] Running Move Prover"
    if ! "${MOVE_BIN}" move prove --package-dir "${ROOT_DIR}" --named-addresses "${NAMED_ADDRS}"; then
      die "Move Prover failed — resolve spec/verification issues or set SKIP_PROVER=1 (not for prod)."
    fi
    log_ok "Move Prover completed successfully"
  fi

  # --- 4) Publish ------------------------------------------------------------
  log_step "[4/4] Publishing package to network (profile: ${PROFILE})"
  local publish_log=""
  trap '[[ -n "${publish_log}" ]] && rm -f "${publish_log}"' EXIT

  publish_log="$(mktemp "${TMPDIR:-/tmp}/resil-publish.XXXXXX")"

  set +e
  run_move_publish 2>&1 | tee "${publish_log}"
  local pub_status="${PIPESTATUS[0]}"
  set -e

  if [[ "${pub_status}" -ne 0 ]]; then
    die "Publish command exited with status ${pub_status}. See output above."
  fi

  local tx_hash
  tx_hash="$(extract_tx_hash "${publish_log}")"
  echo ""
  log_ok "Publish transaction submitted successfully"
  if [[ -n "${tx_hash}" ]]; then
    echo ""
    echo "  Transaction hash:"
    echo "    ${tx_hash}"
    echo ""
    echo "  Explorer:"
    echo "    ${EXPLORER_PREFIX}${tx_hash}${EXPLORER_QS}"
  else
    log_warn "Could not parse transaction hash from CLI output; check the log above for the hash or explorer URL."
  fi
  echo ""
  log_ok "Deployment pipeline finished."
}

main "$@"
