#!/bin/bash
# Build several targets in parallel as plain host processes.
#
# local_compile.sh now routes every standard target into its own per-target
# workspace (${HOST_WORK_DIR}/.cache/targets/<target>/repo) with private
# user/current, .local_env, openwrt_firmware and openwrt_bin, while sharing only
# the read-mostly caches (.cache/kbuilder, .cache/dl_cache). Therefore no extra
# runner container (and no docker-in-docker) is needed: each local_compile.sh
# simply creates one openwrt-builder-<target> container as before.
#
# Usage:
#   bash scripts/local/build_parallel.sh                 # all targets in user/
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 -j 48
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --from-step 11
#   bash scripts/local/build_parallel.sh -t ax3000t --clean-workspaces
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --clean    # full clean rebuild
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --resume   # continue in the existing container
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --split   # tmux grid
#   bash scripts/local/build_parallel.sh -t ax6s,cr6609 --no-split
#
# Build modes:
#   (default)  keep the builder container and workspace state, restart the
#              pipeline at step 01 (fresh config, incremental compile)
#   --clean    delete the runner/builder containers, the per-target workspace
#              and the extracted SDK/IB trees, then rebuild from step 01
#              (downloaded SDK/IB/packages are kept)
#   --resume   keep everything and continue inside the existing builder
#              container; uses --from-step when given, otherwise step 09
#
# When run inside tmux/byobu-tmux, the script also opens a "build-parallel"
# window with one pane per target, so every log is visible at once:
#   1 target: 1x1                     4 targets: 2x2
#   2 targets: side by side            5 targets: 2x2 on top, 1 wide below
#   3 targets: 1 left + 2 stacked      6 targets: 3x2
#
# Logs: .cache/build-logs/<target>.log
# Firmware: openwrt_firmware/<target>/ (per-target directory)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CACHE_DIR="${HOST_WORK_DIR}/.cache"
WORKSPACE_ROOT="${CACHE_DIR}/targets"
LOG_DIR="${CACHE_DIR}/build-logs"

TARGETS=""
JOBS=""
FROM_STEP=""
PUSH=0
REMOVE_BEFORE=0
CLEAN_WORKSPACES=0
CLEAN_BUILD=0
RESUME=0
DRY_RUN=0
NO_LOGS=0
SPLIT_MODE="auto"

usage() {
  sed -n '2,38p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    -t|--targets) TARGETS="${2:?}"; shift 2 ;;
    -j|--jobs) JOBS="${2:?}"; shift 2 ;;
    -s|--from-step) FROM_STEP="${2:?}"; shift 2 ;;
    --cache-push) PUSH=1; shift ;;
    --remove-container-before) REMOVE_BEFORE=1; shift ;;
    --clean-workspaces) CLEAN_WORKSPACES=1; shift ;;
    --clean|--clean-build) CLEAN_BUILD=1; shift ;;
    --resume|--continue) RESUME=1; shift ;;
    --no-logs) NO_LOGS=1; shift ;;
    --split) SPLIT_MODE=1; shift ;;
    --no-split) SPLIT_MODE=0; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "${CLEAN_BUILD}" = "1" ] && [ "${RESUME}" = "1" ]; then
  echo "--clean and --resume are mutually exclusive" >&2
  exit 2
fi
if [ "${RESUME}" = "1" ] && [ "${REMOVE_BEFORE}" = "1" ]; then
  echo "--resume cannot be combined with --remove-container-before" >&2
  exit 2
fi
[ "${CLEAN_WORKSPACES}" = "1" ] && CLEAN_BUILD=1
if [ "${CLEAN_BUILD}" = "1" ] && [ -n "${FROM_STEP}" ]; then
  echo "note: --clean always starts from step 01; ignoring --from-step ${FROM_STEP}" >&2
  FROM_STEP=""
fi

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

# OpenWrt's download.pl does not lock .dl/.hash files, so targets built in
# parallel must not share one writable download directory. A single target
# may still reuse the cross-target download cache.
SHARED_DOWNLOAD="${KBUILDER_SHARED_DOWNLOAD:-$([ ${#target_list[@]} -gt 1 ] && echo 0 || echo 1)}"

mkdir -p "${LOG_DIR}" "${WORKSPACE_ROOT}"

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
echo "mode    : direct host processes, per-target workspaces under ${WORKSPACE_ROOT}"

mkdir -p "${HOST_WORK_DIR}/openwrt_firmware"

cleanup() {
  local p
  for p in "${pids[@]:-}"; do
    [ -n "${p}" ] && kill "${p}" 2>/dev/null || true
  done
}
trap cleanup EXIT INT TERM

declare -a names=() statuses=() logs=() pids=()

remove_path() {
  local path="$1"
  [ -e "${path}" ] || [ -L "${path}" ] || return 0
  rm -rf "${path}" 2>/dev/null && return 0
  sudo -n rm -rf "${path}" 2>/dev/null || {
    echo "warning: could not remove ${path}" >&2
    return 1
  }
}

builder_container() { echo "openwrt-builder-$1"; }

builder_running() {
  local name
  name="$(builder_container "$1")"
  docker_do inspect -f '{{.State.Running}}' "${name}" 2>/dev/null | grep -qx true
}

# --clean: remove the target's builder container, per-target workspace and the
# extracted SDK/IB trees; download tarballs and shared caches are kept.
clean_target_state() {
  local target="$1" ws="$2" kdir
  docker_do rm -f "$(builder_container "${target}")" >/dev/null 2>&1 || true
  remove_path "${ws}" || true
  kdir="${CACHE_DIR}/kbuilder/${target}"
  remove_path "${kdir}/sdk" || true
  remove_path "${kdir}/ib" || true
  echo "clean   : removed builder container, workspace and extracted SDK/IB for ${target}"
}

# Start one local_compile.sh as a host process. The per-target workspace is
# created automatically by local_compile.sh itself.
start_runner() {
  local target="$1" log="$2" step="${3:-}"
  local -a cmd=(bash "${HOST_WORK_DIR}/scripts/local/local_compile.sh" -t "${target}")
  [ -n "${step}" ] && cmd+=(--from-step "${step}")
  [ "${REMOVE_BEFORE}" = "1" ] && cmd+=(--remove-container-before)
  (
    cd "${HOST_WORK_DIR}"
    export COMPILE_THREADS="${JOBS_PER}"
    export SDK_PKG_CACHE_PUSH="${PUSH}"
    export KBUILDER_SHARED_DOWNLOAD="${SHARED_DOWNLOAD}"
    [ -n "${SDK_PKG_CACHE:-}" ] && export SDK_PKG_CACHE
    exec "${cmd[@]}"
  ) >"${log}" 2>&1 &
  last_pid=$!
}

# ---------------------------------------------------------------------------
# Optional tmux/byobu split view: one pane per target.
# Layout: 1=1x1, 2=side by side, 3=left big + right stacked, 4=2x2,
#         5=2x2 above + 1 wide below, 6=3x2.
# ---------------------------------------------------------------------------
tmux_available() {
  [ -n "${TMUX:-}" ] || return 1
  command -v tmux >/dev/null 2>&1 || return 1
  tmux display-message -p '#{session_id}' >/dev/null 2>&1
}

split_enabled() {
  [ "${NO_LOGS}" = "1" ] && return 1
  case "${SPLIT_MODE}" in
    0) return 1 ;;
    *) tmux_available ;;
  esac
}

tmux_run() { command tmux "$@"; }

# Session of the pane that started this script (needed because tmux commands
# issued from a non-attached/detached session have no "current session").
tmux_session_id() {
  if [ -n "${TMUX_PANE:-}" ]; then
    tmux_run display-message -p -t "${TMUX_PANE}" '#{session_id}' 2>/dev/null && return 0
  fi
  tmux_run display-message -p '#{session_id}' 2>/dev/null
}

# One pane: wait for the target log, then follow it forever.
pane_command() {
  local log="$1" inner
  inner="while [ ! -f $(printf '%q' "${log}") ]; do sleep 0.2; done; exec tail -n +1 -F $(printf '%q' "${log}")"
  printf 'bash -lc %q' "${inner}"
}

tmux_new_window() {
  local sess old
  sess="$(tmux_session_id)" || return 1
  while IFS= read -r old; do
    [ -n "${old}" ] && tmux_run kill-window -t "${old}" 2>/dev/null || true
  done < <(tmux_run list-windows -t "${sess}" -F '#{window_id} #{window_name}' 2>/dev/null \
             | awk '$2 == "build-parallel" { print $1 }')
  tmux_run new-window -t "${sess}" -d -P -F '#{window_id}' -n "build-parallel" -c "${HOST_WORK_DIR}" "$1"
}

# Keep byobu/tmux from renaming the window after the running command (tail),
# which makes the window lose its "build-parallel" title.
tmux_keep_window_title() {
  local win="$1"
  tmux_run set-option -w -t "${win}" automatic-rename off >/dev/null 2>&1 || true
  tmux_run set-option -w -t "${win}" allow-rename off >/dev/null 2>&1 || true
  tmux_run rename-window -t "${win}" "build-parallel" >/dev/null 2>&1 || true
}

tmux_split() {  # first arg = pane to split, remaining args = split-window args
  local target="$1"; shift
  tmux_run split-window -d -P -F '#{pane_id}' -t "${target}" -c "${HOST_WORK_DIR}" "$@"
}

tmux_title() {  # first arg = pane id, second arg = target name
  tmux_run select-pane -t "$1" -T "$2" >/dev/null 2>&1 || true
}

maybe_show_tmux() {
  local -a names=("$@")
  local win n i layout bottom right bl br pane0 p c1 c2
  n=${#names[@]}
  [ "${n}" -ge 1 ] || return 0

  win="$(tmux_new_window "$(pane_command "${logs[0]}")")" || {
    echo "warning: tmux new-window failed; continuing in this pane" >&2
    return 1
  }
  tmux_keep_window_title "${win}"
  tmux_run set-option -w -t "${win}" pane-border-status top >/dev/null 2>&1 || true
  tmux_run set-option -w -t "${win}" pane-border-format ' #{pane_title} ' >/dev/null 2>&1 || true
  pane0="$(tmux_run list-panes -t "${win}" -F '#{pane_id}' 2>/dev/null | head -n1)"
  [ -n "${pane0}" ] || {
    echo "warning: tmux pane lookup failed; continuing in this pane" >&2
    return 1
  }
  # Label each pane as it is created. Selecting titles after the layout is
  # unreliable: select-layout may reorder the panes and titles then land on the
  # wrong target (e.g. the ax6s pane showing the x64 log).
  tmux_title "${pane0}" "${names[0]}"

  if [ "${n}" -eq 5 ]; then
    bottom="$(tmux_split "${pane0}" -v -l 25% "$(pane_command "${logs[4]}")")"
    right="$(tmux_split "${pane0}" -h "$(pane_command "${logs[1]}")")"
    bl="$(tmux_split "${pane0}" -v "$(pane_command "${logs[2]}")")"
    br="$(tmux_split "${right}" -v "$(pane_command "${logs[3]}")")"
    tmux_title "${right}" "${names[1]}"
    tmux_title "${bl}" "${names[2]}"
    tmux_title "${br}" "${names[3]}"
    tmux_title "${bottom}" "${names[4]}"
  elif [ "${n}" -eq 6 ]; then
    # Three equal columns (top row), then split each column into two rows.
    local -a cols=()
    c2="$(tmux_split "${pane0}" -h "$(pane_command "${logs[2]}")")"
    c1="$(tmux_split "${pane0}" -h "$(pane_command "${logs[1]}")")"
    cols=("${pane0}" "${c1}" "${c2}")
    tmux_title "${c1}" "${names[1]}"
    tmux_title "${c2}" "${names[2]}"
    tmux_run select-layout -t "${win}" even-horizontal >/dev/null 2>&1 || true
    for i in 0 1 2; do
      p="$(tmux_split "${cols[$i]}" -v -l 50% "$(pane_command "${logs[$((i + 3))]}")")"
      tmux_title "${p}" "${names[$((i + 3))]}"
    done
  else
    for ((i = 1; i < n; i++)); do
      p="$(tmux_split "${win}" "$(pane_command "${logs[$i]}")")" || continue
      tmux_title "${p}" "${names[$i]}"
    done
    case "${n}" in
      2) layout="even-horizontal" ;;
      3) layout="main-vertical" ;;
      *) layout="tiled" ;;
    esac
    tmux_run select-layout -t "${win}" "${layout}" >/dev/null 2>&1 || true
    if [ "${n}" -eq 3 ]; then
      tmux_run resize-pane -t "${pane0}" -x 50% >/dev/null 2>&1 || true
    fi
  fi

  tmux_run select-window -t "${win}" >/dev/null 2>&1 || true
  echo "tmux    : window 'build-parallel' shows ${n} target(s); close it with: tmux kill-window -t build-parallel"
}

for target in "${target_list[@]}"; do
  if [ ! -d "${HOST_WORK_DIR}/user/${target}" ]; then
    echo "skip unknown target: ${target}" >&2
    continue
  fi
  ws="${WORKSPACE_ROOT}/${target}"
  log="${LOG_DIR}/${target}.log"
  echo "=== ${target} -> ${log}"
  step="${FROM_STEP}"
  resumable=0
  if [ "${CLEAN_BUILD}" = "1" ]; then
    step="01"
  elif [ "${RESUME}" = "1" ]; then
    if [ -f "${ws}/repo/.local_env/_persistent_vars.sh" ] && builder_running "${target}"; then
      [ -z "${step}" ] && step="09"
      resumable=1
      echo "resume  : continuing in existing $(builder_container "${target}") from step ${step}"
    else
      echo "warning: no resumable builder state for ${target}; starting from step 01" >&2
      step="01"
    fi
  fi
  if [ "${DRY_RUN}" = "1" ]; then
    echo "    (dry run) mode $([ "${CLEAN_BUILD}" = 1 ] && echo clean || { [ "${RESUME}" = 1 ] && echo resume || echo normal; }) step ${step:-01} workspace ${ws}"
    echo "    (dry run) host process runs: bash scripts/local/local_compile.sh -t ${target} ${step:+--from-step ${step}}"
    continue
  fi
  if [ "${CLEAN_BUILD}" = "1" ]; then
    clean_target_state "${target}" "${ws}"
  fi
  last_pid=""
  start_runner "${target}" "${log}" "${step}"
  [ -n "${last_pid}" ] || { echo "failed to start ${target}" >&2; continue; }
  names+=("${target}")
  pids+=("${last_pid}")
  logs+=("${log}")
done

[ "${DRY_RUN}" = "1" ] && exit 0
[ ${#names[@]} -gt 0 ] || { echo "no build started" >&2; exit 2; }

if split_enabled; then
  maybe_show_tmux "${names[@]}" || true
elif [ "${SPLIT_MODE}" = "1" ]; then
  echo "warning: --split requested, but no tmux session was detected" >&2
elif [ "${SPLIT_MODE}" = "auto" ] && [ -n "${STY:-}" ] && [ -z "${TMUX:-}" ]; then
  echo "note: byobu-screen detected; the split view needs the tmux backend (byobu-tmux)" >&2
fi

status=0
for i in "${!names[@]}"; do
  target="${names[$i]}"
  echo "--- waiting for ${target}"
  rc=0
  wait "${pids[$i]}" || rc=$?
  echo "=== ${target} finished rc=${rc} ===" >> "${logs[$i]}" 2>/dev/null || true
  if [ "${rc}" = "0" ]; then
    echo "PASS ${target}"
  else
    echo "FAIL ${target} (rc=${rc})"
    tail -30 "${logs[$i]}" 2>/dev/null | sed 's/^/    /'
    status=1
  fi
  statuses+=("${rc}")
done
pids=()

echo
echo "summary:"
for i in "${!names[@]}"; do
  printf '  %-12s rc=%-3s %s\n' "${names[$i]}" "${statuses[$i]}" "${logs[$i]}"
done
echo "firmware: ${HOST_WORK_DIR}/openwrt_firmware/<target>/"
exit "${status}"
