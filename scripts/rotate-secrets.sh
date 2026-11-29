#!/usr/bin/env bash

# Roll the secrets in site_config.yaml (wifi PSK, api encryption key, OTA
# password) across every device of a site.
#
# `esphome upload` authenticates with whatever the YAML says, so firmware built
# from the new secrets cannot be pushed with the new YAML: the device still
# holds the old ones. This script therefore compiles with the new secrets and
# uploads with the old ones.
#
# Usage: scripts/rotate-secrets.sh [options] [site-dir | config.yaml]
#
#   site-dir        Directory of configs to rotate (default: site/saratoga),
#                   or a single config file to rotate just that device.
#   -j, --jobs N    Parallel compile jobs (default: half the cores, minimum 2).
#   -n, --dry-run   Validate both secret sets and list the devices; no upload.
#   -h, --help      Show this help.
#
# Before running:
#   1. cp site_config.yaml site_config.new.yaml, then edit the secret values in
#      site_config.new.yaml.
#   2. Keep BOTH wifi PSKs valid on the access points until every device is
#      done; a device that reboots onto a PSK the network rejects is only
#      recoverable through its fallback hotspot.
#
# The script is safe to re-run: devices that already took the new firmware are
# recorded in .esphome/rotation-done and skipped. When it exits,
# site_config.yaml holds the new secrets and site_config.old.yaml the old ones;
# delete site_config.old.yaml and .esphome/rotation-done once nothing is left.
#
# Exits non-zero if any device failed to compile, upload or come back.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="site/saratoga"
JOBS=""
DRY_RUN=0

usage() {
  sed -n '3,30p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'
}

while (($#)); do
  case "$1" in
    -j | --jobs)
      JOBS="${2:?--jobs needs a value}"
      shift 2
      ;;
    -n | --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      TARGET="$1"
      shift
      ;;
  esac
done

cd "${REPO_DIR}"
export ESPHOME_DATA_DIR="${REPO_DIR}/.esphome"

LIVE="site_config.yaml"
OLD="site_config.old.yaml"
NEW="site_config.new.yaml"
DONE_FILE="${ESPHOME_DATA_DIR}/rotation-done"

if [[ ! -f ${NEW} ]]; then
  echo "Missing ${NEW}: copy ${LIVE} to it and edit the secret values." >&2
  exit 2
fi
# First run: the live file is the old secrets. Later runs keep the saved copy,
# because by then the live file already holds the new ones.
if [[ ! -f ${OLD} ]]; then
  cp -p "${LIVE}" "${OLD}"
fi
if cmp -s "${OLD}" "${NEW}"; then
  echo "${OLD} and ${NEW} are identical; nothing to rotate." >&2
  exit 2
fi
chmod 600 "${OLD}" "${NEW}"

# Whatever happens, leave the new secrets live: rotated devices need them, and
# the remaining ones are handled from ${OLD} on the next run.
trap 'cp -p "${NEW}" "${LIVE}"' EXIT

if [[ -f ${TARGET} ]]; then
  # A single config instead of a whole site directory.
  all_configs=("${TARGET}")
elif [[ -d ${TARGET} ]]; then
  mapfile -t all_configs < <(
    find "${TARGET}" -maxdepth 1 -name '*.yaml' ! -name 'secrets.yaml' | sort
  )
else
  echo "Not a config file or directory: ${TARGET}" >&2
  exit 2
fi

touch "${DONE_FILE}"
configs=()
for config in "${all_configs[@]}"; do
  grep -qxF "${config}" "${DONE_FILE}" || configs+=("${config}")
done
echo "==> ${#configs[@]} of ${#all_configs[@]} configs still to rotate"
if ((${#configs[@]} == 0)); then
  echo "All devices are rotated. Remove ${OLD} and ${DONE_FILE} to finish."
  exit 0
fi

if [[ -z ${JOBS} ]]; then
  JOBS=$(($(nproc) / 2))
  ((JOBS < 2)) && JOBS=2
fi
export PLATFORMIO_RUN_JOBS="${PLATFORMIO_RUN_JOBS:-1}"

LOG_DIR="$(mktemp -d -t esphome-rotate-XXXXXX)"
FAILED_FILE="${LOG_DIR}/failed"
: >"${FAILED_FILE}"
export LOG_DIR FAILED_FILE

run_one() {
  local action="$1" config="$2" name log
  name="$(basename "${config}" .yaml)"
  log="${LOG_DIR}/${name}.${action}.log"
  if uvx esphome "${action}" "${config}" >"${log}" 2>&1; then
    echo "  ok   ${name}"
  else
    echo "  FAIL ${name} (${log})"
    printf '%s\n' "${config}" >>"${FAILED_FILE}"
    return 1
  fi
}
export -f run_one

fan_out() {
  printf '%s\0' "${configs[@]}" |
    xargs -0 -P "${JOBS}" -I{} bash -c 'run_one "$@"' _ "$1" {} || true
}

if ((DRY_RUN)); then
  for which in "${OLD}" "${NEW}"; do
    echo "==> Validating every config against ${which}"
    cp -p "${which}" "${LIVE}"
    fan_out config
  done
  if [[ -s ${FAILED_FILE} ]]; then
    echo "==> Validation failures; logs in ${LOG_DIR}" >&2
    exit 1
  fi
  rm -rf "${LOG_DIR}"
  echo "==> Dry run clean. Nothing was compiled or uploaded."
  exit 0
fi

echo "==> Compiling ${#configs[@]} configs with the NEW secrets (${JOBS} jobs)"
cp -p "${NEW}" "${LIVE}"
fan_out compile
mapfile -t failed <"${FAILED_FILE}"

# One device at a time: a bad PSK shows up on the first device instead of on
# all of them at once.
echo "==> Uploading with the OLD secrets"
cp -p "${OLD}" "${LIVE}"
bad=("${failed[@]}")
for config in "${configs[@]}"; do
  [[ " ${failed[*]} " == *" ${config} "* ]] && continue
  name="$(basename "${config}" .yaml)"
  # `upload` normally reuses the validated config cached by the last compile,
  # which holds the NEW secrets. Any -s override disables that cache, so the
  # credentials are read from the YAML (the OLD secrets) instead.
  if ! uvx esphome -s rotation_bypass_cache 1 upload "${config}" \
    >"${LOG_DIR}/${name}.upload.log" 2>&1; then
    echo "  FAIL ${name} upload (${LOG_DIR}/${name}.upload.log)"
    bad+=("${config}")
    continue
  fi
  # The firmware is on the device now; from here it needs the new secrets
  # whether or not it rejoins, so record it before checking.
  printf '%s\n' "${config}" >>"${DONE_FILE}"

  ip="$(awk '$1 == "ip_address:" { print $2; exit }' "${config}")"
  if [[ -z ${ip} ]]; then
    echo "  ok   ${name} (no static IP, not checked)"
    continue
  fi
  back=0
  for _ in $(seq 1 45); do
    if ping -c 1 -W 2 "${ip}" >/dev/null 2>&1; then
      back=1
      break
    fi
  done
  if ((back)); then
    echo "  ok   ${name} back at ${ip}"
  else
    echo "  LOST ${name}: flashed but not answering at ${ip}" >&2
    echo "==> Stopping: check the new wifi PSK before touching more devices." >&2
    echo "    Logs kept in ${LOG_DIR}" >&2
    exit 1
  fi
done

if ((${#bad[@]})); then
  echo "==> ${#bad[@]} config(s) not rotated; re-run after fixing:" >&2
  printf '      %s\n' "${bad[@]}" >&2
  echo "    Logs kept in ${LOG_DIR}" >&2
  exit 1
fi

rm -rf "${LOG_DIR}"
echo "==> Done: every device in ${TARGET} is on the new secrets."
echo "    Remove ${OLD} and ${DONE_FILE}, then retire the old PSK."
