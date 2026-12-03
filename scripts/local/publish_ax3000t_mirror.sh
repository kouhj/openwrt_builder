#!/bin/bash
# Publish the locally built AX3000T (RD03v2) SDK/ImageBuilder release tree to a
# downloads.openwrt.org-compatible directory that can be served by an ordinary
# HTTP server.
#
# Layout created:
#   <MIRROR_ROOT>/ax3000t/releases/<RELEASE>/targets/qualcommax/ipq50xx/
#       openwrt-imagebuilder-*.tar.zst
#       openwrt-sdk-*.tar.zst                (when available)
#       openwrt-qualcommax-ipq50xx.manifest
#       config.buildinfo feeds.buildinfo version.buildinfo profiles.json
#       openwrt-*.ubi / openwrt-*.itb / openwrt-*-squashfs-*.bin
#       packages/                            (target/device packages + packages.adb)
#       sha256sums
#   <MIRROR_ROOT>/ax3000t/releases/<RELEASE>/packages/aarch64_cortex-a53/<feed>/
#       packages.adb + *.apk
#
# Usage:
#   scripts/local/publish_ax3000t_mirror.sh [-r /path/to/mirror/root] [-s /path/to/openwrt-v2]
#
# -r MIRROR_ROOT  defaults to /mnt/vfs/openwrt
# -s SRC_TREE     defaults to <repo>/.cache/rd03v2/port/openwrt-v2
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

MIRROR_ROOT="/mnt/vfs/openwrt"
SRC_TREE="${REPO_ROOT}/.cache/rd03v2/port/openwrt-v2"

while getopts "r:s:h" opt; do
  case "$opt" in
    r) MIRROR_ROOT="$OPTARG" ;;
    s) SRC_TREE="$OPTARG" ;;
    h) sed -n '2,30p' "$0"; exit 0 ;;
    *) exit 1 ;;
  esac
done

TARGET_BOARD="qualcommax"
TARGET_SUBTARGET="ipq50xx"
TARGET_ARCH="aarch64_cortex-a53"

log() { echo "[publish-ax3000t] $*"; }
die() { echo "[publish-ax3000t] ERROR: $*" >&2; exit 1; }

[ -d "${SRC_TREE}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}" ] \
  || die "missing ${SRC_TREE}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"

RELEASE="${MIRROR_RELEASE:-}"
if [ -z "${RELEASE}" ]; then
  version_file="${SRC_TREE}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}/version.buildinfo"
  # version.buildinfo contains e.g.: r0-6578bcd
  [ -f "${version_file}" ] || die "missing ${version_file}"
  RELEASE="$(tr -d '\r\n' < "${version_file}")"
fi
[ -n "${RELEASE}" ] || die "could not determine release name"

REL_DIR="${MIRROR_ROOT}/ax3000t/releases/${RELEASE}"
TARGET_DIR="${REL_DIR}/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
PKG_DIR="${REL_DIR}/packages/${TARGET_ARCH}"
SRC_TARGET_DIR="${SRC_TREE}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
SRC_PKG_DIR="${SRC_TREE}/bin/packages/${TARGET_ARCH}"

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  SUDO="sudo -n"
fi

log "release:  ${RELEASE}"
log "source:   ${SRC_TREE}"
log "mirror:   ${MIRROR_ROOT}"

${SUDO} mkdir -p "${TARGET_DIR}" "${PKG_DIR}"
${SUDO} rm -rf "${TARGET_DIR:?}"/* "${PKG_DIR:?}"/*

# ---- target directory (SDK/IB tarballs, metadata, images) ------------------
copy_if_exists() {
  local base="$1"
  if [ -e "${SRC_TARGET_DIR}/${base}" ]; then
    log "  target/${base}"
    ${SUDO} cp -a "${SRC_TARGET_DIR}/${base}" "${TARGET_DIR}/"
  fi
}

for f in "${SRC_TARGET_DIR}"/*; do
  [ -f "$f" ] || continue
  base="$(basename "$f")"
  case "$base" in
    sha256sums) continue ;;
    *.manifest|*.buildinfo|profiles.json) copy_if_exists "$base" ;;
    openwrt-imagebuilder-*.tar.*|openwrt-sdk-*.tar.*) copy_if_exists "$base" ;;
    openwrt-*.ubi|openwrt-*.itb|openwrt-*.bin|openwrt-*.img|openwrt-*.tar.gz) copy_if_exists "$base" ;;
  esac
done

# profiles.json is useful for consumers/tools, keep it as well.
copy_if_exists profiles.json

# Device/target packages produced with the images.
if [ -d "${SRC_TARGET_DIR}/packages" ]; then
  log "  target/packages/"
  ${SUDO} cp -a "${SRC_TARGET_DIR}/packages/." "${TARGET_DIR}/packages/"
fi

# ---- architecture package feeds --------------------------------------------
if [ -d "${SRC_PKG_DIR}" ]; then
  for feed_dir in "${SRC_PKG_DIR}"/*; do
    [ -d "${feed_dir}" ] || continue
    feed="$(basename "$feed_dir")"
    # apk refuses feeds without an index; skip empty/unsupported feeds.
    if [ ! -f "${feed_dir}/packages.adb" ]; then
      log "  skip feed ${feed} (no packages.adb)"
      continue
    fi
    log "  packages/${TARGET_ARCH}/${feed}"
    ${SUDO} mkdir -p "${PKG_DIR}/${feed}"
    ${SUDO} cp -a "${feed_dir}/." "${PKG_DIR}/${feed}/"
  done
else
  log "warning: ${SRC_PKG_DIR} not found; no architecture packages published"
fi

# ---- checksums (sha256sums must sit next to the files in the target dir) ---
log "generating sha256sums"
${SUDO} bash -c "cd '${TARGET_DIR}' && find . -maxdepth 1 -type f ! -name sha256sums -printf '%f\n' | LC_ALL=C sort | xargs -r sha256sum > sha256sums"
${SUDO} bash -c "cd '${TARGET_DIR}' && [ -s sha256sums ]"

# Make everything readable by the HTTP server (run as the invoking user when
# possible, otherwise world-readable).
${SUDO} chmod -R a+rX "${REL_DIR}"
if [ "$(id -u)" -ne 0 ]; then
  ${SUDO} chown -R "$(id -u):$(id -g)" "${REL_DIR}"
fi

log "published files:"
${SUDO} bash -c "cd '${TARGET_DIR}' && ls -lh | sed 's/^/  /'"
log "package feeds:"
${SUDO} bash -c "cd '${PKG_DIR}' && du -sh * 2>/dev/null | sed 's/^/  /'"
log "done: file://${REL_DIR}/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
