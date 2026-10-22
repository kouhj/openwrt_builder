#!/bin/bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bash scripts/local/local_compile_all.sh [options]

Options:
  -m, --mode <multi|single>   Compile mode for each target (default: multi)
      --build-mode <normal|test>
                              Build mode for each target (default: normal)
      --update-repo           Set OPT_UPDATE_REPO=1
      --update-feeds          Set OPT_UPDATE_FEEDS=1
      --package-only          Set OPT_PACKAGE_ONLY=1
      --download-packages     Run step 10-download_packages.sh
      --remove-container-before
                              Remove existing docker container before each target run
      --remove-container-after
                              Remove docker container after each target run
      --remove-container      Alias of --remove-container-after (backward compatible)
      --clean-cache           Remove all local cache/state before run (default: keep)
  -h, --help                  Show this help and exit
EOF
}

log_step() {
  echo
  echo "==> $*"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LOCAL_COMPILE_SCRIPT="${SCRIPT_DIR}/local_compile.sh"

if [ ! -x "${LOCAL_COMPILE_SCRIPT}" ]; then
  echo "Missing executable script: ${LOCAL_COMPILE_SCRIPT}" >&2
  exit 1
fi

COMPILE_MODE="multi"
BUILD_MODE="normal"
OPT_UPDATE_REPO=0
OPT_UPDATE_FEEDS=0
OPT_PACKAGE_ONLY=0
DOWNLOAD_PACKAGES=0
REMOVE_CONTAINER_BEFORE=0
REMOVE_CONTAINER_AFTER=0
CLEAN_CACHE=0

while [ $# -gt 0 ]; do
  case "$1" in
    -m|--mode)
      COMPILE_MODE="${2:-}"
      shift 2
      ;;
    --build-mode)
      BUILD_MODE="${2:-}"
      shift 2
      ;;
    --update-repo)
      OPT_UPDATE_REPO=1
      shift
      ;;
    --update-feeds)
      OPT_UPDATE_FEEDS=1
      shift
      ;;
    --package-only)
      OPT_PACKAGE_ONLY=1
      shift
      ;;
    --download-packages)
      DOWNLOAD_PACKAGES=1
      shift
      ;;
    --remove-container-before)
      REMOVE_CONTAINER_BEFORE=1
      shift
      ;;
    --remove-container-after)
      REMOVE_CONTAINER_AFTER=1
      shift
      ;;
    --remove-container)
      REMOVE_CONTAINER_AFTER=1
      shift
      ;;
    --clean-cache)
      CLEAN_CACHE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

case "${COMPILE_MODE}" in
  multi|single) ;;
  *)
    echo "Invalid --mode: ${COMPILE_MODE}. Use multi|single" >&2
    exit 1
    ;;
esac

case "${BUILD_MODE}" in
  normal|test) ;;
  *)
    echo "Invalid --build-mode: ${BUILD_MODE}. Use normal|test" >&2
    exit 1
    ;;
esac

mapfile -t targets < <(
  find "${HOST_WORK_DIR}/user" -mindepth 2 -maxdepth 2 -type f -name settings.ini \
    -printf '%h\n' | xargs -r -n1 basename | sort -u
)

if [ "${#targets[@]}" -eq 0 ]; then
  echo "No build targets found under ${HOST_WORK_DIR}/user/*/settings.ini" >&2
  exit 1
fi

args=( --build-mode "${BUILD_MODE}" -m "${COMPILE_MODE}" )
[ "${OPT_UPDATE_REPO}" = "1" ] && args+=( --update-repo )
[ "${OPT_UPDATE_FEEDS}" = "1" ] && args+=( --update-feeds )
[ "${OPT_PACKAGE_ONLY}" = "1" ] && args+=( --package-only )
[ "${DOWNLOAD_PACKAGES}" = "1" ] && args+=( --download-packages )
[ "${REMOVE_CONTAINER_BEFORE}" = "1" ] && args+=( --remove-container-before )
[ "${REMOVE_CONTAINER_AFTER}" = "1" ] && args+=( --remove-container-after )
[ "${CLEAN_CACHE}" = "1" ] && args+=( --clean-cache )

success_targets=()
failed_targets=()

log_step "Targets: ${targets[*]}"
for target in "${targets[@]}"; do
  log_step "Compile target: ${target}"
  set +e
  bash "${LOCAL_COMPILE_SCRIPT}" -t "${target}" "${args[@]}"
  rc=$?
  set -e

  if [ "${rc}" -eq 0 ]; then
    success_targets+=("${target}")
    echo "Target ${target}: SUCCESS"
  else
    failed_targets+=("${target}")
    echo "Target ${target}: FAILED (exit=${rc})"
  fi
done

log_step "Summary"
echo "Success (${#success_targets[@]}): ${success_targets[*]:-none}"
echo "Failed  (${#failed_targets[@]}): ${failed_targets[*]:-none}"

[ "${#failed_targets[@]}" -eq 0 ] || exit 1
