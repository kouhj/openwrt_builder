#!/bin/bash
# Safely prune old local build outputs and caches.
#
# Usage: bash scripts/local/local_cleanup.sh [options]
#   -n, --dry-run            only print what would be removed
#       --yes                actually delete (without it nothing is removed)
#       --all                enable every pruning category
#       --firmware           prune old versioned firmware copies
#       --downloads          prune old shared download versions
#       --logs               prune old build logs
#       --workspaces         remove stale per-target workspaces / legacy runner dir
#       --extracted          prune old extracted SDK/IB trees (keep newest per target)
#       --pkg-cache          remove unused package-cache scratch/test repositories
#       --keep-firmware N    number of firmware versions to keep (default 3)
#       --keep-downloads N   number of _download/<version> dirs to keep (default 2)
#       --keep-logs-days N   delete build logs older than N days (default 30)
#       --keep-workspace-days N  remove workspaces idle for N days (default 14)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CACHE="${ROOT}/.cache"
LOG_DIR="${CACHE}/build-logs"

DRY=0
YES=0
DO_FW=0 DO_DL=0 DO_LOGS=0 DO_WS=0 DO_EXT=0 DO_PKG=0 ANY=0
KEEP_FW=3
KEEP_DL=2
KEEP_LOG_DAYS=30
KEEP_WS_DAYS=14

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY=1; shift ;;
    --yes) YES=1; shift ;;
    --all) DO_FW=1 DO_DL=1 DO_LOGS=1 DO_WS=1 DO_EXT=1 DO_PKG=1 ANY=1; shift ;;
    --firmware) DO_FW=1 ANY=1; shift ;;
    --downloads) DO_DL=1 ANY=1; shift ;;
    --logs) DO_LOGS=1 ANY=1; shift ;;
    --workspaces) DO_WS=1 ANY=1; shift ;;
    --extracted) DO_EXT=1 ANY=1; shift ;;
    --pkg-cache) DO_PKG=1 ANY=1; shift ;;
    --keep-firmware) KEEP_FW="${2:?}"; shift 2 ;;
    --keep-downloads) KEEP_DL="${2:?}"; shift 2 ;;
    --keep-logs-days) KEEP_LOG_DAYS="${2:?}"; shift 2 ;;
    --keep-workspace-days) KEEP_WS_DAYS="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ "${ANY}" = "0" ]; then
  echo "Nothing selected. Use --all or one of --firmware --downloads --logs --workspaces --extracted --pkg-cache." >&2
  exit 2
fi
if [ "${DRY}" = "0" ] && [ "${YES}" = "0" ]; then
  echo "Refusing to delete without --yes (use --dry-run to preview)." >&2
  exit 2
fi

removed_bytes=0
remove_item() {
  local path="$1" desc="${2:-}"
  [ -e "${path}" ] || [ -L "${path}" ] || return 0
  local sz=0
  sz="$(du -sk "${path}" 2>/dev/null | awk '{print $1}')"
  [ -n "${sz}" ] || sz=0
  echo "remove ${path} (${sz} KiB) ${desc}"
  if [ "${DRY}" = "1" ]; then
    removed_bytes=$((removed_bytes + sz))
    return 0
  fi
  if ! rm -rf -- "${path}" 2>/dev/null; then
    sudo -n rm -rf -- "${path}" 2>/dev/null || echo "warning: could not remove ${path}" >&2
  fi
  removed_bytes=$((removed_bytes + sz))
}

# 1. Old firmware versions: keep the newest N version directories per target.
if [ "${DO_FW}" = "1" ]; then
  for vroot in "${ROOT}"/openwrt_firmware/*/versions; do
    [ -d "${vroot}" ] || continue
    mapfile -t vers < <(find "${vroot}" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | cut -d' ' -f2-)
    for ((i = KEEP_FW; i < ${#vers[@]}; i++)); do
      remove_item "${vers[$i]}" "(old firmware version)"
    done
  done
fi

# 2. Old shared download versions (kbuilder/_download/<version>).
if [ "${DO_DL}" = "1" ]; then
  droot="${CACHE}/kbuilder/_download"
  if [ -d "${droot}" ]; then
    mapfile -t dvers < <(find "${droot}" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | cut -d' ' -f2-)
    for ((i = KEEP_DL; i < ${#dvers[@]}; i++)); do
      remove_item "${dvers[$i]}" "(old download version)"
    done
  fi
fi

# 3. Old build logs.
if [ "${DO_LOGS}" = "1" ]; then
  if [ -d "${LOG_DIR}" ]; then
    while IFS= read -r f; do
      [ -n "${f}" ] && remove_item "${f}" "(old build log)"
    done < <(find "${LOG_DIR}" -maxdepth 1 -type f -name '*.log*' -mtime +"${KEEP_LOG_DAYS}" -print 2>/dev/null)
  fi
fi

# 4. Legacy runner workspaces and stale per-target workspaces.
if [ "${DO_WS}" = "1" ]; then
  remove_item "${CACHE}/parallel" "(legacy runner workspaces)"
  troot="${CACHE}/targets"
  if [ -d "${troot}" ]; then
    for ws in "${troot}"/*; do
      [ -d "${ws}" ] || continue
      target="$(basename "${ws}")"
      if docker container inspect "openwrt-builder-${target}" >/dev/null 2>&1; then
        running="$(docker inspect -f '{{.State.Running}}' "openwrt-builder-${target}" 2>/dev/null || echo false)"
        [ "${running}" = "true" ] && continue
      elif sudo -n docker container inspect "openwrt-builder-${target}" >/dev/null 2>&1; then
        running="$(sudo -n docker inspect -f '{{.State.Running}}' "openwrt-builder-${target}" 2>/dev/null || echo false)"
        [ "${running}" = "true" ] && continue
      fi
      if [ -n "$(find "${ws}" -maxdepth 2 -mtime -"${KEEP_WS_DAYS}" -print -quit 2>/dev/null)" ]; then
        continue
      fi
      remove_item "${ws}" "(idle workspace for ${target})"
    done
  fi
fi

# 5. Extracted SDK/IB trees: keep only the newest extraction (and matching
#    tarball) per target; older ones can be regenerated from downloads.
if [ "${DO_EXT}" = "1" ]; then
  for kdir in "${CACHE}"/kbuilder/*/; do
    [ -d "${kdir}" ] || continue
    case "$(basename "${kdir}")" in _*|pkg_cache*) continue ;; esac
    for kind in sdk ib; do
      droot="${kdir}${kind}"
      [ -d "${droot}" ] || continue
      mapfile -t ds < <(find "${droot}" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | cut -d' ' -f2-)
      for ((i = 1; i < ${#ds[@]}; i++)); do
        remove_item "${ds[$i]}" "(old extracted ${kind})"
      done
    done
  done
fi

# 6. Unused package-cache scratch repositories.
if [ "${DO_PKG}" = "1" ]; then
  remove_item "${CACHE}/kbuilder/pkg_cache_test" "(package-cache scratch)"
  remove_item "${CACHE}/kbuilder/pkg_cache_real" "(package-cache scratch)"
fi

if [ "${DRY}" = "1" ]; then
  printf 'dry-run: would free about %d MiB\n' "$((removed_bytes / 1024))"
else
  printf 'cleanup finished: freed about %d MiB\n' "$((removed_bytes / 1024))"
fi
