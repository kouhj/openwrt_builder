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

# Fingerprint of everything that influences the generated SDK/IB configuration.
# Regenerating the configuration invalidates OpenWrt's hash-named stamps and
# forces a large rebuild, so only do it when one of these inputs really changed.
CONFIG_FP_FILE="$(dirname "${OPENWRT_SDK_DIR_CONFIGURED_FILE}")/.config-fingerprint"

config_fingerprint() {
  {
    echo "REPO_VERSION=${REPO_VERSION:-}"
    echo "OPENWRT_IB_PACKAGES=${OPENWRT_IB_PACKAGES:-}"
    echo "OPENWRT_IB_DISABLED_SERVICES=${OPENWRT_IB_DISABLED_SERVICES:-}"
    local f
    for f in "${BUILDER_PROFILE_DIR}"/settings.ini \
             "${BUILDER_PROFILE_DIR}"/feeds.conf \
             "${BUILDER_PROFILE_DIR}"/packages.ssv \
             "${BUILDER_PROFILE_DIR}"/disabled-services.ssv; do
      [ -f "${f}" ] && { echo "== ${f}"; cat "${f}"; }
    done
    for f in "${BUILDER_PROFILE_DIR}"/sdk/config*.diff "${BUILDER_PROFILE_DIR}"/ib/config*.diff; do
      [ -f "${f}" ] && { echo "== ${f}"; cat "${f}"; }
    done
  } 2>/dev/null | sha256sum | awk '{print $1}'
}

CONFIG_FP="$(config_fingerprint)"
CONFIG_FP_OLD="$(cat "${CONFIG_FP_FILE}" 2>/dev/null || true)"
if [ -z "${CONFIG_FP_OLD}" ]; then
  # First run with the fingerprint mechanism: trust the already prepared state.
  echo "${CONFIG_FP}" > "${CONFIG_FP_FILE}"
  CONFIG_FP_OLD="${CONFIG_FP}"
fi
CONFIG_CHANGED=0
[ "${CONFIG_FP}" = "${CONFIG_FP_OLD}" ] || CONFIG_CHANGED=1

# Require the real generated .config as well: the marker can be stale after the
# cached SDK/IB directory was cleaned or re-extracted.
if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  # No SDK is downloaded or compiled in this mode: the ImageBuilder installs
  # packages from the package server. Keep a minimal .config so the derived
  # variables (CONFIG_ARCH, CONFIG_TARGET_SUFFIX, ...) can still be resolved.
  mkdir -p "${OPENWRT_SDK_DIR}"
  if [ ! -f "${OPENWRT_SDK_DIR}/.config" ]; then
    cp -a "${OPENWRT_IB_DIR}/.config.orig" "${OPENWRT_SDK_DIR}/.config"
  fi
  touch "${OPENWRT_SDK_DIR_CONFIGURED_FILE}"
  echo "${CONFIG_FP}" > "${CONFIG_FP_FILE}"
elif [ "${CONFIG_CHANGED}" = "1" ] || [ ! -f "${OPENWRT_SDK_DIR_CONFIGURED_FILE}" ] || [ ! -f "${OPENWRT_SDK_DIR}/.config" ]; then
  generate_openwrt_sdk_config
  openwrt_sdk_install_ksoftethervpn
  openwrt_sdk_install_oaf
  touch "${OPENWRT_SDK_DIR_CONFIGURED_FILE}"
  # A regenerated configuration makes package/kernel/linux clean-build once.
  # The compile step consumes this marker to build the kernel package before
  # `world`, so kernel-module packages are not wiped by the rebuild.
  touch "${OPENWRT_SDK_DIR}/.config-regenerated"
  echo "${CONFIG_FP}" > "${CONFIG_FP_FILE}"
fi

# Print the effective selective package set after all helper selections and
# make defconfig runs. This makes fresh-SDK dependency differences visible in CI.
if [ "x${SDK_SELECTIVE:-1}" = "x1" ] && [ "x${SDK_PREBUILT:-0}" != "x1" ] && [ -f "${OPENWRT_SDK_DIR}/.config" ]; then
  _sel_packages="$(grep -E '^CONFIG_PACKAGE_.*=[my]$' "${OPENWRT_SDK_DIR}/.config" | sed -E 's/^CONFIG_PACKAGE_//; s/=[my]$//' | LC_ALL=C sort | tr '\n' ' ' || true)"
  echo "::info::Selective SDK package set ($(grep -cE '^CONFIG_PACKAGE_.*=[my]$' "${OPENWRT_SDK_DIR}/.config" || true)): ${_sel_packages}"
  echo "::info::Selective SDK kmod set: $(grep -E '^CONFIG_PACKAGE_kmod-.*=[my]$' "${OPENWRT_SDK_DIR}/.config" | sed -E 's/^CONFIG_PACKAGE_//' | LC_ALL=C sort | tr '\n' ' ' || true)"
fi

# Optional ccache: rebuilds after a build_dir clean are much faster. The builder
# image does not ship ccache, install it once per container.
if [ "x${ENABLE_CCACHE:-1}" = "x1" ] && [ "x${SDK_PREBUILT:-0}" != "x1" ] && [ -f "${OPENWRT_SDK_DIR}/.config" ]; then
  if ! command -v ccache >/dev/null 2>&1; then
    apt-get -qq update >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get -qq install -y ccache >/dev/null 2>&1 || true
  fi
  if command -v ccache >/dev/null 2>&1; then
    mkdir -p "${BUILDER_WORK_DIR}/kbuilder/_ccache"
    config_option_set "${OPENWRT_SDK_DIR}/.config" CONFIG_CCACHE y
    config_option_set "${OPENWRT_SDK_DIR}/.config" CONFIG_CCACHE_DIR "\"${BUILDER_WORK_DIR}/kbuilder/_ccache\""
    echo "::info::ccache enabled: ${BUILDER_WORK_DIR}/kbuilder/_ccache"
  else
    echo "::warning::ENABLE_CCACHE=1 but ccache is not available; continuing without it"
  fi
fi

# Options derived from the SDK config (CONFIG_TARGET_SUFFIX, CONFIG_ARCH, ...)
# are used by later steps such as the IB rootfs path. Always refresh them: with
# a cached SDK the config block above is skipped and the variables would be
# missing in a fresh run.
[ -f "${OPENWRT_SDK_DIR}/.config" ] && get_openwrt_sdk_config_options


if [ "${CONFIG_CHANGED}" = "1" ] || [ ! -f "${OPENWRT_IB_DIR_CONFIGURED_FILE}" ] || [ ! -f "${OPENWRT_IB_DIR}/.config" ]; then
  generate_openwrt_ib_config
  touch "${OPENWRT_IB_DIR_CONFIGURED_FILE}"
fi

# Update IB/repositories (apk) before asking the IB for its package list:
# `make package_list` runs apk against these repositories, so they must point at
# the prebuilt package server (or the local SDK package directories) first.
if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  update_ib_repositories_conf_from_mirror
else
  update_ib_repositories_conf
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

OPENWRT_IB_ROOTFS_DIR="${OPENWRT_IB_DIR}/build_dir/target-${CONFIG_TARGET_ARCH_PACKAGES}_${CONFIG_TARGET_SUFFIX}/root-${CONFIG_TARGET_BOARD}"
persistent_env_set OPENWRT_IB_ROOTFS_DIR

# NOTE: do not name this CONFIG_STATUS: Autoconf's configure honours the
# CONFIG_STATUS environment variable as the output path of the config.status
# script it generates, so exporting it breaks every autotools package that is
# compiled afterwards (the script is written to "success" instead).
CONFIG_STEP_STATUS="success"
persistent_env_set CONFIG_STEP_STATUS
