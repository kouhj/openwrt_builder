GID=$(id -g)
cat > $1/tmp/install.sh <<- EOF
	#!/bin/sh +x
	# The lab proxy re-signs TLS connections, so pip's default certificate
	# check fails against PyPI. Use the mirror configured by
	# 210_change_pip3_source.sh (or explicit trusted hosts) instead.
	#
	# PYTHONUSERBASE=/usr makes "--user" install into the system
	# site-packages (/usr/lib/python3.14/site-packages) and /usr/bin instead
	# of /root/.local.  Installing with an explicit --user also avoids pip's
	# "normal site-packages is not writeable" fallback warning that used to
	# leave a second pip under /root/.local inside the image.
	# Bounded: a stalled proxy/DNS must not freeze the whole image build.
	echo 'python3-rich: installing textual/rich with pip (bounded: 20s socket timeout, 1 retry, will fall back if offline) ...'
	PYTHONUSERBASE=/usr /usr/bin/python3 -m pip install --user \
		--no-warn-script-location --upgrade textual --timeout 20 --retries 1 \
		--index-url http://mirrors.aliyun.com/pypi/simple/ \
		--trusted-host mirrors.aliyun.com || \
	PYTHONUSERBASE=/usr /usr/bin/python3 -m pip install --user \
		--no-warn-script-location --upgrade textual --timeout 20 --retries 1 \
		--trusted-host pypi.org --trusted-host files.pythonhosted.org || \
	echo 'python3-rich: pip install timed out or failed, keeping the packaged python3'
	# Drop the pip download cache; it is not needed in the image.
	rm -rf /root/.cache /root/.local
	# /tmp/resolv.conf may exist and cannot be removed
	rm -rf /tmp/* /tmp/.cache /dev/null || true
EOF

echo 'python3-rich: starting bounded pip install inside the image (max ~3 min, Ctrl-C is safe) ...'
if [ -z "$CONFIG_ARCH" ]; then
	echo "CONFIG_ARCH is not set."
	exit 1
elif compgen -c qemu-${CONFIG_ARCH} > /dev/null; then
	if [ "$CONFIG_ARCH" == "x86_64" ]; then
		timeout 90 proot -r $1 -0 -b /etc/resolv.conf /bin/sh /tmp/install.sh || true
	else
		timeout 90 proot -r $1 -0 -b /etc/resolv.conf -q qemu-${CONFIG_ARCH} /bin/sh /tmp/install.sh || true
	fi
else
	echo "CONFIG_ARCH=$CONFIG_ARCH is not supported by qemu-user."
	exit 1
fi
