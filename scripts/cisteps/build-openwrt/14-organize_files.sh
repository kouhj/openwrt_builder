#!/bin/bash

set -eo pipefail

[ "x${TEST}" != "x1" ] || exit 0

shopt -s extglob

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# To load the ENV variables that were set inside the docker
source "${SCRIPT_DIR}/../../lib/builder.sh"

HOST_BIN_DIR="${HOST_WORK_DIR}/openwrt_bin"
sudo chown -R "$(id -u):$(id -g)" "${HOST_BIN_DIR}"
if [ "x${OPT_PACKAGE_ONLY}" != "x1" ]; then
  mkdir -p "${HOST_WORK_DIR}/openwrt_firmware"
  # A local run can hold several targets in openwrt_bin at once, so iterate
  # every board/subtarget directory instead of relying on a single glob.
  shopt -s nullglob
  for target_dir in "${HOST_BIN_DIR}/targets/"*/; do
    for subtarget_dir in "${target_dir}"*/; do
      [ -d "${subtarget_dir}" ] || continue
      (
        # shellcheck disable=SC2164
        cd "${subtarget_dir}"
        board="$(basename "${target_dir%/}")"
        subtarget="$(basename "${subtarget_dir%/}")"

        # Exclude kernel/rootfs images and the TEST-mode dummy "firmware.bin".
        # Do not exclude names containing "firmware" (e.g. the ramips
        # "-squashfs-firmware.bin" factory image must be published).
        all_firmware_files=( !(*kernel*|*rootfs*|firmware.bin|profiles.json|sha256sums) )

        # Add rootfs for X86_64
        #if [ "${CONFIG_TARGET_BOARD}" = "x86" ]; then
        #  all_firmware_files+=( *rootfs.tar.gz )
        #fi
        # shellcheck disable=SC2015
        [ ${#all_firmware_files[@]} -gt 0 ] && mv "${all_firmware_files[@]}" "${HOST_WORK_DIR}/openwrt_firmware/" || true

        # profiles.json / sha256sums are per target; keep both when a local
        # build accumulates firmware from several targets in one directory.
        for meta in profiles.json sha256sums; do
          [ -f "${meta}" ] || continue
          dest="${HOST_WORK_DIR}/openwrt_firmware/${meta}"
          if [ -e "${dest}" ]; then
            case "${meta}" in
              profiles.json) dest="${HOST_WORK_DIR}/openwrt_firmware/profiles-${board}-${subtarget}.json" ;;
              sha256sums) dest="${HOST_WORK_DIR}/openwrt_firmware/sha256sums-${board}-${subtarget}" ;;
            esac
          fi
          mv -f "${meta}" "${dest}"
        done
      )
    done
  done
  shopt -u nullglob
fi
#"ORGANIZE_STATUS=failure" # to enter SSH
ORGANIZE_STATUS="success"
persistent_env_set ORGANIZE_STATUS
