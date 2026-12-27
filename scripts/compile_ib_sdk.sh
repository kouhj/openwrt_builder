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
# shellcheck source=./lib/sdk_pkg_cache.sh
source "${SCRIPT_DIR}/lib/sdk_pkg_cache.sh"
if [ -z "${OPENWRT_IB_DIR}" ] || [ -z "${OPENWRT_SDK_DIR}" ] || [ -z "${OPENWRT_SOURCE_DIR}" ]; then
  echo "::error::'OPENWRT_IB_DIR', 'OPENWRT_SDK_DIR' or 'OPENWRT_SOURCE_DIR' is empty" >&2
  exit 1
fi


if [ "x${TEST}" = "x1" ]; then
  mkdir -p "${OPENWRT_SDK_DIR}/bin/targets/x86/64/packages"
  mkdir -p "${OPENWRT_SDK_DIR}/bin/packages"
  echo "Dummy firmware" > "${OPENWRT_SDK_DIR}/bin/targets/x86/64/firmware.bin"
  echo "Dummy packages" > "${OPENWRT_SDK_DIR}/bin/targets/x86/64/packages/packages.tar.gz"
  echo "Dummy packages" > "${OPENWRT_SDK_DIR}/bin/packages/packages.tar.gz"
  exit 0
fi

if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  echo "::info::SDK_PREBUILT=1: skipping SDK compilation; packages come from ${OPENWRT_PACKAGES_URL}"

  # apk keeps downloaded repository indexes in the ImageBuilder dl cache and
  # does not revalidate them on plain "apk add"; a mirror republish (new
  # openappfilter feed, refreshed kmod index, ...) would otherwise be ignored
  # and packages reported as "no such package".  Drop the cached indexes so
  # the next image build downloads the current ones.
  # The ImageBuilder cache-dir is DL_DIR=$(MY_DOWNLOAD_DIR)/ib, not the dl/
  # shipped inside the tarball; refresh the one the image build actually uses.
  IB_APK_CACHE="${MY_DOWNLOAD_DIR}/ib"
  mkdir -p "${IB_APK_CACHE}"
  rm -f "${IB_APK_CACHE}"/APKINDEX.* "${IB_APK_CACHE}"/*.adb 2>/dev/null
  if [ -d "${OPENWRT_IB_DIR}/dl" ]; then
    rm -f "${OPENWRT_IB_DIR}"/dl/APKINDEX.* "${OPENWRT_IB_DIR}"/dl/*.adb 2>/dev/null
  fi
  # "apk add" does not download repository indexes by itself; the ImageBuilder
  # ships a prefilled dl/ cache, so refresh it explicitly from the local mirror.
  APK_BIN="${OPENWRT_IB_DIR}/staging_dir/host/bin/apk"
  if [ -x "${APK_BIN}" ]; then
    APK_UPDATE_ROOT="${OPENWRT_IB_DIR}/dl/.apk-update-root"
    rm -rf "${APK_UPDATE_ROOT}"
    mkdir -p "${APK_UPDATE_ROOT}/lib/apk/db" "${APK_UPDATE_ROOT}/etc/apk"
    touch "${APK_UPDATE_ROOT}"/lib/apk/db/{installed,lock,triggers,scripts.tar.gz}
    echo "${CONFIG_TARGET_ARCH_PACKAGES}" > "${APK_UPDATE_ROOT}/etc/apk/arch"
    : > "${APK_UPDATE_ROOT}/etc/apk/world"
    "${APK_BIN}" \
      --root "${APK_UPDATE_ROOT}" \
      --keys-dir "${OPENWRT_IB_DIR}/keys" \
      --repositories-file "${OPENWRT_IB_DIR}/repositories" \
      --allow-untrusted --no-logfile --preserve-env \
      --arch "${CONFIG_TARGET_ARCH_PACKAGES}" \
      --cache-dir "${IB_APK_CACHE}" \
      update || echo "::warning::apk update from the local mirror failed; using cached indexes"
  fi

  # The community manifest ships the full wpad variant (wpad-mbedtls), while
  # the ImageBuilder's default package list still asks for wpad-basic-mbedtls;
  # apk rejects installing both. Align the IB default with the manifest.
  # The per-target default list lives in target/linux/<target>/Makefile
  # (DEFAULT_PACKAGES); some targets also add it in include/target.mk.
  for f in "${OPENWRT_IB_DIR}/include/target.mk" \
           "${OPENWRT_IB_DIR}/target/linux/${CONFIG_TARGET_BOARD}/Makefile"; do
    [ -f "${f}" ] || continue
    if echo " ${OPENWRT_IB_PACKAGES:-} " | grep -q -w 'wpad-mbedtls'; then
      sed -i 's/\bwpad-basic-mbedtls\b/wpad-mbedtls/g' "${f}"
    fi
    # The manifest carries plain dnsmasq; the IB default must not ask for
    # dnsmasq-full, which is not published on the local package server.
    if ! echo " ${OPENWRT_IB_PACKAGES:-} " | grep -q -w 'dnsmasq-full'; then
      sed -i 's/\bdnsmasq-full\b/dnsmasq/g' "${f}"
    fi
  done
else

# Compile SDK first
echo "::info::Compiling SDK"
# Restore previously built dependency packages (libreadline, openssl, ...) so
# they do not have to be compiled again.
patch_openwrt_download_lock "${OPENWRT_SDK_DIR}" || true
sdk_pkg_cache_prepare_repo
sdk_pkg_cache_restore "${OPENWRT_SDK_DIR}" "${BUILD_TARGET}"
cd "${OPENWRT_SDK_DIR}"
if [ -f "${OPENWRT_SDK_DIR}/sdk/pre_compile.sh" ]; then
  echo "Executing SDK pre_compile.sh"
  /bin/bash "${OPENWRT_SDK_DIR}/sdk/pre_compile.sh"
fi

echo "Start Compiling..."
# A just-regenerated configuration forces package/kernel/linux to clean-build.
# Build it first: otherwise a parallel `world` can build a kmod package and have
# its build dir removed by the kernel rebuild.
if [ "x${SDK_SELECTIVE:-1}" = "x1" ]; then
  # Only build packages that come from our own feeds (plus their dependency
  # closure, resolved by make). Everything else the ImageBuilder installs is a
  # pre-built official package: the official target kmods already live in the
  # target packages repository. Building package/kernel/linux here would
  # clean-build every kmod in the SDK config (~10 minutes on x86-64) for
  # output we never install. Set SDK_SELECTIVE_KERNEL=1 only when a local
  # package needs a locally rebuilt kernel/kmod tree.
  selective_targets=()
  if [ "x${SDK_SELECTIVE_KERNEL:-0}" = "x1" ]; then
    selective_targets+=("package/kernel/linux/compile")
  fi
  requested_packages=" ${OPENWRT_IB_PACKAGES:-} "
  for feed in ${SDK_SELECTIVE_FEEDS:-kouhj openappfilter}; do
    for mk in "${OPENWRT_SDK_DIR}"/package/feeds/"${feed}"/*/Makefile; do
      [ -f "${mk}" ] || continue
      pkgdir="$(basename "$(dirname "${mk}")")"
      # Build only directories that provide at least one package requested by
      # this target's manifest/settings.  A feed directory can contain several
      # variants (for example ksoftethervpn and ksoftethervpn5); compiling all
      # of them wasted time and pulled in kmod dependencies nobody installs.
      if [ -n "${OPENWRT_IB_PACKAGES:-}" ]; then
        dir_selected=0
        # Package names come from define Package/<name> (normal packages), from
        # PKG_NAME (luci packages include luci.mk), and from KernelPackage
        # (kmod-<name>).  Check all of them so luci-app-oaf and kmod-oaf are
        # not skipped while ksoftethervpn5 (nobody requested it) is skipped.
        candidates="$(sed -n -E 's/^[[:space:]]*define[[:space:]]+Package\/([A-Za-z0-9_.+-]+)(\/[^ ]*)?[[:space:]]*$/\1/p' "${mk}")"
        pkg_name_value="$(sed -n -E 's/^[[:space:]]*PKG_NAME[[:space:]]*:?=[[:space:]]*([^[:space:]]+).*/\1/p' "${mk}" | head -n 1)"
        candidates="${candidates}
${pkg_name_value}
${pkgdir}
kmod-${pkgdir}"
        while IFS= read -r pkg_name; do
          [ -n "${pkg_name}" ] || continue
          case "${requested_packages}" in
            *" ${pkg_name} "*) dir_selected=1; break ;;
          esac
        done <<< "${candidates}"
        if [ "${dir_selected}" != "1" ]; then
          echo "::info::Selective SDK build: skipping ${feed}/${pkgdir} (no requested package from this directory)"
          continue
        fi
      fi
      selective_targets+=("package/feeds/${feed}/${pkgdir}/compile")
    done
  done
  # With a freshly generated configuration, package/kernel/linux clean-builds.
  # Run that first and on its own: on a fresh official SDK the package/toolchain
  # staging directory is being populated at the same time, and letting the
  # kernel package race with the other selected targets makes packaging fail
  # with missing module dependencies. The configuration is trimmed to the
  # selected kmods, so this build is short.
  if [ -f "${OPENWRT_SDK_DIR}/.config-regenerated" ]; then
    echo "::info::Fresh SDK configuration: building package/kernel/linux first"
    if ! compile "package/kernel/linux/compile"; then
      echo "::warning::kernel package build failed; sdk config: pkg=$(grep -c '^CONFIG_PACKAGE_.*=[my]$' "${OPENWRT_SDK_DIR}/.config" || true) kmod=$(grep -c '^CONFIG_PACKAGE_kmod-.*=[my]$' "${OPENWRT_SDK_DIR}/.config" || true) nf-conntrack-netlink=$(grep -c '^CONFIG_PACKAGE_kmod-nf-conntrack-netlink=' "${OPENWRT_SDK_DIR}/.config" || true)"
      echo "::warning::rerunning kernel package with single-thread V=s to capture the error:"
      ( cd "${OPENWRT_SDK_DIR}" && make -j1 V=s package/kernel/linux/compile 2>&1 | tail -120 ) || true
    fi
    rm -f "${OPENWRT_SDK_DIR}/.config-regenerated"
  fi
  echo "::info::Selective SDK build (${#selective_targets[@]} targets)"
  if ! compile "${selective_targets[@]}" "package/index"; then
    echo "::warning::selective SDK build failed; recent kernel log:"
    tail -60 "${OPENWRT_SDK_DIR}/logs/package/kernel/linux/compile.txt" 2>/dev/null || true
    echo "::warning::selective SDK build failed; falling back to world"
    compile
  fi
elif [ "x${OPT_PACKAGE_ONLY}" != "x1" ]; then
  # A regenerated SDK configuration makes package/kernel/linux clean-build once.
  # That can race with kmod packages that were built in the same -j world run
  # (their module .ko files disappear). Build the kernel package first and
  # retry world once when the first pass fails.
  if ! compile; then
    echo "::warning::world build failed; rebuilding package/kernel/linux and retrying once"
    compile "package/kernel/linux/compile" || true
    compile
  fi
else
  compile "package/compile" "package/index"
fi

# Remember the dependency packages that were built, for the next run.
sdk_pkg_cache_save "${OPENWRT_SDK_DIR}" "${BUILD_TARGET}"
fi


# Compile IB
echo "::info::Compiling IB"
echo "Packages to install: $OPENWRT_IB_PACKAGES"   # This is calculated in scripts/compile.sh
cd ${OPENWRT_IB_DIR}
if [ -f "${OPENWRT_IB_DIR}/sdk/pre_compile.sh" ]; then
  echo "Executing IB pre_compile.sh"
  /bin/bash "${OPENWRT_IB_DIR}/sdk/pre_compile.sh"
fi

run_ib_make_image() {
  make image PROFILE="$OPENWRT_IB_PROFILE" ADD_LOCAL_KEY=1 FILES=files PACKAGES="$OPENWRT_IB_PACKAGES" \
    DISABLED_SERVICES="$OPENWRT_IB_DISABLED_SERVICES" PREPARE_ROOTFS_HOOK=prepare_rootfs_hook
}

IB_MAKE_LOG="$(mktemp)"
set +e
run_ib_make_image 2>&1 | tee "$IB_MAKE_LOG"
ib_rc=${PIPESTATUS[0]}
set -e

if [ "$ib_rc" -ne 0 ] && grep -q 'no such package' "$IB_MAKE_LOG"; then
  missing_pkgs=$(sed -n -E 's/^\s*([^ ]+) \(no such package\):$/\1/p' "$IB_MAKE_LOG" | tr '\n' ' ')
  if [ -n "$missing_pkgs" ]; then
    echo "::error::Package list references packages unavailable in the configured repositories: $missing_pkgs" >&2
    echo "::error::Fix the package list/mirror index; the build will not silently drop packages." >&2
    rm -f "$IB_MAKE_LOG"
    exit 1
  fi
fi

rm -f "$IB_MAKE_LOG"
[ "$ib_rc" -eq 0 ] || exit "$ib_rc"
  
find bin/targets/${CONFIG_TARGET_BOARD}/${CONFIG_TARGET_SUBTARGET}

# Move to the folder that is accessible by the Host out of the docker.
# Remove a previous build's copy first: moving a directory onto an existing
# directory fails with "Directory not empty".
rm -rf "${BUILDER_BIN_DIR}/targets/${CONFIG_TARGET_BOARD}/${CONFIG_TARGET_SUBTARGET}"
mkdir -p "${BUILDER_BIN_DIR}/targets/${CONFIG_TARGET_BOARD}/"
mv -f "bin/targets/${CONFIG_TARGET_BOARD}/${CONFIG_TARGET_SUBTARGET}" "${BUILDER_BIN_DIR}/targets/${CONFIG_TARGET_BOARD}/"
