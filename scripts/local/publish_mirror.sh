#!/bin/bash
# Publish a complete local OpenWrt build to a downloads.openwrt.org-compatible
# directory tree, so other builders can use it as PRE_BUILT_PACKAGES_SITE_URL.
#
# Layout created:
#   <MIRROR_ROOT>/<target>/releases/<RELEASE>/targets/<board>/<subtarget>/
#       openwrt-imagebuilder-*.tar.*, openwrt-sdk-*.tar.*, manifest,
#       config.buildinfo, feeds.buildinfo, images, packages/ (target packages)
#       sha256sums
#   <MIRROR_ROOT>/<target>/releases/<RELEASE>/packages/<arch>/<feed>/
#       packages.adb + *.apk
#
# Supported local build layouts:
#   * community tree (user/<target>/community-build.sh, e.g. ax3000t):
#       .cache/rd03v2/port/openwrt-v2/bin/...
#     or an explicit tree with -s /path/to/tree
#   * standard SDK/IB builds made by scripts/local/local_compile.sh:
#       .cache/kbuilder/<target>/download, sdk/openwrt-sdk-*/bin/...,
#       openwrt_firmware/<target>
#
# Usage:
#   scripts/local/publish_mirror.sh -t <target> [-r MIRROR_ROOT] [-s SRC_TREE]
#                                   [-R RELEASE] [-D DOWNLOAD_DIR] [-S SDK_DIR]
#                                   [-F FIRMWARE_DIR]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

MIRROR_ROOT="${OPENWRT_LOCAL_MIRROR_ROOT:-/mnt/vfs/openwrt}"
TARGET="ax3000t"
SRC_TREE=""
RELEASE="${MIRROR_RELEASE:-}"
DOWNLOAD_DIR=""
SDK_DIR=""
FIRMWARE_DIR=""

while getopts "t:r:s:R:D:S:F:h" opt; do
  case "$opt" in
    t) TARGET="$OPTARG" ;;
    r) MIRROR_ROOT="$OPTARG" ;;
    s) SRC_TREE="$OPTARG" ;;
    R) RELEASE="$OPTARG" ;;
    D) DOWNLOAD_DIR="$OPTARG" ;;
    S) SDK_DIR="$OPTARG" ;;
    F) FIRMWARE_DIR="$OPTARG" ;;
    h) sed -n '2,30p' "$0"; exit 0 ;;
    *) exit 1 ;;
  esac
done

log() { echo "[publish-${TARGET}] $*"; }
die() { echo "[publish-${TARGET}] ERROR: $*" >&2; exit 1; }

SETTINGS="${REPO_ROOT}/user/${TARGET}/settings.ini"
[ -f "${SETTINGS}" ] || die "missing ${SETTINGS}"
# settings.ini contains simple VAR="value" assignments.
eval "$(bash -c 'set -a; source "$1" >/dev/null 2>&1; printf "CFG_BOARD=%q\nCFG_SUBTARGET=%q\nCFG_ARCH=%q\nCFG_VERSION=%q\n" "$CONFIG_TARGET_BOARD" "$CONFIG_TARGET_SUBTARGET" "$CONFIG_TARGET_ARCH_PACKAGES" "$REPO_VERSION"' _ "${SETTINGS}")"
TARGET_BOARD="${CFG_BOARD:-}"
TARGET_SUBTARGET="${CFG_SUBTARGET:-}"
TARGET_ARCH="${CFG_ARCH:-}"
[ -n "${TARGET_BOARD}" ] && [ -n "${TARGET_SUBTARGET}" ] && [ -n "${TARGET_ARCH}" ] \
  || die "cannot read CONFIG_TARGET_BOARD/SUBTARGET/ARCH_PACKAGES from ${SETTINGS}"

COMMUNITY=0
if [ -n "${SRC_TREE}" ] || [ -f "${REPO_ROOT}/user/${TARGET}/community-build.sh" ]; then
  COMMUNITY=1
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; fi

if [ "${COMMUNITY}" = "1" ]; then
  SRC_TREE="${SRC_TREE:-${REPO_ROOT}/.cache/rd03v2/port/openwrt-v2}"
  SRC_TARGET_DIR="${SRC_TREE}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
  SRC_PKG_DIR="${SRC_TREE}/bin/packages/${TARGET_ARCH}"
  [ -d "${SRC_TARGET_DIR}" ] || die "missing ${SRC_TARGET_DIR}"
  if [ -z "${RELEASE}" ]; then
    [ -f "${SRC_TARGET_DIR}/version.buildinfo" ] || die "missing ${SRC_TARGET_DIR}/version.buildinfo"
    RELEASE="$(tr -d '\r\n' < "${SRC_TARGET_DIR}/version.buildinfo")"
  fi
  SRC_TARGET_PKGS="${SRC_TARGET_DIR}/packages"
else
  SDK_DIR="${SDK_DIR:-$(ls -d "${REPO_ROOT}/.cache/kbuilder/${TARGET}"/sdk/openwrt-sdk-* 2>/dev/null | head -1)}"
  DOWNLOAD_DIR="${DOWNLOAD_DIR:-${REPO_ROOT}/.cache/kbuilder/${TARGET}/download}"
  FIRMWARE_DIR="${FIRMWARE_DIR:-${REPO_ROOT}/openwrt_firmware/${TARGET}}"
  [ -d "${SDK_DIR}/bin/packages/${TARGET_ARCH}" ] || die "missing ${SDK_DIR}/bin/packages/${TARGET_ARCH} (set -S)"
  [ -d "${DOWNLOAD_DIR}" ] || die "missing ${DOWNLOAD_DIR} (set -D)"
  [ -d "${FIRMWARE_DIR}" ] || die "missing ${FIRMWARE_DIR} (set -F)"
  RELEASE="${RELEASE:-${CFG_VERSION:-}}"
  SRC_PKG_DIR="${SDK_DIR}/bin/packages/${TARGET_ARCH}"
  SRC_TARGET_PKGS="${SDK_DIR}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}/packages"
  SRC_TARGET_META="${DOWNLOAD_DIR}"
fi
[ -n "${RELEASE}" ] || die "could not determine release name"

REL_DIR="${MIRROR_ROOT}/${TARGET}/releases/${RELEASE}"
TARGET_DIR="${REL_DIR}/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
PKG_DIR="${REL_DIR}/packages/${TARGET_ARCH}"
APK_BIN=""
for candidate in "${REPO_ROOT}/.cache/rd03v2/port/openwrt-v2/staging_dir/host/bin/apk" \
                 "${SDK_DIR}/staging_dir/host/bin/apk"; do
  [ -x "${candidate}" ] && { APK_BIN="${candidate}"; break; }
done

log "release:  ${RELEASE}"
log "target:   ${TARGET_BOARD}/${TARGET_SUBTARGET} (${TARGET_ARCH})"
if [ "${COMMUNITY}" = "1" ]; then log "source:   ${SRC_TREE}"; else log "source:   ${SDK_DIR} + ${DOWNLOAD_DIR} + ${FIRMWARE_DIR}"; fi
log "mirror:   ${MIRROR_ROOT}"

${SUDO} mkdir -p "${TARGET_DIR}" "${PKG_DIR}"
${SUDO} rm -rf "${TARGET_DIR:?}"/* "${PKG_DIR:?}"/*

copy_if_exists() {
  local base="$1" dir="${2:-${SRC_TARGET_DIR}}"
  if [ -e "${dir}/${base}" ]; then
    log "  $(basename "${dir}")/${base}"
    ${SUDO} cp -a "${dir}/${base}" "${TARGET_DIR}/"
  fi
}

if [ "${COMMUNITY}" = "1" ]; then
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
else
  for f in "${SRC_TARGET_META}"/*; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$base" in
      *.manifest|*.buildinfo|profiles.json|openwrt-imagebuilder-*.tar.*|openwrt-sdk-*.tar.*) copy_if_exists "$base" "${SRC_TARGET_META}" ;;
    esac
  done
  for f in "${FIRMWARE_DIR}"/*; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$base" in
      sha256sums|*.manifest|profiles.json) continue ;;
      *.ubi|*.itb|*.bin|*.img.gz|*.tar.gz|*.bom.cdx.json) copy_if_exists "$base" "${FIRMWARE_DIR}" ;;
    esac
  done
  # Kernel/target-specific packages built by the SDK.
  if [ -d "${SRC_TARGET_PKGS}" ]; then
    ${SUDO} cp -a "${SRC_TARGET_PKGS}" "${TARGET_DIR}/packages"
  fi
fi

# Device/target packages.  Fill index gaps (packages present in arch feeds but
# missing from the target packages dir) so apk does not hit "unexpected end of
# file" / missing package errors.
if [ -d "${TARGET_DIR}/packages" ] && [ -f "${TARGET_DIR}/packages/packages.adb" ]; then
  if [ -n "${APK_BIN}" ]; then
    while read -r pkg_name; do
      [ -n "${pkg_name}" ] || continue
      ls "${TARGET_DIR}/packages/${pkg_name}-"[0-9]*.apk >/dev/null 2>&1 && continue
      src_apk="$(ls "${SRC_PKG_DIR}"/*/"${pkg_name}"-[0-9]*.apk 2>/dev/null | head -1)"
      if [ -n "${src_apk}" ]; then
        log "  target/packages/${pkg_name} (from arch feed)"
        ${SUDO} cp -p "${src_apk}" "${TARGET_DIR}/packages/"
      else
        log "  warning: target index references ${pkg_name} but no apk was found"
      fi
    done < <("${APK_BIN}" adbdump "${TARGET_DIR}/packages/packages.adb" 2>/dev/null | awk '/^  - name: /{print $3}')
  else
    log "warning: apk tool not found; cannot verify target package index"
  fi
else
  log "warning: target packages index not found"
fi

# ---- architecture package feeds --------------------------------------------
if [ -d "${SRC_PKG_DIR}" ]; then
  for feed_dir in "${SRC_PKG_DIR}"/*; do
    [ -d "${feed_dir}" ] || continue
    feed="$(basename "$feed_dir")"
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

log "generating sha256sums"
${SUDO} bash -c "cd '${TARGET_DIR}' && find . -maxdepth 1 -type f ! -name sha256sums -printf '%f\n' | LC_ALL=C sort | xargs -r sha256sum > sha256sums"
${SUDO} bash -c "cd '${TARGET_DIR}' && [ -s sha256sums ]"

${SUDO} chmod -R a+rX "${REL_DIR}"
if [ "$(id -u)" -ne 0 ]; then ${SUDO} chown -R "$(id -u):$(id -g)" "${REL_DIR}"; fi

log "published files:"
${SUDO} bash -c "cd '${TARGET_DIR}' && ls -lh | sed 's/^/  /'"
log "package feeds:"
${SUDO} bash -c "cd '${PKG_DIR}' && du -sh * 2>/dev/null | sed 's/^/  /'"
log "done: file://${REL_DIR}/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
