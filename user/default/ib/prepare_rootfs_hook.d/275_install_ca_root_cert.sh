#!/bin/sh
# Fallback for the config-script postinst: apk may run the postinst before
# (or without) the package data being visible, which used to leave
# CERT_SECOND_LINE empty and make "grep -q" read stdin and hang the build.
# Install the root CA here, after all packages/files are in the rootfs.
ROOT="$1"
CERT="${ROOT}/usr/share/config-script/config.d/ca-root.crt"
BUNDLE="${ROOT}/etc/ssl/certs/ca-certificates.crt"

if [ ! -r "${CERT}" ] || [ ! -r "${BUNDLE}" ]; then
	echo 'ca-root-cert: config-script or ca-certificates not installed, skipping'
	exit 0
fi

CERT_SECOND_LINE=$(sed -n '2p' "${CERT}")
if [ -n "${CERT_SECOND_LINE}" ] && grep -qF "${CERT_SECOND_LINE}" "${BUNDLE}" </dev/null 2>/dev/null; then
	echo 'ca-root-cert: already installed'
else
	cat "${CERT}" >> "${BUNDLE}"
	echo 'ca-root-cert: installed'
fi
exit 0
