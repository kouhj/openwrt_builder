#!/bin/bash
# Install textual/rich into the rootfs from wheels committed in this profile.
# No network / pip index is used: the wheels are bound read-only into proot.
WHEELS_DIR="${BUILDER_PROFILE_DIR}/ib/python-wheels"
if [ ! -d "${WHEELS_DIR}" ] || ! ls "${WHEELS_DIR}"/textual-*.whl >/dev/null 2>&1; then
	echo "::warning::python-wheels are missing under ${WHEELS_DIR}; skipping textual installation"
	exit 0
fi

cat > "$1/tmp/install.sh" <<- 'EOF'
	#!/bin/sh
	# Offline install: only the pinned wheels mounted at /tmp/wheels are used.
	# PYTHONUSERBASE=/usr installs into the system site-packages (/usr/lib/python3*/site-packages)
	# and /usr/bin instead of /root/.local.
	echo 'python3-rich: installing textual/rich from local wheels (offline) ...'
	PYTHONUSERBASE=/usr /usr/bin/python3 -m pip install --user --no-index \
		--no-warn-script-location --find-links /tmp/wheels textual==8.2.8
	# Drop any pip cache; it is not needed in the image.
	rm -rf /root/.cache /root/.local
	# /tmp/resolv.conf may exist and cannot be removed
	rm -rf /tmp/* /tmp/.cache /dev/null || true
EOF

echo 'python3-rich: starting offline pip install inside the image ...'
if [ -z "$CONFIG_ARCH" ]; then
	echo "CONFIG_ARCH is not set."
	exit 1
elif [ "$CONFIG_ARCH" = "x86_64" ]; then
	timeout 180 proot -r "$1" -0 -b "${WHEELS_DIR}:/tmp/wheels" -b /etc/resolv.conf /bin/sh /tmp/install.sh
else
	if ! command -v "qemu-${CONFIG_ARCH}" >/dev/null 2>&1; then
		echo "CONFIG_ARCH=$CONFIG_ARCH is not supported by qemu-user."
		exit 1
	fi
	timeout 180 proot -r "$1" -0 -b "${WHEELS_DIR}:/tmp/wheels" -b /etc/resolv.conf -q "qemu-${CONFIG_ARCH}" /bin/sh /tmp/install.sh
fi
