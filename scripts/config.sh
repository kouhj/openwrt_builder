#!/bin/bash

#=================================================
# https://github.com/tete1030/openwrt-fastbuild-actions
# Description: FAST building OpenWrt with Github Actions and Docker!
# Lisence: MIT
# Author: Texot
#=================================================

set -eo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/builder.sh
source "${SCRIPT_DIR}/lib/builder.sh"

if [ -z "${OPENWRT_COMPILE_DIR}" ] || [ -z "${OPENWRT_CUR_DIR}" ] || [ -z "${OPENWRT_SOURCE_DIR}" ]; then
  echo "::error::'OPENWRT_COMPILE_DIR', 'OPENWRT_CUR_DIR' or 'OPENWRT_SOURCE_DIR' is empty" >&2
  exit 1
fi

[ "x${TEST}" != "x1" ] || exit 0

if [ ! -f "${OPENWRT_CUR_DIR_CONFIGURED_FILE}" ]; then
  #cd "${OPENWRT_CUR_DIR}"
  #make defconfig
  #make oldconfig
  touch "${OPENWRT_CUR_DIR_CONFIGURED_FILE}"
fi

# Require the real generated .config as well: the marker can be stale after the
# cached SDK/IB directory was cleaned or re-extracted.
if [ ! -f "${OPENWRT_SDK_DIR_CONFIGURED_FILE}" ] || [ ! -f "${OPENWRT_SDK_DIR}/.config" ]; then
  generate_openwrt_sdk_config
  openwrt_sdk_install_ksoftethervpn
  openwrt_sdk_install_oaf
  touch "${OPENWRT_SDK_DIR_CONFIGURED_FILE}"
  # A regenerated configuration makes package/kernel/linux clean-build once.
  # The compile step consumes this marker to build the kernel package before
  # `world`, so kernel-module packages are not wiped by the rebuild.
  touch "${OPENWRT_SDK_DIR}/.config-regenerated"
fi

# Options derived from the SDK config (CONFIG_TARGET_SUFFIX, CONFIG_ARCH, ...)
# are used by later steps such as the IB rootfs path. Always refresh them: with
# a cached SDK the config block above is skipped and the variables would be
# missing in a fresh run.
[ -f "${OPENWRT_SDK_DIR}/.config" ] && get_openwrt_sdk_config_options


if [ ! -f "${OPENWRT_IB_DIR_CONFIGURED_FILE}" ] || [ ! -f "${OPENWRT_IB_DIR}/.config" ]; then
  generate_openwrt_ib_config
  touch "${OPENWRT_IB_DIR_CONFIGURED_FILE}"
fi

# The IB build inputs below are derived from the IB package list/profile files
# and are required by every compile run. Resolve them on each run: with a cached
# IB directory the config block above is skipped, and relying on variables left
# in .local_env from a previous run produced empty OPENWRT_IB_PROFILE (image
# built for the default profile instead of the requested one).
(
  cd "${OPENWRT_IB_DIR}"
  get_packages_for_ib
)
get_profiles_for_ib
get_disabled_services_for_ib

# Update IB/repositories (apk) from SDK package output directories
update_ib_repositories_conf

OPENWRT_IB_ROOTFS_DIR="${OPENWRT_IB_DIR}/build_dir/target-${CONFIG_TARGET_ARCH_PACKAGES}_${CONFIG_TARGET_SUFFIX}/root-${CONFIG_TARGET_BOARD}"
persistent_env_set OPENWRT_IB_ROOTFS_DIR

# NOTE: do not name this CONFIG_STATUS: Autoconf's configure honours the
# CONFIG_STATUS environment variable as the output path of the config.status
# script it generates, so exporting it breaks every autotools package that is
# compiled afterwards (the script is written to "success" instead).
CONFIG_STEP_STATUS="success"
persistent_env_set CONFIG_STEP_STATUS
