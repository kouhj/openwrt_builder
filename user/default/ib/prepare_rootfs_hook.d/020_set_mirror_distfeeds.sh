#!/bin/sh

# Change OpenWRT feed mirror for opkg, legacy apk and OpenWrt 25.12+ apk layouts.
ROOTFS_DIR="$1"
MIRROR_URL="http://mirrors.tuna.tsinghua.edu.cn/openwrt"

if [ -f "${ROOTFS_DIR}/etc/opkg/distfeeds.conf" ]; then
	sed -i "s_https://downloads.openwrt.org_${MIRROR_URL}_" "${ROOTFS_DIR}/etc/opkg/distfeeds.conf"
fi

if [ -f "${ROOTFS_DIR}/etc/apk/repositories" ]; then
	sed -i "s_https://downloads.openwrt.org_${MIRROR_URL}_" "${ROOTFS_DIR}/etc/apk/repositories"
fi

# OpenWrt 25.12+ (apk) stores feeds in /etc/apk/repositories.d/*.list
if [ -d "${ROOTFS_DIR}/etc/apk/repositories.d" ]; then
	find "${ROOTFS_DIR}/etc/apk/repositories.d" -type f -name '*.list' \
		-exec sed -i "s_https://downloads.openwrt.org_${MIRROR_URL}_" {} +
fi
