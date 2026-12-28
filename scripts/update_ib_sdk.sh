#!/bin/bash

#========================================================================================
# https://github.com/kouhj/openwrt_builder
# Description: Automatic Build of Custom OpenWRT Images with Official ImageBuilder & SDK
# Lisence: MIT
# Author: kouhj
#========================================================================================

set -eo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/builder.sh
source "${SCRIPT_DIR}/lib/builder.sh"

if [ -z "${OPENWRT_COMPILE_DIR}" ] || [ -z "${OPENWRT_CUR_DIR}" ] || [ -z "${OPENWRT_SOURCE_DIR}" ]; then
  echo "::error::'OPENWRT_COMPILE_DIR', 'OPENWRT_CUR_DIR' or 'OPENWRT_SOURCE_DIR' is empty" >&2
  exit 1
fi

if [ -z "${OPENWRT_DOWNLOAD_SITE_URL}" ]; then
  echo "::error::'OPENWRT_DOWNLOAD_SITE_URL' is empty" >&2
  exit 1
fi

if [ "x${TEST}" = "x1" ]; then
  exit 0
fi

set +e # This script intentionally handles some non-zero return codes.
BUILDER_ARCH_BASE_DIR="${BUILDER_WORK_DIR}/kbuilder/${BUILD_TARGET}"
CURRENT_IB_SDK_INFO_FILE="${BUILDER_ARCH_BASE_DIR}/cureent_ib_sdk.inf" # Info of IB/SDK
[ -f $CURRENT_IB_SDK_INFO_FILE ] && source $CURRENT_IB_SDK_INFO_FILE

KOUHJ_SRC_DIR="${BUILDER_WORK_DIR}/kouhj_src"
git config --global --add safe.directory $KOUHJ_SRC_DIR
KOUHJ_SRC_REVISION=$(cd $KOUHJ_SRC_DIR; git rev-parse HEAD)
[ "${CUR_KOUHJ_SRC_REVISION}" == "${KOUHJ_SRC_REVISION}" ]; KOUHJ_SRC_UPDATED=$?

MY_DOWNLOAD_DIR="${BUILDER_ARCH_BASE_DIR}/download"
mkdir -p "${OPENWRT_COMPILE_DIR}" || true
mkdir -p "${BUILDER_ARCH_BASE_DIR}"/{download,ib,sdk}
cd ${MY_DOWNLOAD_DIR}

REMOTE_FILES="${MY_DOWNLOAD_DIR}/list"
download_openwrt_file '/' ${REMOTE_FILES}
SNAPSHOT_LIST_STATUS=$?
if [ "$SNAPSHOT_LIST_STATUS" -eq 2 ]; then
  echo 'Failed to list OpenWRT download folder.'
  exit 1
fi

# Parse filenames from the remote listing as early as possible.
# Some branches may exit early, but downstream steps still require these vars.
OPENWRT_MF_FILE=$(sed -n -r '/manifest/ s/.*(openwrt.*.manifest).*/\1/p' $REMOTE_FILES)
# OpenWRT 24.10+ may publish .tar.zst instead of .tar.xz
OPENWRT_IB_FILE=$(sed -n -r '/openwrt-imagebuilder/ s/.*(openwrt.*.(xz|zst)).*/\1/p' $REMOTE_FILES)
OPENWRT_SDK_FILE=$(sed -n -r '/openwrt-sdk/ s/.*(openwrt.*.(xz|zst)).*/\1/p' $REMOTE_FILES)

if [ -n "${OPENWRT_IB_FILE}" ]; then
  OPENWRT_IB_DIR="${BUILDER_ARCH_BASE_DIR}/ib/${OPENWRT_IB_FILE%.tar.*}"
fi
if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  # ImageBuilder-only mode: keep a placeholder SDK directory so the scripts
  # which require OPENWRT_SDK_DIR still work, but never download or compile an
  # SDK. Packages are installed from the prebuilt package server instead.
  OPENWRT_SDK_DIR="${BUILDER_ARCH_BASE_DIR}/sdk/prebuilt"
  mkdir -p "${OPENWRT_SDK_DIR}"
elif [ -n "${OPENWRT_SDK_FILE}" ]; then
  OPENWRT_SDK_DIR="${BUILDER_ARCH_BASE_DIR}/sdk/${OPENWRT_SDK_FILE%.tar.*}"
fi

# Markers used by later steps to detect customize/config status.
OPENWRT_IB_DIR_CUSTOMIZED_FILE="${BUILDER_ARCH_BASE_DIR}/ib/.customized"
OPENWRT_SDK_DIR_CUSTOMIZED_FILE="${BUILDER_ARCH_BASE_DIR}/sdk/.customized"
OPENWRT_CUR_DIR_CUSTOMIZED_FILE="${OPENWRT_CUR_DIR}/.customized"
OPENWRT_IB_DIR_CONFIGURED_FILE="${BUILDER_ARCH_BASE_DIR}/ib/.configured"
OPENWRT_SDK_DIR_CONFIGURED_FILE="${BUILDER_ARCH_BASE_DIR}/sdk/.configured"
OPENWRT_CUR_DIR_CONFIGURED_FILE="${OPENWRT_CUR_DIR}/.configured"

persistent_env_set BUILDER_PROFILE_DIR BUILDER_ARCH_BASE_DIR MY_DOWNLOAD_DIR KOUHJ_SRC_DIR \
                OPENWRT_CUR_DIR_CUSTOMIZED_FILE OPENWRT_CUR_DIR_CONFIGURED_FILE \
                OPENWRT_IB_DIR_CUSTOMIZED_FILE OPENWRT_IB_DIR_CONFIGURED_FILE \
                OPENWRT_SDK_DIR_CUSTOMIZED_FILE OPENWRT_SDK_DIR_CONFIGURED_FILE

[ -z "${OPENWRT_MF_FILE}" ] || persistent_env_set OPENWRT_MF_FILE
[ -z "${OPENWRT_IB_DIR}" ] || persistent_env_set OPENWRT_IB_DIR
[ -z "${OPENWRT_SDK_DIR}" ] || persistent_env_set OPENWRT_SDK_DIR

##################################### DECISION MATRIX #######################################
## $SNAPSHOT_LIST_STATUS  $KOUHJ_SRC_UPDATED   |   TO DOWNLOAD SDK/IB    TO REBUILD SDK/IB
## --------------------------------------------+---------------------------------------------
##          1                     0            |           NO                  NO
##          1                     1            |           NO                  YES
##          0                    0/1           |           YES                 YES
## --------------------------------------------+---------------------------------------------
echo "----------------------------------------------------------------"
echo "Build decision matrix"
echo "SNAPSHOT_LIST_STATUS=$SNAPSHOT_LIST_STATUS KOUHJ_SRC_UPDATED=$KOUHJ_SRC_UPDATED"
echo "----------------------------------------------------------------"

# OpenWrt fetches package sources through the SDK's dl/ cache. When the SDK
# directory is reused (BUILD_NEEDED=no below) that cache must still be complete:
# a package that has to be rebuilt would otherwise try to download its source
# from the internet again. Seed it from the local download cache.
ensure_sdk_dl_cache() {
  [ "x${SDK_PREBUILT:-0}" = "x1" ] && return 0
  local f
  [ -n "${OPENWRT_SDK_DIR}" ] && [ -d "${OPENWRT_SDK_DIR}" ] || return 0
  mkdir -p "${OPENWRT_SDK_DIR}/dl"

  # On a fresh SDK the project's git-based source cache has to be fetched once.
  if [ ! -d "${OPENWRT_SDK_DIR}/dl/.git" ] && [ -z "$(ls -A "${OPENWRT_SDK_DIR}/dl" 2>/dev/null)" ]; then
    ( cd "${OPENWRT_SDK_DIR}" && git clone --depth 1 https://github.com/kouhj/dl_cache.git dl )
  fi

  [ -d "${MY_DOWNLOAD_DIR}/sdk" ] || return 0
  for f in "${MY_DOWNLOAD_DIR}/sdk/"*; do
    [ -f "${f}" ] || continue
    [ -e "${OPENWRT_SDK_DIR}/dl/$(basename "${f}")" ] || cp -a "${f}" "${OPENWRT_SDK_DIR}/dl/"
  done
}

BUILD_NEEDED='yes'
if [ "$SNAPSHOT_LIST_STATUS" -eq 1 ] && [ "$KOUHJ_SRC_UPDATED" -eq 0 ] \
   && [ -n "${OPENWRT_IB_DIR}" ] && [ -d "${OPENWRT_IB_DIR}" ] \
   && { [ "x${SDK_PREBUILT:-0}" = "x1" ] || { [ -n "${OPENWRT_SDK_DIR}" ] && [ -d "${OPENWRT_SDK_DIR}" ]; }; }; then
  # No remote file change and no private source change, and the extracted
  # trees are present: nothing to rebuild.
  BUILD_NEEDED='no'
  persistent_env_set BUILD_NEEDED
  ensure_sdk_dl_cache
  exit 0
fi
persistent_env_set BUILD_NEEDED


set -x
for file in sha256sums config.buildinfo feeds.buildinfo; do
  download_openwrt_file $file
done

# Maintain the current IB/SDK being used
# Remove the old IB/SDK extracted dir(s) and the tarball if the dir name changes
[ -n "$CUR_IB_DIR"  -a "$OPENWRT_IB_DIR"  != "$CUR_IB_DIR"  ] && rm -rf ${CUR_IB_DIR}*  ${BUILDER_ARCH_BASE_DIR}/ib/.c* || true
if [ "x${SDK_PREBUILT:-0}" != "x1" ] && [ -n "$CUR_SDK_DIR" ] && [ "$OPENWRT_SDK_DIR" != "$CUR_SDK_DIR" ]; then
  rm -rf ${CUR_SDK_DIR}* ${BUILDER_ARCH_BASE_DIR}/sdk/.c*
fi
# Delete files that may be stale
housekeep_local_downloads

# Download files, and extract the tarball when necessary
if download_openwrt_latest_file $OPENWRT_MF_FILE; then
  persistent_env_set OPENWRT_MF_FILE
fi

if download_openwrt_latest_file $OPENWRT_IB_FILE || [ ! -d "${OPENWRT_IB_DIR}" ]; then
  [ -f $OPENWRT_IB_DIR_CUSTOMIZED_FILE ] && rm -f $OPENWRT_IB_DIR_CUSTOMIZED_FILE
  [ -f $OPENWRT_IB_DIR_CONFIGURED_FILE ] && rm -f $OPENWRT_IB_DIR_CONFIGURED_FILE
  case "$OPENWRT_IB_FILE" in
    *.tar.xz) tar -C ${BUILDER_ARCH_BASE_DIR}/ib -Jxf ${MY_DOWNLOAD_DIR}/${OPENWRT_IB_FILE} ;;
    *.tar.zst) tar -C ${BUILDER_ARCH_BASE_DIR}/ib -I zstd -xf ${MY_DOWNLOAD_DIR}/${OPENWRT_IB_FILE} ;;
    *) echo "Unknown file type: $OPENWRT_IB_FILE"; exit 1 ;;
  esac
  persistent_env_set OPENWRT_IB_DIR OPENWRT_IB_DIR_CUSTOMIZED_FILE OPENWRT_IB_DIR_CONFIGURED_FILE
  repair_broken_buildbot_symlinks "${OPENWRT_IB_DIR}"
fi

if [ "x${SDK_PREBUILT:-0}" != "x1" ] && { download_openwrt_latest_file $OPENWRT_SDK_FILE || [ ! -d "${OPENWRT_SDK_DIR}" ]; }; then
  [ -f $OPENWRT_SDK_DIR_CUSTOMIZED_FILE ] && rm -f $OPENWRT_SDK_DIR_CUSTOMIZED_FILE
  [ -f $OPENWRT_SDK_DIR_CONFIGURED_FILE ] && rm -f $OPENWRT_SDK_DIR_CONFIGURED_FILE
  case "$OPENWRT_SDK_FILE" in
    *.tar.xz) tar -C ${BUILDER_ARCH_BASE_DIR}/sdk -Jxf ${MY_DOWNLOAD_DIR}/${OPENWRT_SDK_FILE} ;;
    *.tar.zst) tar -C ${BUILDER_ARCH_BASE_DIR}/sdk -I zstd -xf ${MY_DOWNLOAD_DIR}/${OPENWRT_SDK_FILE} ;;
    *) echo "Unknown file type: $OPENWRT_SDK_FILE"; exit 1 ;;
  esac
  persistent_env_set OPENWRT_SDK_DIR OPENWRT_SDK_DIR_CUSTOMIZED_FILE OPENWRT_SDK_DIR_CONFIGURED_FILE
  repair_broken_buildbot_symlinks "${OPENWRT_SDK_DIR}"
fi

patch_openwrt_download_lock "${OPENWRT_IB_DIR}" || true
[ "x${SDK_PREBUILT:-0}" = "x1" ] || patch_openwrt_download_lock "${OPENWRT_SDK_DIR}" || true

# Seed the SDK source cache (dl/) from the local download cache; the git-based
# dl_cache clone is only needed on a fresh SDK directory.
ensure_sdk_dl_cache

# Update current IB/SDK info
echo -e "CUR_IB_DIR='$OPENWRT_IB_DIR'\nCUR_SDK_DIR='$OPENWRT_SDK_DIR'\nCUR_KOUHJ_SRC_REVISION='$KOUHJ_SRC_REVISION'" >$CURRENT_IB_SDK_INFO_FILE

# Make a backup of the config file
cp -a ${OPENWRT_IB_DIR}/.config ${OPENWRT_IB_DIR}/.config.orig

# In ImageBuilder-only mode the SDK placeholder still needs a .config so the
# target variables (arch, target suffix, ...) can be derived from it.
if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  cp -a ${OPENWRT_IB_DIR}/.config.orig ${OPENWRT_SDK_DIR}/.config
fi


