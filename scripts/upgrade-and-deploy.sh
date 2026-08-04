#!/usr/bin/env bash

# Upgrade ESPHome to the newest release and, if that actually installed a new
# version, recompile every config for a site in parallel and OTA them.
#
# Usage: scripts/upgrade-and-deploy.sh [options] [site-dir]
#
#   site-dir        Directory of configs to build and deploy (default:
#                   site/saratoga).
#   -f, --force     Build and deploy even when ESPHome was already up to date.
#   -j, --jobs N    Parallel compile jobs (default: half the cores, minimum 2).
#   -h, --help      Show this help.
#
# Each compile is pinned to a single PlatformIO build process, so the job count
# is also the ceiling on cores used.
#
# Exits non-zero if any config fails to compile or upload.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="site/saratoga"
FORCE=0
JOBS=""

usage() {
  sed -n '3,17p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'
}

while (($#)); do
  case "$1" in
    -f | --force)
      FORCE=1
      shift
      ;;
    -j | --jobs)
      JOBS="${2:?--jobs needs a value}"
      shift 2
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

# Keep build artifacts inside the repo, the same way CI does.
export ESPHOME_DATA_DIR="${REPO_DIR}/.esphome"

installed_version() {
  uv tool list | awk '$1 == "esphome" { print $2; exit }'
}

before="$(installed_version)"
if [[ -z ${before} ]]; then
  echo "esphome is not installed as a uv tool. Run: uv tool install esphome" >&2
  exit 1
fi

echo "==> Upgrading ESPHome (currently ${before})"
uv tool upgrade esphome
after="$(installed_version)"

if [[ ${before} == "${after}" ]]; then
  if ((!FORCE)); then
    echo "ESPHome ${after} is already the newest release; nothing to deploy."
    exit 0
  fi
  echo "ESPHome ${after} is already the newest release; continuing anyway (--force)."
else
  echo "ESPHome upgraded: ${before} -> ${after}"
fi

if [[ ! -d ${TARGET} ]]; then
  echo "Not a directory: ${TARGET}" >&2
  exit 2
fi

mapfile -t configs < <(
  find "${TARGET}" -maxdepth 1 -name '*.yaml' ! -name 'secrets.yaml' | sort
)
if ((${#configs[@]} == 0)); then
  echo "No configs found in ${TARGET}" >&2
  exit 2
fi

if [[ -z ${JOBS} ]]; then
  JOBS=$(($(nproc) / 2))
  ((JOBS < 2)) && JOBS=2
fi

# `esphome compile` shells out to PlatformIO, which by default runs one build
# process per CPU. Nested inside our own fan-out that oversubscribes the machine
# badly, so hold each compile to a single build process: total load is then
# bounded by ${JOBS}. Respect the variable if it is already set in the caller's
# environment.
export PLATFORMIO_RUN_JOBS="${PLATFORMIO_RUN_JOBS:-1}"

LOG_DIR="$(mktemp -d -t esphome-deploy-XXXXXX)"
FAILED_FILE="${LOG_DIR}/failed"
: >"${FAILED_FILE}"
export LOG_DIR FAILED_FILE

compile_one() {
  local config="$1" name log
  name="$(basename "${config}" .yaml)"
  log="${LOG_DIR}/${name}.log"
  if uvx esphome compile "${config}" >"${log}" 2>&1; then
    echo "  ok   ${name}"
  else
    echo "  FAIL ${name} (${log})"
    # Single short line per failure, opened O_APPEND: safe across jobs.
    printf '%s\n' "${config}" >>"${FAILED_FILE}"
    return 1
  fi
}
export -f compile_one

echo "==> Compiling ${#configs[@]} configs from ${TARGET} with ${JOBS} parallel jobs" \
  "(of $(nproc) cores)"
printf '%s\0' "${configs[@]}" |
  xargs -0 -P "${JOBS}" -I{} bash -c 'compile_one "$@"' _ {} || true

mapfile -t failed <"${FAILED_FILE}"
upload=()
for config in "${configs[@]}"; do
  skip=0
  for bad in "${failed[@]}"; do
    [[ ${config} == "${bad}" ]] && skip=1 && break
  done
  ((skip)) || upload+=("${config}")
done

if ((${#failed[@]})); then
  echo "==> ${#failed[@]} config(s) failed to compile; logs in ${LOG_DIR}"
  printf '      %s\n' "${failed[@]}"
fi

if ((${#upload[@]} == 0)); then
  echo "Nothing compiled successfully; not uploading." >&2
  exit 1
fi

# `esphome upload <dir>` is not supported, so the directory is expanded to its
# YAML files here; ESPHome uploads them one at a time in its own subprocesses.
echo "==> Uploading ${#upload[@]} config(s)"
upload_rc=0
uvx esphome upload "${upload[@]}" || upload_rc=$?

if ((${#failed[@]} == 0 && upload_rc == 0)); then
  rm -rf "${LOG_DIR}"
  echo "==> Done: ESPHome ${after} deployed to ${TARGET}"
  exit 0
fi

echo "==> Finished with errors (compile failures: ${#failed[@]}, upload rc: ${upload_rc})" >&2
echo "    Compile logs kept in ${LOG_DIR}" >&2
exit 1
