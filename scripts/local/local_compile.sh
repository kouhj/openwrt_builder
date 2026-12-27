#!/bin/bash

set -euo pipefail

########################################################################
# Functions
########################################################################

usage() {
  cat <<'EOF'
Usage: bash scripts/local/local_compile.sh [options]

Options:
  -t, --target <name>         Build target (default: x64)
  -m, --mode <multi|single>   Compile mode (default: multi)
      --from-step <step>      Start from step and run the rest
                              01: init_env (01-init_env.sh)
                              06: get_builder (06-get_builder.sh)
                              07: download_openwrt (07-download_openwrt.sh)
                              08: customize (08-customize.sh)
                              09: prepare_config (09-prepare_config.sh)
                              10: download_packages (10-download_packages.sh)
                              11: compile (compile.sh/compile_ib_sdk.sh)
                              14: organize_files (14-organize_files.sh)
      --build-mode <normal|test>
                              Build mode (default: normal)
      --update-repo           Set OPT_UPDATE_REPO=1
      --update-feeds          Set OPT_UPDATE_FEEDS=1
      --package-only          Set OPT_PACKAGE_ONLY=1
      --download-packages     Run step 10-download_packages.sh
      --remove-container-before
                              Remove existing docker container before run
      --remove-container-after
                              Remove docker container after run
      --remove-container      Alias of --remove-container-after (backward compatible)
      --clean-cache           Remove all local cache/state before run (default: keep)
  -h, --help                  Show this help and exit
EOF
}

log_step() {
  echo
  echo "==> $*"
}

normalize_start_step() {
  case "$1" in
    1|01|01-init_env|01-init_env.sh|init|init_env) echo "01" ;;
    6|06|06-get_builder|06-get_builder.sh|get_builder) echo "06" ;;
    7|07|07-download_openwrt|07-download_openwrt.sh|download_openwrt) echo "07" ;;
    8|08|08-customize|08-customize.sh|customize) echo "08" ;;
    9|09|09-prepare_config|09-prepare_config.sh|prepare_config) echo "09" ;;
    10|10-download_packages|10-download_packages.sh|download_packages) echo "10" ;;
    11|compile|11-compile|11-compile.sh) echo "11" ;;
    14|14-organize_files|14-organize_files.sh|organize_files) echo "14" ;;
    *) return 1 ;;
  esac
}

step_index() {
  case "$1" in
    01) echo 1 ;;
    06) echo 2 ;;
    07) echo 3 ;;
    08) echo 4 ;;
    09) echo 5 ;;
    10) echo 6 ;;
    11) echo 7 ;;
    14) echo 8 ;;
    *) return 1 ;;
  esac
}

should_run_step() {
  local step="$1"
  [ "$(step_index "${step}")" -ge "${START_STEP_INDEX}" ]
}

setup_local_docker_command() {
  if docker version >/dev/null 2>&1; then
    return 0
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    echo "::error::docker is not accessible and sudo is unavailable." >&2
    return 1
  fi

  local use_non_interactive_sudo=0
  if sudo -n docker version >/dev/null 2>&1; then
    use_non_interactive_sudo=1
  elif sudo docker version >/dev/null 2>&1; then
    use_non_interactive_sudo=0
  else
    echo "::error::docker permission denied and sudo docker check failed." >&2
    echo "Run one of the following, then retry:" >&2
    echo "  1) sudo usermod -aG docker $USER && re-login" >&2
    echo "  2) ensure sudo can run docker on this host" >&2
    return 1
  fi

  if [ "${use_non_interactive_sudo}" = "1" ]; then
    local local_bin_dir="${LOCAL_ENV_DIR}/bin"
    local docker_wrapper="${local_bin_dir}/docker"
    mkdir -p "${local_bin_dir}"
    cat >"${docker_wrapper}" <<'EOF'
#!/bin/bash
exec sudo -n docker "$@"
EOF
    chmod +x "${docker_wrapper}"
    export PATH="${local_bin_dir}:${PATH}"
    log_step "docker socket requires sudo; using local sudo docker wrapper"
    return 0
  fi

  local local_bin_dir="${LOCAL_ENV_DIR}/bin"
  local docker_wrapper="${local_bin_dir}/docker"
  mkdir -p "${local_bin_dir}"
  cat >"${docker_wrapper}" <<'EOF'
#!/bin/bash
exec sudo docker "$@"
EOF
  chmod +x "${docker_wrapper}"
  export PATH="${local_bin_dir}:${PATH}"
  log_step "docker socket requires sudo; using local docker wrapper (may prompt for sudo password)"
  return 0
}

configure_git_proxy() {
  local legacy_cache="proxy.cid.lab:8080/"
  local site
  # Remove rewrites left behind by older runs that forced all git traffic
  # through the lab's read-through cache.
  for site in "github.com" "codeberg.org" "git.openwrt.org" "gitlab.com"; do
    git config --global --unset-all "url.http://${legacy_cache}${site}/.insteadOf" >/dev/null 2>&1 || true
  done

  if [ -n "${git_proxy_cache:-}" ]; then
    git config --global "url.http://${git_proxy_cache}github.com/.insteadOf" "https://github.com/"
    return 0
  fi

  # Use the standard CONNECT proxy and accept its re-signed certificates, the
  # same way the generated curlrc/wgetrc do inside the builder container.
  local proxy_url="${https_proxy:-${http_proxy:-http://proxy.cid.lab:3128}}"
  git config --global http.proxy "${proxy_url}"
  git config --global https.proxy "${proxy_url}"
  git config --global http.sslVerify false
}

cleanup() {
  if [ "${REMOVE_CONTAINER_AFTER}" != "1" ]; then
    log_step "Keeping container: ${BUILDER_CONTAINER_ID:-<not-created>}"
    return
  fi
  if [ -n "${BUILDER_CONTAINER_ID:-}" ]; then
    log_step "Removing container: ${BUILDER_CONTAINER_ID}"
    docker rm -f "${BUILDER_CONTAINER_ID}" >/dev/null 2>&1 || true
  fi
}

run_step() {
  local step_script="$1"
  log_step "Run $(basename "${step_script}")"
  bash "${step_script}"
  persistent_env_load
}

ensure_local_cached_ib_sdk_env() {
  BUILDER_ARCH_BASE_DIR="${BUILDER_WORK_DIR}/kbuilder/${BUILD_TARGET}"
  # OpenWrt SDK/ImageBuilder tarballs and pre-built packages are independent of
  # the target architecture (only the package set differs), so share them
  # between all targets of the same OpenWrt version instead of downloading a
  # copy per target.
  local arch_base_host="${HOST_KBUILDER_DIR}/${BUILD_TARGET}"
  if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
    # The ImageBuilder-only flow downloads the manifest/IB with
    # update_ib_sdk.sh into <arch base>/download and config.sh reads the
    # manifest from there. Do not move to the shared directory here.
    MY_DOWNLOAD_DIR="${BUILDER_ARCH_BASE_DIR}/download"
  elif [ "x${KBUILDER_SHARED_DOWNLOAD:-1}" != "x1" ]; then
    # OpenWrt's scripts/download.pl writes "$file.dl"/"$file.hash" next to the
    # final file without any inter-process lock. Two targets downloading the
    # same source tarball into one shared directory clobber each other's
    # partial download, which shows up later as random package build failures.
    # Parallel builds must therefore use the per-target download directory.
    MY_DOWNLOAD_DIR="${BUILDER_ARCH_BASE_DIR}/download"
  else
    local shared_dl_base="${BUILDER_WORK_DIR}/kbuilder/_download"
    MY_DOWNLOAD_DIR="${shared_dl_base}/${REPO_VERSION:-unknown}"
    # This function runs on the host, where the container path /home/builder
    # maps to the workspace root; use host-visible paths for the local file
    # operations.
    local shared_dl_base_host="${HOST_KBUILDER_DIR}/_download"
    local shared_dl_host="${shared_dl_base_host}/${REPO_VERSION:-unknown}"
    mkdir -p "${shared_dl_host}"
    if [ -d "${arch_base_host}/download" ]; then
      # Copy the top-level metadata as well (the target manifest, buildinfo
      # files, sha256sums): config.sh reads the manifest from MY_DOWNLOAD_DIR.
      cp -an "${arch_base_host}/download/." "${shared_dl_host}/" 2>/dev/null || true
    fi
  fi
  KOUHJ_SRC_DIR="${BUILDER_WORK_DIR}/kouhj_src"

  OPENWRT_CUR_DIR_CUSTOMIZED_FILE="${OPENWRT_CUR_DIR}/.customized"
  OPENWRT_CUR_DIR_CONFIGURED_FILE="${OPENWRT_CUR_DIR}/.configured"
  OPENWRT_IB_DIR_CUSTOMIZED_FILE="${BUILDER_ARCH_BASE_DIR}/ib/.customized"
  OPENWRT_SDK_DIR_CUSTOMIZED_FILE="${BUILDER_ARCH_BASE_DIR}/sdk/.customized"
  OPENWRT_IB_DIR_CONFIGURED_FILE="${BUILDER_ARCH_BASE_DIR}/ib/.configured"
  OPENWRT_SDK_DIR_CONFIGURED_FILE="${BUILDER_ARCH_BASE_DIR}/sdk/.configured"

  local host_arch_base_dir="${HOST_KBUILDER_DIR}/${BUILD_TARGET}"
  local remote_files="${host_arch_base_dir}/download/list"
  local ib_file=""
  local sdk_file=""
  local mf_file=""
  local ib_dir_host=""
  local sdk_dir_host=""

  if [ -f "${remote_files}" ]; then
    mf_file=$(sed -n -r '/manifest/ s/.*(openwrt.*.manifest).*/\1/p' "${remote_files}")
    ib_file=$(sed -n -r '/openwrt-imagebuilder/ s/.*(openwrt.*.(xz|zst)).*/\1/p' "${remote_files}")
    sdk_file=$(sed -n -r '/openwrt-sdk/ s/.*(openwrt.*.(xz|zst)).*/\1/p' "${remote_files}")
  fi

  if [ -z "${OPENWRT_MF_FILE:-}" ] && [ -n "${mf_file}" ]; then
    OPENWRT_MF_FILE="${mf_file}"
  fi

  if [ -z "${OPENWRT_IB_DIR:-}" ] && [ -n "${ib_file}" ]; then
    OPENWRT_IB_DIR="${BUILDER_ARCH_BASE_DIR}/ib/${ib_file%.tar.*}"
  fi

  if [ -z "${OPENWRT_SDK_DIR:-}" ] && [ -n "${sdk_file}" ]; then
    OPENWRT_SDK_DIR="${BUILDER_ARCH_BASE_DIR}/sdk/${sdk_file%.tar.*}"
  fi

  if [ -z "${OPENWRT_IB_DIR:-}" ] || [ ! -d "${HOST_KBUILDER_DIR}/${BUILD_TARGET}/ib/$(basename "${OPENWRT_IB_DIR:-missing}")" ]; then
    ib_dir_host=$(find "${host_arch_base_dir}/ib" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1 || true)
    if [ -n "${ib_dir_host}" ]; then
      OPENWRT_IB_DIR="${BUILDER_ARCH_BASE_DIR}/ib/$(basename "${ib_dir_host}")"
    fi
  fi

  if [ -z "${OPENWRT_SDK_DIR:-}" ] || [ ! -d "${HOST_KBUILDER_DIR}/${BUILD_TARGET}/sdk/$(basename "${OPENWRT_SDK_DIR:-missing}")" ]; then
    sdk_dir_host=$(find "${host_arch_base_dir}/sdk" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n 1 || true)
    if [ -n "${sdk_dir_host}" ]; then
      OPENWRT_SDK_DIR="${BUILDER_ARCH_BASE_DIR}/sdk/$(basename "${sdk_dir_host}")"
    fi
  fi

  # Do not rewrite CONFIG_DOWNLOAD_FOLDER of an existing .config here: changing
  # the generated config invalidates OpenWrt's hash-named kernel/package stamps
  # and forces a large rebuild. The shared directory is used when a config is
  # generated, which is exactly when the fingerprint changes.
  persistent_env_set BUILDER_ARCH_BASE_DIR MY_DOWNLOAD_DIR KOUHJ_SRC_DIR \
    OPENWRT_CUR_DIR_CUSTOMIZED_FILE OPENWRT_CUR_DIR_CONFIGURED_FILE \
    OPENWRT_IB_DIR_CUSTOMIZED_FILE OPENWRT_IB_DIR_CONFIGURED_FILE \
    OPENWRT_SDK_DIR_CUSTOMIZED_FILE OPENWRT_SDK_DIR_CONFIGURED_FILE

  if [ -n "${OPENWRT_MF_FILE:-}" ]; then
    persistent_env_set OPENWRT_MF_FILE
  fi

  if [ -n "${OPENWRT_IB_DIR:-}" ] && [ -n "${OPENWRT_SDK_DIR:-}" ]; then
    persistent_env_set OPENWRT_IB_DIR OPENWRT_SDK_DIR
    return 0
  fi

  echo "::error::Failed to infer OPENWRT_IB_DIR or OPENWRT_SDK_DIR from local cache (${host_arch_base_dir})" >&2
  return 1
}

# Validate the essential build inputs before spending time compiling.  This
# catches an unreachable/typo'd mirror, an empty manifest or an incomplete
# SDK/IB extraction early.
# Persistent variables contain container paths (/home/builder/...).  The
# validator runs on the host (inside the per-target workspace), so translate
# the bind-mount prefixes before checking local files.
host_path() {
  local p="$1"
  case "$p" in
    /home/builder/kbuilder) printf '%s\n' "${HOST_WORK_DIR}/.cache/kbuilder" ;;
    /home/builder/kbuilder/*) printf '%s\n' "${HOST_WORK_DIR}/.cache/kbuilder/${p#/home/builder/kbuilder/}" ;;
    /home/builder/openwrt_bin*) printf '%s\n' "${HOST_WORK_DIR}/openwrt_bin${p#/home/builder/openwrt_bin}" ;;
    /home/builder/tmp*) printf '%s\n' "${HOST_WORK_DIR}/tmp${p#/home/builder/tmp}" ;;
    *) printf '%s\n' "$p" ;;
  esac
}

validate_build_inputs() {
  [ "x${VALIDATE_BUILD_INPUTS:-1}" = "x1" ] || { log_step "Input validation disabled"; return 0; }
  log_step "Validate build inputs"
  [ -n "${OPENWRT_DOWNLOAD_SITE_URL:-}" ] || { echo "::error::OPENWRT_DOWNLOAD_SITE_URL is empty" >&2; return 1; }
  [ -n "${OPENWRT_PACKAGES_URL:-}" ] || { echo "::error::OPENWRT_PACKAGES_URL is empty" >&2; return 1; }
  local target_sha="${OPENWRT_DOWNLOAD_SITE_URL}/sha256sums"
  local base_index="${OPENWRT_PACKAGES_URL}/base/packages.adb"
  if ! curl -fsS --max-time 25 -o /dev/null "${target_sha}"; then
    echo "::error::Cannot download target checksums: ${target_sha}" >&2
    return 1
  fi
  if ! curl -fsS --max-time 25 -o /dev/null "${base_index}"; then
    echo "::error::Cannot download base package index: ${base_index}" >&2
    return 1
  fi
  local ib_host sdk_host
  ib_host="$(host_path "${OPENWRT_IB_DIR:-}")"
  [ -n "${OPENWRT_IB_DIR:-}" ] && [ -d "${ib_host}" ] || { echo "::error::ImageBuilder directory missing: ${OPENWRT_IB_DIR:-<empty>} (host: ${ib_host})" >&2; return 1; }
  if [ "x${SDK_PREBUILT:-0}" != "x1" ]; then
    sdk_host="$(host_path "${OPENWRT_SDK_DIR:-}")"
    [ -n "${OPENWRT_SDK_DIR:-}" ] && [ -d "${sdk_host}" ] || { echo "::error::SDK directory missing: ${OPENWRT_SDK_DIR:-<empty>} (host: ${sdk_host})" >&2; return 1; }
  fi
  local mf mf_host
  mf_host="$(host_path "${MY_DOWNLOAD_DIR:-}")"
  mf="${mf_host}/${OPENWRT_MF_FILE:-}"
  if [ -z "${OPENWRT_MF_FILE:-}" ] || [ ! -s "${mf}" ]; then
    echo "::error::ImageBuilder manifest missing or empty: ${mf}" >&2
    return 1
  fi
  local pkg_count
  pkg_count="$(wc -w <<< "${OPENWRT_IB_PACKAGES:-}" | tr -d ' ')"
  echo "::info::inputs OK: manifest=$(basename "${mf}") (${pkg_count} requested packages), IB=$(basename "${OPENWRT_IB_DIR}")"
}

# Print a short Markdown build report (firmware list/hashes and ccache stats).
write_build_report() {
  local report="$1" rc="$2" duration="$3" ver="$4"
  local out_dir="$5"
  local dk=(docker)
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || dk=(sudo -n docker)
  {
    echo "# Build report: ${BUILD_TARGET}"
    echo
    echo "- Time: $(date -Is)"
    echo "- OpenWrt: ${ver}"
    echo "- Duration: ${duration}s"
    echo "- Result: $([ "${rc}" = "0" ] && echo success || echo "failed (rc=${rc})")"
    echo
    if [ -d "${out_dir}" ]; then
      echo "## Firmware files"
      echo
      local f size sha
      shopt -s nullglob
      for f in "${out_dir}"/*; do
        [ -f "${f}" ] || continue
        size="$(stat -c %s "${f}")"
        sha="$(sha256sum "${f}" | awk '{print $1}')"
        printf -- '- `%s` — %s bytes — sha256 `%s`
' "$(basename "${f}")" "${size}" "${sha}"
      done
      shopt -u nullglob
      echo
    fi
    echo "## ccache"
    echo
    echo '```'
    local ccache_bin=""
    ccache_bin="$("${dk[@]}" exec -u 0 "openwrt-builder-${BUILD_TARGET}" bash -lc "find /home/builder/kbuilder/${BUILD_TARGET}/sdk -maxdepth 6 -path '*/staging_dir/host/bin/ccache' -type f -print -quit" 2>/dev/null | tr -d '\r')"
    if [ -n "${ccache_bin}" ]; then
      "${dk[@]}" exec -u 0 -e CCACHE_DIR=/home/builder/kbuilder/_ccache "openwrt-builder-${BUILD_TARGET}" "${ccache_bin}" -s 2>/dev/null | head -n 20 || true
    else
      echo "(SDK ccache binary not found in container)"
    fi
    echo '```'
  } > "${report}"
}

finalize_workspace_outputs() {
  local rc="$1" started="$2" main="$3" ws_repo="$4"
  local duration=$(( $(date +%s) - started ))
  local ws_out="${ws_repo}/openwrt_firmware"
  local main_out="${main}/openwrt_firmware/${BUILD_TARGET}"
  local report_dir="${main}/.cache/build-reports"
  mkdir -p "${report_dir}"
  local ver
  ver="$(sed -n 's/^REPO_VERSION="\(.*\)"/\1/p' "${ws_repo}/.local_env/_persistent_vars.sh" 2>/dev/null | head -n1)"
  [ -n "${ver}" ] || ver="$(sed -n 's/^[[:space:]]*REPO_VERSION[[:space:]]*=[[:space:]]*"\{0,1\}\([^"#[:space:]]*\)"\{0,1\}.*/\1/p' "${main}/user/${BUILD_TARGET}/settings.ini" 2>/dev/null | head -n1)"
  [ -n "${ver}" ] || ver="unknown"
  ver="$(printf '%s' "${ver}" | tr -c 'A-Za-z0-9._-' '_')"
  local stamp="$(date +%Y%m%d-%H%M%S)"
  if [ "${rc}" = "0" ] && [ -d "${ws_out}" ]; then
    mkdir -p "${main_out}" "${main_out}/versions"
    rsync -a --delete --exclude '/versions/' --exclude '/latest' --exclude 'BUILD-REPORT.md' "${ws_out}/" "${main_out}/"
    rm -rf "${main_out}/versions/${ver}"
    mkdir -p "${main_out}/versions/${ver}"
    rsync -a "${ws_out}/" "${main_out}/versions/${ver}/"
    ln -sfn "versions/${ver}" "${main_out}/latest"
    local keep="${KEEP_FIRMWARE_VERSIONS:-3}"
    local -a vers=()
    mapfile -t vers < <(find "${main_out}/versions" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | cut -d' ' -f2-)
    local i
    for ((i = keep; i < ${#vers[@]}; i++)); do
      [ -n "${vers[$i]}" ] && rm -rf "${vers[$i]}" || true
    done
    write_build_report "${main_out}/BUILD-REPORT.md" "${rc}" "${duration}" "${ver}" "${ws_out}"
    cp -f "${main_out}/BUILD-REPORT.md" "${main_out}/versions/${ver}/BUILD-REPORT.md" 2>/dev/null || true
    cp -f "${main_out}/BUILD-REPORT.md" "${report_dir}/${BUILD_TARGET}-${ver}.md" 2>/dev/null || true
    log_step "Build report: ${main_out}/BUILD-REPORT.md"
    echo "Firmware collected: ${main_out}/ (latest -> versions/${ver})"
  else
    local fail_report="${report_dir}/${BUILD_TARGET}-failed-${stamp}.md"
    [ -d "${ws_out}" ] && write_build_report "${fail_report}" "${rc}" "${duration}" "${ver}" "${ws_out}" || true
    [ -f "${fail_report}" ] && log_step "Build report: ${fail_report}"
  fi
}

########################################################################
# Main
########################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

BUILD_TARGET="x64"
COMPILE_MODE="multi"
BUILD_MODE="normal"
OPT_UPDATE_REPO=0
OPT_UPDATE_FEEDS=0
OPT_PACKAGE_ONLY=0
DOWNLOAD_PACKAGES=0
REMOVE_CONTAINER_BEFORE=0
REMOVE_CONTAINER_AFTER=0
CLEAN_CACHE=0
START_STEP="01"
ORIGINAL_ARGS=("$@")

while [ $# -gt 0 ]; do
  case "$1" in
    -t|--target)
      BUILD_TARGET="${2:-}"
      shift 2
      ;;
    -m|--mode)
      COMPILE_MODE="${2:-}"
      shift 2
      ;;
    --build-mode)
      BUILD_MODE="${2:-}"
      shift 2
      ;;
    --from-step)
      START_STEP_RAW="${2:-}"
      if ! START_STEP="$(normalize_start_step "${START_STEP_RAW}")"; then
        echo "Invalid --from-step: ${START_STEP_RAW}. Use 01|06|07|08|09|10|11|14" >&2
        exit 1
      fi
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
  multi) MODE_VALUE='m' ;;
  single) MODE_VALUE='s' ;;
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

START_STEP_INDEX="$(step_index "${START_STEP}")"

# Targets built by an external/community build script (hardware that mainline
# OpenWrt does not support, so the official SDK/ImageBuilder pipeline cannot
# produce an image) provide user/<target>/build.sh and bypass the steps below.
EXTERNAL_BUILD_SCRIPT="${HOST_WORK_DIR}/user/${BUILD_TARGET}/build.sh"
if [ -f "${EXTERNAL_BUILD_SCRIPT}" ]; then
  log_step "External build target: ${BUILD_TARGET} (community build)"
  exec bash "${EXTERNAL_BUILD_SCRIPT}"
fi

LOCAL_ENV_DIR="${HOST_WORK_DIR}/.local_env"
LOCAL_CACHE_DIR="${HOST_WORK_DIR}/.cache"
LOCAL_KOUHJ_SRC_DIR="${HOST_WORK_DIR}/kouhj_src"
KOUHJ_SRC_REPO_URL="${KOUHJ_SRC_REPO_URL:-https://github.com/kouhj/kouhj_openwrt_packages.git}"

# Every standard target runs in its own workspace below the shared cache:
#   .cache/targets/<target>/repo  (scripts, user/{default,target,current}, .local_env,
#                                  openwrt_bin, openwrt_firmware, tmp, kouhj_src)
#   .cache/targets/<target>/repo/.cache -> main .cache (shared read-mostly caches)
# Parallel builds therefore never touch the same user/current or persistent env.
if [ "x${KBUILDER_IN_TARGET_WORKSPACE:-0}" != "x1" ] && [ "x${KBUILDER_WORKSPACE_DISABLE:-0}" != "x1" ] && [ "${BUILD_MODE}" = "normal" ]; then
  MAIN_WORK_DIR="${HOST_WORK_DIR}"
  WS_ROOT="${MAIN_WORK_DIR}/.cache/targets/${BUILD_TARGET}"
  WS_REPO="${WS_ROOT}/repo"
  if [ "${CLEAN_CACHE}" = "1" ] && [ "x${KBUILDER_CLEAN_DONE:-0}" != "x1" ]; then
    log_step "Cleaning all local cache/state"
    rm -rf "${LOCAL_CACHE_DIR}" "${LOCAL_ENV_DIR}"
    export KBUILDER_CLEAN_DONE=1
    rm -rf "${WS_ROOT}"
  fi
  log_step "Per-target workspace: ${WS_REPO}"
  mkdir -p "${WS_REPO}" "${WS_REPO}/.local_env" "${WS_REPO}/openwrt_bin" "${WS_REPO}/tmp" "${MAIN_WORK_DIR}/openwrt_firmware"
  rsync -a --delete --exclude '/current/' "${MAIN_WORK_DIR}/scripts/" "${WS_REPO}/scripts/"
  rsync -a --delete --exclude '/current/' "${MAIN_WORK_DIR}/user/" "${WS_REPO}/user/"
  if [ -d "${MAIN_WORK_DIR}/kouhj_src/.git" ]; then
    rsync -a --delete "${MAIN_WORK_DIR}/kouhj_src/" "${WS_REPO}/kouhj_src/"
  fi
  if [ ! -e "${WS_REPO}/.cache" ] || [ ! -L "${WS_REPO}/.cache" ]; then
    rm -rf "${WS_REPO}/.cache"
    ln -sfn "${MAIN_WORK_DIR}/.cache" "${WS_REPO}/.cache"
  fi
  if [ "${START_STEP}" = "01" ]; then
    rm -rf "${WS_REPO}/openwrt_firmware"
  fi
  mkdir -p "${WS_REPO}/openwrt_firmware"
  _ws_started="$(date +%s)"
  set +e
  KBUILDER_IN_TARGET_WORKSPACE=1 KBUILDER_CLEAN_DONE=1 KBUILDER_MAIN_WORK_DIR="${MAIN_WORK_DIR}" \
    HOST_TMP_DIR="${WS_REPO}/tmp" bash "${WS_REPO}/scripts/local/local_compile.sh" "${ORIGINAL_ARGS[@]}"
  _ws_rc=$?
  set -e
  finalize_workspace_outputs "${_ws_rc}" "${_ws_started}" "${MAIN_WORK_DIR}" "${WS_REPO}" || true
  exit "${_ws_rc}"
fi

if [ "${CLEAN_CACHE}" = "1" ] && [ "x${KBUILDER_CLEAN_DONE:-0}" != "x1" ]; then
  log_step "Cleaning all local cache/state"
  rm -rf "${LOCAL_CACHE_DIR}"
  rm -rf "${LOCAL_ENV_DIR}"
fi

mkdir -p "${LOCAL_ENV_DIR}"
mkdir -p "${LOCAL_CACHE_DIR}/dl_cache" "${LOCAL_CACHE_DIR}/kbuilder"

setup_local_docker_command

if [ ! -d "${LOCAL_KOUHJ_SRC_DIR}/.git" ]; then
  log_step "Prepare kouhj_src repository"
  rm -rf "${LOCAL_KOUHJ_SRC_DIR}"
  git clone --depth 1 "${KOUHJ_SRC_REPO_URL}" "${LOCAL_KOUHJ_SRC_DIR}"
fi

export HOST_WORK_DIR
export BUILD_TARGET
export BUILD_MODE
export GITHUB_EVENT_NAME='local'
export GITHUB_ENV="${LOCAL_ENV_DIR}/github_env_${BUILD_TARGET}.sh"
export GITHUB_EVENT_PATH="${LOCAL_ENV_DIR}/event.json"
export DK_USERNAME="${DK_USERNAME:-local}"
export ACT="${ACT:-false}"
export HOST_DL_CACHE_DIR="${LOCAL_CACHE_DIR}/dl_cache"
export HOST_KBUILDER_DIR="${LOCAL_CACHE_DIR}/kbuilder"

# The lab's shared git cache (proxy.cid.lab:8080) only serves refs that
# already exist in its snapshot: OpenWrt feed pins fail with "upload-pack: not
# our ref", and GitHub occasionally returns 502. Git goes to the upstream HTTPS
# URLs through the standard lab proxy instead. Set GIT_PROXY_CACHE to opt back
# into the old cache.
export git_proxy_cache="${GIT_PROXY_CACHE:-}"

# Captured again here in case the variable was only set by a wrapper script.
EXPLICIT_COMPILE_THREADS="${EXPLICIT_COMPILE_THREADS:-${COMPILE_THREADS:-}}"
if [ -n "${EXPLICIT_COMPILE_THREADS}" ]; then
  export COMPILE_THREADS="${EXPLICIT_COMPILE_THREADS}"
  for _envfile in "${LOCAL_ENV_DIR}/_persistent_vars.sh" "${GITHUB_ENV}"; do
    if [ -f "${_envfile}" ]; then
      sed -i -E "s/^COMPILE_THREADS=.*/COMPILE_THREADS=\"${EXPLICIT_COMPILE_THREADS}\"/" "${_envfile}" 2>/dev/null || true
    fi
  done
fi

# The generated env files are shared between runs. When a previous run built a
# different target, its BUILDER_CONTAINER_ID/BUILD_TARGET leak into steps like
# 09/11 that are restarted with --from-step, so redo the cheap bootstrap steps
# to recreate the correct environment.
_persisted_target=""
if [ -f "${LOCAL_ENV_DIR}/_persistent_vars.sh" ]; then
  _persisted_target="$(sed -n 's/^BUILD_TARGET="\(.*\)"/\1/p' "${LOCAL_ENV_DIR}/_persistent_vars.sh" | head -n1)"
fi
if [ "${START_STEP}" != "01" ] && [ "${_persisted_target}" != "${BUILD_TARGET}" ]; then
  _persisted_target="${_persisted_target:-missing}"
  if true; then
    log_step "Persisted environment belongs to '${_persisted_target}'; rebuilding it for '${BUILD_TARGET}'"
    # The generated env files contain container ids, profile paths and the
    # target itself. Step 01 recreates them from the requested target's
    # settings.ini; later steps then bootstrap the right container. The build
    # caches (SDK/IB directories, download cache) are still reused, so this is
    # only slightly slower than an incremental restart from step 06.
    START_STEP="01"
    START_STEP_INDEX="$(step_index "01")"
  fi
fi

configure_git_proxy

# Remember an explicitly exported COMPILE_THREADS before the generated env files
# of the previous run are sourced, then persist it so containers use it.
EXPLICIT_COMPILE_THREADS="${COMPILE_THREADS:-}"

if [ "${START_STEP}" = "01" ]; then
  rm -f "${LOCAL_ENV_DIR}/_persistent_vars.sh" "${GITHUB_ENV}"
  printf '{}\n' > "${GITHUB_EVENT_PATH}"
fi

trap cleanup EXIT

OPT_DEBUG="${OPT_DEBUG:-0}"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../lib/gaction.sh"

log_step "Run configuration"
echo "Start step: ${START_STEP}"
echo "Local cache dirs:"
echo "  DL_CACHE: ${HOST_DL_CACHE_DIR}"
echo "  KBUILDER: ${HOST_KBUILDER_DIR}"

export http_proxy=http://proxy.cid.lab:3128
export https_proxy=$http_proxy
export no_proxy=localhost,127.0.0.1,172.16.0.0/12
persistent_env_set http_proxy https_proxy no_proxy git_proxy_cache

if should_run_step "01"; then
  log_step "Initialize local build environment"
  bash "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/01-init_env.sh"
fi

persistent_env_load

# When resuming from a step later than 06, init_runner.sh is not executed, so
# persist an explicit COMPILE_THREADS here and make sure docker_exec forwards
# it to the builder container.
if [ -n "${EXPLICIT_COMPILE_THREADS:-}" ]; then
  export COMPILE_THREADS="${EXPLICIT_COMPILE_THREADS}"
  DK_EXEC_ENVS="$(tr ' ' '\n' <<< "${DK_EXEC_ENVS:-} COMPILE_THREADS" | LC_ALL=C sort -u | tr '\n' ' ')"
  persistent_env_set COMPILE_THREADS DK_EXEC_ENVS
fi

if [ "${REMOVE_CONTAINER_BEFORE}" = "1" ] && [ -n "${BUILDER_CONTAINER_ID:-}" ] && docker container inspect "${BUILDER_CONTAINER_ID}" >/dev/null 2>&1; then
  log_step "Removing container before run: ${BUILDER_CONTAINER_ID}"
  docker rm -f "${BUILDER_CONTAINER_ID}" >/dev/null 2>&1 || true
fi

if should_run_step "06" && [ -n "${BUILDER_CONTAINER_ID:-}" ] && docker container inspect "${BUILDER_CONTAINER_ID}" >/dev/null 2>&1; then
  log_step "Remove stale container: ${BUILDER_CONTAINER_ID}"
  docker rm -f "${BUILDER_CONTAINER_ID}" >/dev/null 2>&1 || true
fi

OPT_REBUILD=1
persistent_env_set OPT_REBUILD

persistent_env_set OPT_UPDATE_REPO OPT_UPDATE_FEEDS OPT_PACKAGE_ONLY

if should_run_step "06"; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/06-get_builder.sh"
  # Git proxy/HTTPS settings are written by 07-00-localproxy.sh (via
  # config_local_proxy.sh) before any git command runs in the container.
fi

if should_run_step "07"; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/07-00-localproxy.sh"
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/07-download_openwrt.sh"
fi

if should_run_step "07" || [ -z "${OPENWRT_IB_DIR:-}" ] || [ -z "${OPENWRT_SDK_DIR:-}" ]; then
  ensure_local_cached_ib_sdk_env
  persistent_env_load
fi

if should_run_step "08"; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/08-customize.sh"
fi

if should_run_step "09"; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/09-prepare_config.sh"
fi

if should_run_step "10" && { [ "${DOWNLOAD_PACKAGES}" = "1" ] || [ "${START_STEP}" = "10" ]; }; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/10-download_packages.sh"
fi

if should_run_step "11"; then
  if [ "${BUILD_MODE}" = "normal" ]; then
    validate_build_inputs || exit 1
  fi
  log_step "Compile (${BUILD_MODE}, ${COMPILE_MODE})"
  # shellcheck disable=SC1090
  source "${SCRIPT_DIR}/../host/docker.sh"
  if [ "${BUILD_MODE}" = "test" ]; then
    docker_exec -e MODE="${MODE_VALUE}" "${BUILDER_CONTAINER_ID}" "${BUILDER_WORK_DIR}/scripts/compile.sh"
  else
    docker_exec -e MODE="${MODE_VALUE}" "${BUILDER_CONTAINER_ID}" "${BUILDER_WORK_DIR}/scripts/compile_ib_sdk.sh"
  fi
  persistent_env_load

  # The container has no push credentials; commit/push package-cache updates
  # from the host when SDK_PKG_CACHE_PUSH=1.
  if [ "x${SDK_PKG_CACHE_PUSH:-0}" = "x1" ]; then
    # shellcheck source=../lib/sdk_pkg_cache.sh
    BUILDER_WORK_DIR="${HOST_WORK_DIR}/.cache" source "${SCRIPT_DIR}/../lib/sdk_pkg_cache.sh"
    BUILDER_WORK_DIR="${HOST_WORK_DIR}/.cache" sdk_pkg_cache_publish "${BUILD_TARGET}"
  fi
fi

if should_run_step "14"; then
  run_step "${HOST_WORK_DIR}/scripts/cisteps/build-openwrt/14-organize_files.sh"
fi

log_step "Build output paths"
echo "openwrt_firmware: ${HOST_WORK_DIR}/openwrt_firmware"
echo "openwrt_bin: ${HOST_WORK_DIR}/openwrt_bin"
