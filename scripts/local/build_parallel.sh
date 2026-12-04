#!/bin/bash
# Build several targets in parallel, each inside its own runner container.
#
# The normal pipeline keeps per-run state in user/current, .local_env and
# openwrt_firmware.  Those paths are shared by every target, so two plain
# local_compile.sh runs cannot overlap.  This script gives every target its own
# copy of that state and runs the unchanged pipeline in a dedicated "runner"
# container (a second container layer on top of the usual openwrt-builder-<target>),
# while sharing the expensive caches (.cache/kbuilder, dl_cache) and the source
# checkout on the host.
#
# Usage:
#   bash scripts/local/build_parallel.sh                 # all targets in user/
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 -j 48
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --from-step 11
#   bash scripts/local/build_parallel.sh -t ax3000t --clean-workspaces
#
# Logs: .cache/build-logs/<target>.log
# Firmware: openwrt_firmware/<target>/ (per-target directory)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CACHE_DIR="${HOST_WORK_DIR}/.cache"
PARALLEL_ROOT="${CACHE_DIR}/parallel"
LOG_DIR="${CACHE_DIR}/build-logs"
RUNNER_IMAGE="${RUNNER_IMAGE:-kouhj/openwrt-buildenv:latest}"
RUNNER_PREFIX="${RUNNER_PREFIX:-openwrt-runner-}"

TARGETS=""
JOBS=""
FROM_STEP=""
PUSH=0
REMOVE_BEFORE=0
CLEAN_WORKSPACES=0
DRY_RUN=0
NO_LOGS=0

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    -t|--targets) TARGETS="${2:?}"; shift 2 ;;
    -j|--jobs) JOBS="${2:?}"; shift 2 ;;
    -s|--from-step) FROM_STEP="${2:?}"; shift 2 ;;
    --cache-push) PUSH=1; shift ;;
    --remove-container-before) REMOVE_BEFORE=1; shift ;;
    --clean-workspaces) CLEAN_WORKSPACES=1; shift ;;
    --no-logs) NO_LOGS=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -z "${TARGETS}" ]; then
  TARGETS="$(cd "${HOST_WORK_DIR}/user" && find . -maxdepth 1 -mindepth 1 -type d -printf '%f\n' \
    | grep -vE '^(current|default)$' | sort | paste -sd, -)"
fi
IFS=',' read -r -a target_list <<< "${TARGETS}"
[ ${#target_list[@]} -gt 0 ] || { echo "no targets found" >&2; exit 2; }

NPROC="$(nproc)"
JOBS_TOTAL="${JOBS:-${NPROC}}"
JOBS_PER=$(( JOBS_TOTAL / ${#target_list[@]} ))
[ "${JOBS_PER}" -lt 4 ] && JOBS_PER=4
[ "${JOBS_PER}" -gt 64 ] && JOBS_PER=64

mkdir -p "${LOG_DIR}" "${PARALLEL_ROOT}"

# Docker wrapper: this script itself runs on the host, where docker may need sudo.
DOCKER=()
if docker info >/dev/null 2>&1; then
  DOCKER=(docker)
elif sudo -n docker info >/dev/null 2>&1; then
  DOCKER=(sudo -n docker)
else
  echo "docker is not accessible (neither directly nor via sudo -n)" >&2
  exit 1
fi
docker_do() { "${DOCKER[@]}" "$@"; }

if [ "${PUSH}" = "1" ]; then
  echo "NOTE: --cache-push with parallel builds writes the shared package-cache" >&2
  echo "      repository concurrently; it is safer to push from a single build." >&2
fi

echo "targets : ${target_list[*]}"
echo "jobs    : ${JOBS_PER} per target (${JOBS_TOTAL} total, ${NPROC} cores)"
[ -n "${FROM_STEP}" ] && echo "from    : step ${FROM_STEP}"
echo "logs    : ${LOG_DIR}/"
echo "runner  : ${RUNNER_IMAGE}"

mkdir -p "${HOST_WORK_DIR}/openwrt_firmware"

cleanup() {
  local target
  for target in "${target_list[@]}"; do
    docker_do rm -f "${RUNNER_PREFIX}${target}" >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT INT TERM

declare -a names=() statuses=() logs=() runners=()

prepare_workspace() {
  local target="$1" ws="$2"
  local repo="${ws}/repo"
  if [ "${CLEAN_WORKSPACES}" = "1" ]; then
    rm -rf "${ws}"
  fi
  mkdir -p "${repo}"
  # The runner executes the real scripts from a per-target copy so that
  # HOST_WORK_DIR resolves to the workspace, and every path handed to the
  # inner build container is a host path inside this workspace.
  rsync -a --delete "${HOST_WORK_DIR}/scripts/" "${repo}/scripts/"
  rsync -a --delete "${HOST_WORK_DIR}/user/" "${repo}/user/"
  rm -rf "${repo}/user/current"
  mkdir -p "${repo}/kouhj_src" "${repo}/.local_env" \
           "${repo}/openwrt_firmware" "${repo}/openwrt_bin" "${repo}/tmp"
  chmod 777 "${repo}/tmp"
  if [ -d "${HOST_WORK_DIR}/kouhj_src/.git" ]; then
    rsync -a --delete "${HOST_WORK_DIR}/kouhj_src/" "${repo}/kouhj_src/"
  fi
  # Shared caches: the symlink is absolute, so the host docker daemon
  # resolves .cache/kbuilder and .cache/dl_cache to the real cache dirs.
  ln -sfn "${CACHE_DIR}" "${repo}/.cache"
}

start_runner() {
  local target="$1" ws="$2" log="$3"
  local name="${RUNNER_PREFIX}${target}"
  local repo="${ws}/repo"
  local -a cmd=(bash scripts/local/local_compile.sh -t "${target}")
  [ -n "${FROM_STEP}" ] && cmd+=(--from-step "${FROM_STEP}")
  [ "${REMOVE_BEFORE}" = "1" ] && cmd+=(--remove-container-before)

  docker_do rm -f "${name}" >/dev/null 2>&1 || true

  local -a run=(run -d --name "${name}" -u 0 --network host
    -e "HOST_TMP_DIR=${repo}/tmp"
    -e "COMPILE_THREADS=${JOBS_PER}"
    -e "SDK_PKG_CACHE_PUSH=${PUSH}"
    -v "${HOST_WORK_DIR}:${HOST_WORK_DIR}"
    -v "/var/run/docker.sock:/var/run/docker.sock"
    -v "/usr/bin/docker:/usr/bin/docker:ro"
    "${RUNNER_IMAGE}" /bin/bash -lc "cd $(printf '%q' "${repo}") && $(printf '%q ' "${cmd[@]}")")

  docker_do "${run[@]}" >"${ws}/.runner-id" 2>"${ws}/.runner-err" || {
    echo "failed to start runner for ${target}:" >&2
    sed 's/^/  /' "${ws}/.runner-err" >&2
    return 1
  }

  if [ "${NO_LOGS}" != "1" ]; then
    docker_do logs -f "${name}" >"${log}" 2>&1 &
  fi
}

collect_firmware() {
  local target="$1" ws="$2"
  if [ -d "${ws}/repo/openwrt_firmware" ]; then
    mkdir -p "${HOST_WORK_DIR}/openwrt_firmware/${target}"
    rsync -a --delete "${ws}/repo/openwrt_firmware/" "${HOST_WORK_DIR}/openwrt_firmware/${target}/" || true
  fi
}

for target in "${target_list[@]}"; do
  if [ ! -d "${HOST_WORK_DIR}/user/${target}" ]; then
    echo "skip unknown target: ${target}" >&2
    continue
  fi
  ws="${PARALLEL_ROOT}/${target}"
  log="${LOG_DIR}/${target}.log"
  echo "=== ${target} -> ${log}"
  if [ "${DRY_RUN}" = "1" ]; then
    echo "    (dry run) workspace ${ws}"
    echo "    (dry run) runner ${RUNNER_PREFIX}${target} runs: bash scripts/local/local_compile.sh -t ${target} ${FROM_STEP:+--from-step ${FROM_STEP}}"
    continue
  fi
  prepare_workspace "${target}" "${ws}" || { echo "workspace prep failed: ${target}" >&2; continue; }
  start_runner "${target}" "${ws}" "${log}" || continue
  names+=("${target}")
  runners+=("${RUNNER_PREFIX}${target}")
  logs+=("${log}")
done

[ "${DRY_RUN}" = "1" ] && exit 0
[ ${#names[@]} -gt 0 ] || { echo "no build started" >&2; exit 2; }

status=0
for i in "${!names[@]}"; do
  target="${names[$i]}"
  ws="${PARALLEL_ROOT}/${target}"
  echo "--- waiting for ${target}"
  rc="$(docker_do wait "${runners[$i]}" 2>/dev/null || echo 125)"
  if [ "${rc}" = "0" ]; then
    echo "PASS ${target}"
    collect_firmware "${target}" "${ws}"
  else
    echo "FAIL ${target} (rc=${rc})"
    tail -30 "${logs[$i]}" 2>/dev/null | sed 's/^/    /'
    status=1
  fi
  statuses+=("${rc}")
  docker_do rm -f "${runners[$i]}" >/dev/null 2>&1 || true
done

echo
echo "summary:"
for i in "${!names[@]}"; do
  printf '  %-12s rc=%-3s %s\n' "${names[$i]}" "${statuses[$i]}" "${logs[$i]}"
done
echo "firmware: ${HOST_WORK_DIR}/openwrt_firmware/<target>/"
exit "${status}"
