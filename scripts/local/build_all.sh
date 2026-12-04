#!/bin/bash
# Build several targets in parallel.
#
# Each target runs its normal local_compile.sh pipeline in its own container, so
# the builds are independent.  CPU is split between the targets; the default is
# to give every target nproc/targets (at most 32) make jobs.
#
# Usage:
#   bash scripts/local/build_all.sh                       # all targets in user/
#   bash scripts/local/build_all.sh -t ax6s,cr6609        # a subset
#   bash scripts/local/build_all.sh -t ax6s -j 48         # more jobs for one target
#   bash scripts/local/build_all.sh --from-step 11        # incremental rebuild
#   bash scripts/local/build_all.sh --cache-push          # push SDK package cache
#
# Logs: .cache/build-logs/<target>.log  (stdout+stderr of that target)
# The exit status is non-zero when at least one target failed.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

TARGETS=""
JOBS=""
FROM_STEP=""
PUSH=0
DRY_RUN=0
PARALLEL=0
LOG_DIR="${HOST_WORK_DIR}/.cache/build-logs"

usage() {
  sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    -t|--targets) TARGETS="${2:?}"; shift 2 ;;
    -j|--jobs) JOBS="${2:?}"; shift 2 ;;
    -s|--from-step) FROM_STEP="${2:?}"; shift 2 ;;
    --cache-push) PUSH=1; shift ;;
    --parallel) PARALLEL=1; shift ;;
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
if [ -z "${JOBS}" ]; then
  JOBS=$(( NPROC / ${#target_list[@]} ))
  [ "${JOBS}" -lt 8 ] && JOBS=8
  [ "${JOBS}" -gt 32 ] && JOBS=32
fi

mkdir -p "${LOG_DIR}"

echo "targets : ${target_list[*]}"
if [ "${PARALLEL}" = "1" ]; then
  echo "jobs    : ${JOBS} per target ($((${#target_list[@]} * JOBS)) make jobs total, ${NPROC} cores)"
  echo "NOTE    : parallel mode delegates to build_parallel.sh, which runs each"
  echo "          target in its own runner container with isolated user/, .local_env"
  echo "          and openwrt_firmware; firmware lands in openwrt_firmware/<target>/."
else
  echo "jobs    : ${JOBS} per target, run one target after another"
fi
echo "logs    : ${LOG_DIR}/"
[ -n "${FROM_STEP}" ] && echo "from    : step ${FROM_STEP}"

declare -a pids=() names=() logs=()
status=0
for target in "${target_list[@]}"; do
  if [ ! -d "${HOST_WORK_DIR}/user/${target}" ]; then
    echo "skip unknown target: ${target}" >&2
    continue
  fi
  log="${LOG_DIR}/${target}.log"
  echo "=== ${target} -> ${log}"
  if [ "${DRY_RUN}" = "1" ]; then
    echo "    (dry run) COMPILE_THREADS=${JOBS} bash scripts/local/local_compile.sh -t ${target} ${FROM_STEP:+--from-step ${FROM_STEP}}"
    continue
  fi
  args=(-t "${target}")
  [ -n "${FROM_STEP}" ] && args+=(--from-step "${FROM_STEP}")
  if [ "${PARALLEL}" != "1" ]; then
    # Sequential: the repository keeps per-run state in user/current and
    # .local_env, so two targets must not run at the same time.
    if ( cd "${HOST_WORK_DIR}" && COMPILE_THREADS="${JOBS}" SDK_PKG_CACHE_PUSH="${PUSH}" \
         bash scripts/local/local_compile.sh "${args[@]}" > "${log}" 2>&1 ); then
      echo "PASS ${target}"
    else
      rc=$?
      echo "FAIL ${target} (rc=${rc}) — tail of ${log}:"
      tail -25 "${log}" | sed 's/^/    /'
      status=1
    fi
    continue
  fi
  echo "    parallel mode: handing this target to build_parallel.sh"
done

if [ "${PARALLEL}" = "1" ]; then
  pargs=(-t "${TARGETS}" -j "${JOBS}")
  [ -n "${FROM_STEP}" ] && pargs+=(--from-step "${FROM_STEP}")
  [ "${PUSH}" = "1" ] && pargs+=(--cache-push)
  [ "${DRY_RUN}" = "1" ] && pargs+=(-n)
  exec bash "${SCRIPT_DIR}/build_parallel.sh" "${pargs[@]}"
fi

[ "${DRY_RUN}" = "1" ] && exit 0
[ ${#pids[@]} -gt 0 ] || { echo "nothing to build" >&2; exit 2; }

status=0
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then
    echo "PASS ${names[$i]}"
  else
    rc=$?
    status=1
    echo "FAIL ${names[$i]} (rc=${rc}) — tail of ${logs[$i]}:"
    tail -25 "${logs[$i]}" | sed 's/^/    /'
  fi
done

echo
echo "summary:"
for i in "${!names[@]}"; do
  printf '  %-12s %s\n' "${names[$i]}" "${logs[$i]}"
done
exit "${status}"
