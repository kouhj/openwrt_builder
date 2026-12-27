#!/bin/bash

#========================================================================================
# https://github.com/kouhj/openwrt_builder
# Description: Automatic Build of Custom OpenWRT Images with Official ImageBuilder & SDK
#      This file contains the common routines used by the image builer.
# Lisence: MIT
# Author: kouhj
#========================================================================================

# Conditional sourcing avoid sourcing twice
initialize() {
	if ! LC_ALL=C type -t persistent_env_set >/dev/null; then
		local SCRIPT_DIR
		SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
		# shellcheck source=./gaction.sh
		source "${SCRIPT_DIR}/gaction.sh"
	fi
	persistent_env_load
}

# delete the specified word $2 from the string $1
delete_word_from_string() {
	# Convert the string to an array
	local word_list=($1)
	local word_to_delete="$2"

	# Check word by word and delete the specified word
	local new_word_list=()
	for word in "${word_list[@]}"; do
		[[ "$word" == "$word_to_delete" ]] || new_word_list+=("$word")
	done

	# Convert the array back to a string
	echo "${new_word_list[@]}"
}

# add the specified word $2 to the string $1
add_word_to_string() {
	echo "$1 $2"
}

# Some official SDK/IB tarballs are built in the OpenWrt buildbot container and
# contain absolute symlinks into /builder/... (e.g. a ccache wrapper for host
# gcc/g++). Those paths do not exist outside the buildbot, which breaks every
# host-tool build after extracting the tarball. Repoint them at system tools.
# Usage: repair_broken_buildbot_symlinks <extracted-sdk-or-ib-dir>
repair_broken_buildbot_symlinks() {
	local root="$1"
	local link base target

	[ -n "${root}" ] && [ -d "${root}" ] || return 0

	while IFS= read -r link; do
		base="$(basename "${link}")"
		case "${base}" in
			gcc|cc) target="$(command -v cc || true)" ;;
			g++|c++) target="$(command -v c++ || true)" ;;
			cpp) target="$(command -v cpp || true)" ;;
			xxd) target="$(command -v xxd || true)" ;;
			ldconfig) target="$(command -v ldconfig || true)" ;;
			*) target="$(command -v "${base}" 2>/dev/null || true)" ;;
		esac
		[ -n "${target}" ] && [ -x "${target}" ] || continue
		ln -sfn "${target}" "${link}"
		echo "Repaired buildbot absolute symlink: ${link} -> ${target}"
	done < <(find "${root}" -type l -lname '/builder/*' 2>/dev/null)
}

# Add package feed to repo with name $1 and URL $2
# Note: $1 is not used in IB since Openwrt 25 changed to apk
add_feed_to_repositories_conf() {
	local repo_conf="${OPENWRT_IB_DIR}/repositories"
	local repo_url="$2"

	# apk-tools 3 (OpenWrt 25.12+) rejects the legacy "file:/path" form and
	# requires "file:///path" instead; normalize it here for all callers.
	case "${repo_url}" in
		file://*) ;;
		file:/*) repo_url="file:///${repo_url#file:/}" ;;
	esac

	[ -f "${repo_conf}" ] || touch "${repo_conf}"
	if ! grep -q -F "${repo_url}/packages.adb" "${repo_conf}"; then
		echo "${repo_url}/packages.adb" >>"${repo_conf}"
	fi
}

# Add package feed to repo with type $1 name $2 and URL $3
add_feed_to_feeds_conf() {
	if ! grep -q $2 feeds.conf; then
		echo "$1 $2 $3" >>feeds.conf
	fi
}

# Select config file $1 with key $2 to value $3(yes|no|module)
config_option_select() {
	if grep -q -w $2 $1; then # update the option if it exists
		[[ "$3" == 'y' || "$3" == 'yes' || "$3" == 'm' || "$3" == 'module' ]] && (
			sed -i -r "s~^.*($2)[= ].*\$~\1=${3:0:1}~" $1
		) || (
			sed -i -r "s/^($2)=.*/\# \1 is not set/" $1
		)
	else # this option does not exist in the .config file
		[[ "$3" == 'y' || "$3" == 'yes' || "$3" == 'm' || "$3" == 'module' ]] && (
			echo "$2=${3:0:1}" >>$1
		) || (
			echo "# $2 is not set" >>$1
		)
	fi
	grep -w $2 $1
}

# Set config file $1 with key $2 to value $3
config_option_set() {
	if grep -q -w $2 $1; then # update the option if it exists
		sed -i -r "s~^.*($2)[= ].*\$~\1=$3~" $1
	else # this option does not exist in the .config file
		echo "$2=$3" >>$1
	fi
	grep -w $2 $1
}

# Get config file $1 with key $2, and set it as a docker environment variable
get_config_option() {
	local v=$(sed -n -r 's/'$2'="*([^"]+)"*/\1/p' $1)
	eval "export $2=$v"
	persistent_env_set $2
}

# Update config file ($1) with new values from file ($2)
# $1: config file
# $2: file with new values
update_config_from_file() {
	local key value
	local regex_comment="^# .* is not set"
	local regex_option="^\s*CONFIG.*=.*"

	#set -x
	while read line; do
		echo $line
		if [[ $line =~ $regex_comment ]]; then
			key=$(echo $line | sed -r 's/#\s+(CONFIG.*) is not set/\1/') # Get the key name from the comment
			config_option_select $1 $key no                              # and set it into the .config file
		elif [[ $line =~ $regex_option ]]; then
			local key=${line%%=*}
			local value=${line#*=}
			config_option_set $1 $key $value
		fi
	done <$2
}

generate_openwrt_sdk_config() {
	local CONFIG_FILE="${OPENWRT_SDK_DIR}/.config"

	cd "${OPENWRT_SDK_DIR}"
	cp -a ${OPENWRT_IB_DIR}/.config.orig ${CONFIG_FILE}
	if [ "x${SDK_SELECTIVE:-1}" = "x1" ]; then
		# The release ImageBuilder .config.orig has every package set to =y.
		# For a selective SDK build keep only target/toolchain settings; the
		# explicit profile packages are enabled after this function returns.
		# Turn every explicitly enabled package into an explicit "is not
		# set" line; keeping the existing not-set lines is essential because
		# otherwise Kconfig would fall back to its tristate default (m).
		sed -i -E \
			-e 's/^CONFIG_PACKAGE_([^=]+)=[my]$/# CONFIG_PACKAGE_\1 is not set/' \
			-e 's/^CONFIG_ALL=.*/# CONFIG_ALL is not set/' \
			-e 's/^CONFIG_ALL_NONSHARED=.*/# CONFIG_ALL_NONSHARED is not set/' \
			-e 's/^CONFIG_ALL_KMODS=.*/# CONFIG_ALL_KMODS is not set/' \
			"${CONFIG_FILE}"
		for _opt in CONFIG_ALL CONFIG_ALL_NONSHARED CONFIG_ALL_KMODS; do
			grep -q "^# ${_opt} is not set$" "${CONFIG_FILE}" || echo "# ${_opt} is not set" >> "${CONFIG_FILE}"
		done
		# The official SDK ships Config-build.in with every package given a
		# default (y or m). Neutralize package defaults only, so only packages
		# explicitly requested below (and their dependencies) are built.
		awk '
			/^config / { _pkg = ($2 ~ /^PACKAGE_/) }
			_pkg && /^[ \t]+default [my][ \t]*$/ { sub(/default [my]/, "default n") }
			{ print }
		' Config-build.in > Config-build.in.tmp && mv Config-build.in.tmp Config-build.in
	fi
	mkdir -p "${MY_DOWNLOAD_DIR}/sdk"
	config_option_set ${CONFIG_FILE} CONFIG_DOWNLOAD_FOLDER "\"${MY_DOWNLOAD_DIR}/sdk\""

	# Update config file with new values from user/current/sdk/config*.diff
	for file in $(compgen -G "${BUILDER_PROFILE_DIR}/sdk/config*.diff"); do
		update_config_from_file ${CONFIG_FILE} ${file}
	done

	# The SDK tarball only ships a small subset of the base package tree.
	# Link in the remaining base packages from the full source checkout so
	# their dependencies (for example libpcre2 for glib2) are also visible.
	local _rel _src_pkg="${OPENWRT_CUR_DIR}/package"
	while IFS= read -r _rel; do
		[ -e "${OPENWRT_SDK_DIR}/package/${_rel}" ] && continue
		ln -sfn "${_src_pkg}/${_rel}" "${OPENWRT_SDK_DIR}/package/${_rel}"
	done < <(cd "${_src_pkg}" && find . -mindepth 1 -maxdepth 4 -type d -not -path './feeds*' -printf '%P\n' | LC_ALL=C sort)

	# The SDK tarball only ships the base feed. Reuse the feed checkouts that
	# step 07 already updated in the OpenWrt source tree, including their
	# package indexes, so dependencies of feed packages resolve. A partial
	# package/feeds tree must not hide the missing feeds.
	local _feed _ext _src_feeds="${OPENWRT_CUR_DIR}/feeds"
	# A freshly extracted SDK tarball has no feeds/ directory at all (the
	# source tree's feeds/ is updated by step 07, but the SDK is extracted
	# earlier). Create it and the base feed link before adding the other
	# checkouts; otherwise ln fails with ENOENT on GitHub runners.
	mkdir -p "${OPENWRT_SDK_DIR}/feeds"
	ln -sfn ../package "${OPENWRT_SDK_DIR}/feeds/base"
	for _feed in packages luci routing telephony video openappfilter kouhj; do
		[ -d "${_src_feeds}/${_feed}" ] || continue
		rm -rf "${OPENWRT_SDK_DIR}/feeds/${_feed}"
		ln -sfn "${_src_feeds}/${_feed}" "${OPENWRT_SDK_DIR}/feeds/${_feed}"
		for _ext in index targetindex; do
			if [ -e "${_src_feeds}/${_feed}.${_ext}" ]; then
				ln -sfn "${_src_feeds}/${_feed}.${_ext}" "${OPENWRT_SDK_DIR}/feeds/${_feed}.${_ext}"
			fi
		done
	done
	# package/feeds is only a generated symlink tree; always refresh it.
	rm -rf package/feeds
	./scripts/feeds install -a

	# This will fix the necesary options due to the manual configuration changes above
	make defconfig || return $?
}


get_openwrt_sdk_config_options() {
	local CONFIG_FILE="${OPENWRT_SDK_DIR}/.config"

	cd "${OPENWRT_SDK_DIR}"
	get_config_option ${CONFIG_FILE} CONFIG_ARCH
	get_config_option ${CONFIG_FILE} CONFIG_TARGET_BOARD
	get_config_option ${CONFIG_FILE} CONFIG_TARGET_SUFFIX
	get_config_option ${CONFIG_FILE} CONFIG_TARGET_SUBTARGET
	get_config_option ${CONFIG_FILE} CONFIG_TARGET_ARCH_PACKAGES
}


generate_openwrt_ib_config() {
	local CONFIG_FILE="${OPENWRT_IB_DIR}/.config"

	cd "${OPENWRT_IB_DIR}"
	cp -a ${OPENWRT_IB_DIR}/.config.orig ${CONFIG_FILE}
	mkdir -p "${MY_DOWNLOAD_DIR}/ib"

	config_option_set ${CONFIG_FILE} CONFIG_DOWNLOAD_FOLDER "\"${MY_DOWNLOAD_DIR}/ib\""

	# Update config file with new values from user/current/sdk/config*.diff
	for file in $(compgen -G "${BUILDER_PROFILE_DIR}/ib/config*.diff"); do
		update_config_from_file ${CONFIG_FILE} ${file}
	done

	# NOTE: do not run 'make *config' here, it will cause error
}

openwrt_sdk_install_oaf() {
	mkdir -p feeds/luci
	if [ ! -e "$OPENWRT_SDK_DIR/feeds/luci/luci.mk" ]; then
		ln -sfn "$OPENWRT_CUR_DIR/feeds/luci/luci.mk" "$OPENWRT_SDK_DIR/feeds/luci/luci.mk"
	fi

	ln -sfn ../../feeds/openappfilter package/feeds/openappfilter
	ln -sfn $OPENWRT_CUR_DIR/feeds/openappfilter $OPENWRT_SDK_DIR/feeds/openappfilter

	for pkg in luci-app-oaf luci-i18n-oaf-zh-cn kmod-oaf appfilter; do
		config_option_select ${OPENWRT_SDK_DIR}/.config CONFIG_PACKAGE_${pkg} module
	done
	# The SDK only exposes base kernel modules as dependency-less Kconfig stubs
	# in Config-build.in (package/kernel/linux is ignored by the SDK metadata
	# scan). Newer OpenAppFilter/feed packages can pull the userspace conntrack
	# package, which selects kmod-nf-conntrack-netlink, while the stub does not
	# pull that module's kmod-nfnetlink dependency. Select it explicitly so the
	# kernel module package builds all required .ko files.
	config_option_select ${OPENWRT_SDK_DIR}/.config CONFIG_PACKAGE_kmod-nfnetlink yes
	# The stub is a hidden bool (no prompt), so a value in .config is ignored by
	# `make defconfig`. Flip its default to y in Config-build.in as well.
	if [ -f "${OPENWRT_SDK_DIR}/Config-build.in" ]; then
		sed -i -E "/^config PACKAGE_kmod-nfnetlink$/,/^config /{s/^([[:space:]]+)default n([[:space:]]*)$/\1default y\2/}" "${OPENWRT_SDK_DIR}/Config-build.in"
	fi

	make defconfig
}

openwrt_sdk_install_ksoftethervpn() {
	local PKGS_SRC_TOP="$OPENWRT_CUR_DIR/package"
	local PKGS_DST_TOP="$OPENWRT_SDK_DIR/package"
	pushd $PKGS_DST_TOP

	mkdir -p feeds feeds/luci kernel libs utils system feeds/packages/curl feeds/packages/gawk feeds/packages/net feeds/packages/libs

	# Extra package dependencies for ksoftethervpn
	for lib in zlib libiconv ncurses openssl readline libjson-c libubox libmd libnl-tiny nettle gmp libevent2 libmnl; do
		# Do not create a dangling symlink when this OpenWrt release has no
		# package/libs/libiconv (only libiconv-full). The old link made the
		# SDK's find print "Too many levels of symbolic links".
		[ -e "$PKGS_DST_TOP/libs/$lib" ] && continue
		[ -d "$PKGS_SRC_TOP/libs/$lib" ] || continue
		ln -sf "$PKGS_SRC_TOP/libs/$lib" "$PKGS_DST_TOP/libs/$lib"
	done
	for pkg in feeds/kouhj feeds/luci/luci-base feeds/packages/libs/gnutls feeds/packages/net/unbound feeds/packages/libs/expat\
				kernel/cryptodev-linux utils/lua utils/ucode system/ubus system/uci system/ca-certificates; do
			[ -e $PKGS_DST_TOP/$pkg ] || ln -sf $PKGS_SRC_TOP/$pkg $PKGS_DST_TOP/$pkg
	done
	for inc in openssl-module.mk; do
			[ -e $OPENWRT_SDK_DIR/include/$inc ] || ln -sf $OPENWRT_CUR_DIR/include/$inc $OPENWRT_SDK_DIR/include/
	done

	popd >/dev/null

	# Update config for OpenWRT SDK
	for pkg in ksoftethervpn-server ksoftethervpn-client chnroutes luci-app-chnroutes config-script dnspod-script wireguard-script smartdns-list-update luci-app-vlmcsd vlmcsd; do
		config_option_select ${OPENWRT_SDK_DIR}/.config CONFIG_PACKAGE_${pkg} module
	done

	make defconfig # Auto select the dependant packages
}

# Modify ImageBuilder config options
config_openwrt_ib() {
	cd $OPENWRT_IB_DIR
	config_option_set CONFIG_DOWNLOAD_FOLDER "\"$MY_DOWNLOAD_DIR/pkgs\""
	case "$CONFIG_TARGET_ARCH_PACKAGES" in
	x86_64)
		config_option_set CONFIG_TARGET_ROOTFS_PARTSIZE 128
		config_option_select CONFIG_GRUB_IMAGES no
		config_option_select CONFIG_TARGET_ROOTFS_EXT4FS no
		config_option_select CONFIG_VHDX_IMAGES no
		;;

	aarch64_cortex-a53) # Redmi AX6
		:
		# Nothing so far
		;;

	mipsel_24kc) # CR6609
		:
		# Nothing so far
		;;

	esac
}

# Generate feeds.conf from IB's feeds.buildinfo and user/current/feeds.conf
do_generate_feeds_conf() {
	# Set SDK feeds.conf
	#cp ${MY_DOWNLOAD_DIR}/feeds.buildinfo $2/feeds.conf
	cp $2/feeds.conf.default $2/feeds.conf

	for file in $(compgen -G "${BUILDER_PROFILE_DIR}/$1/feeds*.conf"); do
		cat $file >>$2/feeds.conf
	done
}

generate_source_feeds_conf() {
	do_generate_feeds_conf source ${OPENWRT_CUR_DIR}
}

generate_sdk_feeds_conf() {
	do_generate_feeds_conf sdk ${OPENWRT_SDK_DIR}
}

# Update IB/repositories (apk) from SDK/bin/packages/ARCH/* folders
update_ib_repositories_conf() {
	add_feed_to_repositories_conf local-kouhj file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/kouhj
	add_feed_to_repositories_conf local-target file:${OPENWRT_SDK_DIR}/bin/targets/${CONFIG_TARGET_BOARD}/${CONFIG_TARGET_SUBTARGET}/packages/  # For kernel modules
	add_feed_to_repositories_conf local-openappfilter file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/openappfilter
	add_feed_to_repositories_conf local-base file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/base
	add_feed_to_repositories_conf local-luci file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/luci
	add_feed_to_repositories_conf local-packages file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/packages
	add_feed_to_repositories_conf local-routing file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/routing
	add_feed_to_repositories_conf local-telephony file:${OPENWRT_SDK_DIR}/bin/packages/${CONFIG_TARGET_ARCH_PACKAGES}/telephony
}

# Use the prebuilt package server (the same layout as downloads.openwrt.org)
# instead of the package directories produced by a local SDK build.
update_ib_repositories_conf_from_mirror() {
	local repo_conf="${OPENWRT_IB_DIR}/repositories"

	# The IB tarball carries the feed URLs of the tree it was built from. Those
	# may point at local build-host paths, so start from a clean list and add
	# only the repositories provided by PRE_BUILT_PACKAGES_SITE_URL.
	: > "${repo_conf}"

	# Target-specific packages (kernel modules, board files) live next to the
	# target artifacts in the release directory.
	add_feed_to_repositories_conf mirror-target "${OPENWRT_DOWNLOAD_SITE_URL}/packages"

	local feed url
	for feed in base luci packages routing telephony video nss amneziawg kouhj openappfilter; do
		url="${OPENWRT_PACKAGES_URL}/${feed}"
		# Feeds without any package built have no index; apk refuses to load
		# such a repository, so only add feeds that the server actually has.
		if wget --no-check-certificate -q --spider "${url}/packages.adb" 2>/dev/null; then
			add_feed_to_repositories_conf "mirror-${feed}" "${url}"
		else
			echo "::warning::No package index at ${url}/packages.adb; feed '${feed}' skipped"
		fi
	done
}

# Add key-build.pub file for package signature checking
add_key_file() {
	local KEY_FILE=$1
	if [ ! -f "$KEY_FILE" ]; then
		echo "::warning::key file not found: $KEY_FILE, skipped"
		return 0
	fi
	cp -uv $KEY_FILE ${OPENWRT_IB_DIR}/keys/$(${OPENWRT_IB_DIR}/staging_dir/host/bin/usign -F -p $KEY_FILE)
}

# Add SDK build keys to IB rootfs key directories (apk and opkg)
add_sdk_keys_to_ib() {
	cd ${OPENWRT_IB_DIR}
	add_key_file ${KOUHJ_SRC_DIR}/key-build.pub
	mkdir -p files/etc/apk/keys files/etc/opkg/keys
	# Keep both locations populated: apk is primary on OpenWrt 25.x, opkg path is harmless.
	cp -a keys/. files/etc/apk/keys/
	cp -a keys/. files/etc/opkg/keys/
}

# Combine the list of packages from $* files.
# The files are assumed to be in the following format,
#     package1 package2 package3
#     package4
#     # comment lines staring with # are ignored
#     package5 package6 package7 package8
# and the output of the command is:
#     package1 package2 package3 package4 package5 package6 package7 package8
#
get_list_from_file() {
	local LIST
	while read line; do
		LIST+="$line "
	done < <(sed '/^#/d; /^$/d; s/\s+/ /g' $*)
	echo $LIST
}

# copy build keys from the private repo
copy_build_keys() {
	local has_key=0
	for file in ${KOUHJ_SRC_DIR}/key-build*; do
		if [ -f "$file" ]; then
			has_key=1
			cp -u "$file" "${OPENWRT_SDK_DIR}/"
			cp -u "$file" "${OPENWRT_CUR_DIR}/"
		fi
	done
	if [ "$has_key" -eq 0 ]; then
		echo "::warning::No key-build* found under ${KOUHJ_SRC_DIR}, skipped copying custom keys"
	fi
}

# If use the legacy firewall instead of firewall4
USE_FIREWALL3=0

# Modify some default packages used by IB
patch_ib_default_packages() {
	sed -i 's/dnsmasq /dnsmasq-full /' ${OPENWRT_IB_DIR}/include/target.mk #Modify DEFAULT_PACKAGES

	if [ "$USE_FIREWALL3" -eq 1 ]; then
		if grep -q firewall4 include/target.mk; then                           # Switch from firewall4 to firewall3
			sed -i 's/firewall4 /firewall /; s/nftables/ip6tables/; s/kmod-nft-offload/kmod-ipt-offload/; /ip6tables/ a\\tiptables-legacy \\' include/target.mk
		fi
	fi
}

# Get the list of packages to be installed in the IB, which come from the following places:
# 1. The list of packages from official openwrt-*.manifest file of the pre-built firmware
# 2. The list of packages from the user/current/ib/packages*.txt files
normalize_ib_package_name() {
	local pkg="$1"
	local pkg_list_file="$2"
	local has_pkg_list="$3"

	# OpenWrt 25.x renamed LuCI package manager app.
	if [ "${pkg}" = "luci-app-opkg" ]; then
		echo "luci-app-package-manager"
		return
	fi

	# ABI-suffixed libs (e.g. libubox20260213) frequently change between releases.
	# Prefer resolving against current package_list; if unavailable, fallback to base lib name.
	if [[ ${pkg} =~ ^lib[[:alnum:]_.+-]*[0-9]{8}$ ]]; then
		local pkg_prefix="${pkg:0:${#pkg}-8}"
		if [ "${has_pkg_list}" -eq 1 ]; then
			egrep "^${pkg_prefix}[0-9]{8}$" "${pkg_list_file}" || echo "${pkg_prefix}"
		else
			echo "${pkg_prefix}"
		fi
		return
	fi

	if [[ ${pkg} =~ ^libwolfssl[0-9] ]]; then # libwolfssl5.5.1.ee39414e
		echo libwolfssl
		return
	fi

	echo "${pkg}"
}

get_packages_for_ib() {
	# Get the official package list of IB
	PKG_LIST='/tmp/ib_package.list'
	has_pkg_list=1
	if [ "x${IB_MANIFEST_ONLY:-0}" = "x1" ]; then
		# The manifest already lists the exact packages of the image; do not
		# query the IB (its apk repository setup may be incomplete for an
		# SDK_PREBUILT build and the query would fail noisily).
		has_pkg_list=0
		: > "$PKG_LIST"
	elif ! make package_list | awk '{if ($2 == "-") print $1}' > "$PKG_LIST"; then
		has_pkg_list=0
		echo "::debug::ImageBuilder package_list is unavailable (apk), using the manifest/profile package lists"
		touch "$PKG_LIST"
	fi

	OPENWRT_IB_PACKAGES=$(
		(
			awk '{print $1}' "${MY_DOWNLOAD_DIR}/${OPENWRT_MF_FILE}" # Intial packages from the manifest file
			if [ "x${IB_MANIFEST_ONLY:-0}" != "x1" ] && compgen -G "${BUILDER_PROFILE_DIR}/ib/packages*.ssv" >/dev/null; then
				get_list_from_file ${BUILDER_PROFILE_DIR}/ib/packages*.ssv # Additional packages from the profile dir
			fi
			# NOTE: stream to sed below is in the one-word-per-line format, not the space-separated format
		) | sed 's/dnsmasq//' | # Will be included in include/target.mk as DEFAULT_PACKAGES

		while read pkg; do
			normalize_ib_package_name "$pkg" "$PKG_LIST" "$has_pkg_list"
		done
	)

	rm -f "$PKG_LIST"

	if [ "$USE_FIREWALL3" -eq 1 ]; then
		OPENWRT_IB_PACKAGES=$(echo $OPENWRT_IB_PACKAGES | sed 's/firewall4 /firewall /; s/nftables /ip6tables iptables-legacy /; s/kmod-nft-offload/kmod-ipt-offload/; s/nftables-json//')
	else
		# Change from <LF> separated to SPACE separated
		OPENWRT_IB_PACKAGES=$(echo $OPENWRT_IB_PACKAGES)
	fi

	# Use full featured wpad if wpad-basic is in the list
	if echo "$OPENWRT_IB_PACKAGES" | grep -q wpad-basic; then
		OPENWRT_IB_PACKAGES=$(echo "$OPENWRT_IB_PACKAGES" | sed -r 's/wpad-basic/wpad/g')
	fi
	# Use full featured iw-full if iw is in the list
	if echo "$OPENWRT_IB_PACKAGES" | grep -q -w iw; then
		OPENWRT_IB_PACKAGES=$(delete_word_from_string "$OPENWRT_IB_PACKAGES" iw)
		OPENWRT_IB_PACKAGES=$(add_word_to_string "$OPENWRT_IB_PACKAGES" iw-full)
	fi

	# Explicit additional packages requested by the target settings. They must
	# already be present in the package mirror (IB_MANIFEST_ONLY builds start
	# from the manifest package list only).
	if [ -n "${IB_EXTRA_PACKAGES:-}" ]; then
		OPENWRT_IB_PACKAGES="${OPENWRT_IB_PACKAGES} ${IB_EXTRA_PACKAGES}"
	fi

	# The manifest and the profile package list may both contain the same
	# package (e.g. wpad-mbedtls), and the IB appends its own default packages.
	# Deduplicate so apk does not see conflicting wpad variants.
	OPENWRT_IB_PACKAGES=$(printf '%s\n' $OPENWRT_IB_PACKAGES | awk 'NF && !seen[$0]++' | tr '\n' ' ')
	OPENWRT_IB_PACKAGES="${OPENWRT_IB_PACKAGES% }"

	persistent_env_set OPENWRT_IB_PACKAGES
}

# Get the list of profiles to be compiled by the IB
get_profiles_for_ib() {
	OPENWRT_IB_PROFILE=$(# OpenWRT supprts only one PROFILE at a time
		if [ -f ${BUILDER_PROFILE_DIR}/ib/profile.ssv ]; then
			get_list_from_file ${BUILDER_PROFILE_DIR}/ib/profile.ssv
		fi
	)
	persistent_env_set OPENWRT_IB_PROFILE
}

# Generate the list of services to be disabled in the firmware built by IB, which come from the following places:
# 1. user/current/ib/disabled-services*.txt
get_disabled_services_for_ib() {
	OPENWRT_IB_DISABLED_SERVICES=$(
		if compgen -G "${BUILDER_PROFILE_DIR}/ib/disabled-services*.ssv" >/dev/null; then
			get_list_from_file ${BUILDER_PROFILE_DIR}/ib/disabled-services*.ssv
		fi
	)

	persistent_env_set OPENWRT_IB_DISABLED_SERVICES
}

# Apply the patches from user/current/{ib or sdk}/patches/*.patch
apply_one_patch_for_dir() {
	local patch_file="$1"
	local patch_dest_dir="$2"

	if patch -d "${patch_dest_dir}" -p0 --forward --dry-run < "${patch_file}" >/dev/null 2>&1; then
		patch -d "${patch_dest_dir}" -p0 --forward < "${patch_file}"
		return 0
	fi

	if patch -d "${patch_dest_dir}" -p0 -R --dry-run < "${patch_file}" >/dev/null 2>&1; then
		echo "Patch already applied, skipping: ${patch_file}"
		return 0
	fi

	echo "::error::Patch failed and does not look already applied: ${patch_file}" >&2
	return 1
}

do_apply_patches_for_ib_or_sdk() {
	local PATCH_FILE_DIR=$1
	local PATCH_DEST_DIR=$2
	echo "Applying patches for $1..."
	if [ -n "$(ls -A "${PATCH_FILE_DIR}/patches" 2>/dev/null)" ]; then
		(
			if [ "x${NONSTRICT_PATCH}" = "x1" ]; then
				set +eo pipefail
			fi

			while IFS= read -r -d '' patch_file; do
				echo "Applying patch: ${patch_file}"
				apply_one_patch_for_dir "${patch_file}" "${PATCH_DEST_DIR}"
			done < <(find "${PATCH_FILE_DIR}/patches" -type f -name '*.patch' -print0 | sort -z)
			## To set final status of the subprocess to 0, because outside the parentheses the '-eo pipefail' is still on
			#true
		)
	fi
}

apply_patches_for_ib() {
	do_apply_patches_for_ib_or_sdk ${BUILDER_PROFILE_DIR}/ib ${OPENWRT_IB_DIR}
	patch_ib_default_packages
}

apply_patches_for_sdk() {
	do_apply_patches_for_ib_or_sdk ${BUILDER_PROFILE_DIR}/sdk ${OPENWRT_SDK_DIR}
}

prepare_rootfs_hook() {
	# Load the docker env vars, as it proved that the exported dokcer env vars were not inherited in the hook
	source "${BUILDER_WORK_DIR}/scripts/lib/builder.sh"
	cd ${OPENWRT_IB_DIR}
	set -eo pipefail
	for script in $(compgen -G "${BUILDER_PROFILE_DIR}/ib/prepare_rootfs_hook.d/*.sh" | sort); do
		if [ -f "$script" ]; then
			echo "Running prepare_rootfs_hook script: $script"
			bash -x "$script" ${OPENWRT_IB_ROOTFS_DIR}
		fi
	done
}

export -f prepare_rootfs_hook

housekeep_local_downloads() {
	# Delete old files
	find ${MY_DOWNLOAD_DIR} -type f -ctime +7 -delete
}

# OpenWrt's scripts/download.pl writes "$file.dl"/"$file.hash" next to the
# final output without any inter-process lock.  Several build containers that
# share one download directory can therefore overwrite each other's partial
# downloads.  Inject a per-file flock (inside the shared directory, so it also
# works across containers) into the unpacked SDK/source trees.
# OPENWRT_DOWNLOAD_LOCK_PATCH
patch_openwrt_download_lock() {
	local tree="$1"
	local dl="${tree}/scripts/download.pl"
	[ -f "$dl" ] || return 0
	grep -q 'OPENWRT_DOWNLOAD_LOCK_PATCH' "$dl" && return 0
	command -v perl >/dev/null 2>&1 || { echo "::warning::perl not found; cannot patch download.pl locking"; return 0; }
	perl -0pi -e 's/use warnings;\n/use warnings;\nuse Fcntl qw(:flock);\n# OPENWRT_DOWNLOAD_LOCK_PATCH\nmy (\$dl_lock_target, \$dl_lock_name) = \@ARGV;\nif (defined \$dl_lock_target \&\& defined \$dl_lock_name) {\n    my \$lock_dir = "\$dl_lock_target\/.locks";\n    mkdir \$lock_dir unless -d \$lock_dir;\n    if (-d \$lock_dir) {\n        my \$lock_file = \$lock_dir . "\/" . \$dl_lock_name;\n        \$lock_file =~ s\/[^A-Za-z0-9._-]\/_\/g;\n        open(my \$dl_lock_fh, ">>", \$lock_file) or die "Cannot open download lock \$lock_file: \$!\\n";\n        flock(\$dl_lock_fh, LOCK_EX) or die "Cannot lock \$lock_file: \$!\\n";\n    }\n}\n/' "$dl"
	if grep -q 'OPENWRT_DOWNLOAD_LOCK_PATCH' "$dl"; then
		echo "::info::download.pl lock patch applied: ${dl}"
	else
		echo "::warning::failed to patch download.pl locking in ${tree}"
	fi
}

# Download the specified file $1 from OpenWRT site and save as $2, without checking checksum before downloading
download_openwrt_file() {
	mkdir -p "${MY_DOWNLOAD_DIR}"
	if command -v flock >/dev/null 2>&1; then
		( flock 9
		  _download_openwrt_file "$@"
		) 9>"${MY_DOWNLOAD_DIR}/.download.lock"
	else
		_download_openwrt_file "$@"
	fi
}

_download_openwrt_file() {
	[ "${2:0:1}" == '/' ] && OUTFILE=$2 || OUTFILE="${MY_DOWNLOAD_DIR}/$2"
	[ -z "$2" ] && OUTFILE="${MY_DOWNLOAD_DIR}/$1"
	TMPFILE="/tmp/$(basename $OUTFILE)"
	echo "http_proxy=$http_proxy https_proxy=$https_proxy"
	if wget --no-check-certificate -q ${OPENWRT_DOWNLOAD_SITE_URL}/$1 -O ${TMPFILE}; then
		if cmp -s ${TMPFILE} ${OUTFILE}; then
			return 1 # the new download is the same as local
		else
			cp -af ${TMPFILE} ${OUTFILE}
		fi
	else
		return 2 # download failure
	fi
}

# Download the specified file $1 from OpenWRT site and save as $1. If the checksum hasn't changed, download is skipped.
download_openwrt_latest_file() {
	local DOWNLOAD_NEEDED=0
	if [ -f $1 ]; then
		if grep $1 sha256sums | sha256sum -c -; then
			echo "File $1 is up to date"
		else
			echo "File $1 is not up to date"
			rm $1
			DOWNLOAD_NEEDED=1
		fi
	else
		echo "File $1 does not exist"
		DOWNLOAD_NEEDED=1
	fi

	if [ $DOWNLOAD_NEEDED -eq 1 ]; then
		echo "Downloading $1"
		if download_openwrt_file $1; then
			return 0
		else
			return 1
		fi
	else
		return 1
	fi
}

# Download a pre-built package
# $1: repo name, which could be: base, luci, packages, routing, telephony
# $2: package basename
download_apk() {
	local REPO="$1" PKG_BN="$2"
	local URL_BASE="${OPENWRT_PACKAGES_URL}/$REPO"
	local PACKAGES="$URL_BASE/Packages"

	mkdir -p "$MY_DOWNLOAD_DIR/pkgs"
	local PACKAGE_NAME=$(curl $PACKAGES 2>/dev/null | awk '/Filename: '${PKG_BN}'[a-f0-9_\-\.]+_?([a-z0-9_]+)?\.apk$/ {print $2; exit}')
	[ -n "$PACKAGE_NAME" ] || { echo "::warning::download_apk: package ${PKG_BN} not found in ${PACKAGES}" >&2; return 1; }
	local PACKAGE_URL="$URL_BASE/$PACKAGE_NAME"

	rm -f "$MY_DOWNLOAD_DIR/pkgs/$PACKAGE_NAME"
	wget "$PACKAGE_URL" -O "$MY_DOWNLOAD_DIR/pkgs/$PACKAGE_NAME"

	echo $PACKAGE_NAME
}

# This function pulls the pre-built \*.so files into the ipkg-install/usr/lib/ dir
fix_ucode_mods_for_openwrt_sdk() {
	set -x
	make package/ucode/prepare
	mkdir -p $(echo build_dir/target-${CONFIG_TARGET_ARCH_PACKAGES}_${CONFIG_TARGET_SUFFIX}/ucode-*)/ipkg-install
	ls -l build_dir/target-${CONFIG_TARGET_ARCH_PACKAGES}_${CONFIG_TARGET_SUFFIX}/
	for pkg in ucode-mod-nl80211 ucode-mod-rtnl; do
		local PKG_FILE_NAME=$(download_apk base $pkg)
		tar zxf $DL_PATH/pkgs/$PKG_FILE_NAME ./data.tar.gz
		tar -C build_dir/target-${CONFIG_TARGET_ARCH_PACKAGES}_${CONFIG_TARGET_SUFFIX}/ucode-*/ipkg-install  -zvxf data.tar.gz
		rm -f data.tar.gz
	done
	set +x
}

compile() {
	(
		# Autoconf's configure treats CONFIG_STATUS as the output filename of the
		# config.status script it generates. Older versions of these scripts kept
		# our step status in that variable; make sure a stale value inherited from
		# an existing .local_env never reaches package builds.
		unset CONFIG_STATUS
		if [ "x${MODE}" = "xm" ]; then
			# Allow limiting parallelism (e.g. COMPILE_THREADS=8) on hosts where
			# a very high -j value triggers build-system races.
			local nthread=${COMPILE_THREADS:-$(($(nproc) + 4))}
			echo "${nthread} thread compile: $*"
			make -j${nthread} "$@" || ( fix_ucode_mods_for_openwrt_sdk && make -j${nthread} "$@" )
		elif [ "x${MODE}" = "xs" ]; then
			echo "Fallback to single thread compile: $*"
			make -j1 V=s "$@"
		else
			echo "No MODE specified" >&2
			exit 1
		fi
	)
}

download_appfilter_feature_lib() {
	# Cache the feature library
	FEATURE_LIB_FILENAME='feature3.0_cn_25.03.16-free.zip'  # Update as needed
	FEATURE_LIB_URL="https://www.openappfilter.com/fros/download_feature?filename=${FEATURE_LIB_FILENAME}&f=1"
	wget "$FEATURE_LIB_URL" -O /tmp/feature_lib.zip
	# -j discard the path, -p extract the file to stdout
	unzip -j -p /tmp/feature_lib.zip '*.bin' > ${DL_CACHE_DIR}/feature_lib.tar.gz
	rm -f /tmp/feature_lib.zip
}

commit_dl_cache() {
	# Commit the changes to the dl_cache repo
	cd ${DL_CACHE_DIR}
	git config --global --add safe.directory $DL_CACHE_DIR
	git config --global user.name "builder"
	git config --global user.email "builder@users.noreply"
	if [ -n "${git_proxy_cache:-}" ]; then
		git remote set-url origin http://x-access-token:$GH_PAT@${git_proxy_cache}github.com/kouhj/dl_cache.git
	else
		git remote set-url origin https://x-access-token:$GH_PAT@github.com/kouhj/dl_cache.git
	fi
	if git status --porcelain | grep -q .; then
		git add -A
		DATE_FULL=$(date "+%Y%m%d-%H%M")
		git commit -am "Update dl_cache - ${DATE_FULL}"
		git push --all origin
	fi
}

initialize
