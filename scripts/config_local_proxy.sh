#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# This script is used to config curl / wget to accept the local proxy by creating the files:
# - ~/.curlrc
# - ~/.wgetrc

# This script runs inside the builder container

cat <<EOF > ~/.curlrc
insecure
proxy = ${http_proxy:-http://proxy.cid.lab:3128}
EOF

cat <<EOF > ~/.wgetrc
check_certificate = off
use_proxy = on
http_proxy = ${http_proxy:-http://proxy.cid.lab:3128}
https_proxy = ${https_proxy:-http://proxy.cid.lab:3128}
EOF

# Git must not use the lab's read-through cache at proxy.cid.lab:8080: it only
# knows refs already present in its snapshot ("not our ref" for OpenWrt feed
# pins) and intermittently returns 502 for GitHub. Use the regular proxy over
# HTTPS; it re-signs TLS certificates, so verification is disabled here just
# like in the curl/wget config above.
for git_site in github.com codeberg.org git.openwrt.org gitlab.com; do
  git config --global --unset-all "url.http://proxy.cid.lab:8080/${git_site}/.insteadOf" >/dev/null 2>&1 || true
done
if [ -n "${git_proxy_cache:-}" ]; then
  for git_site in github.com codeberg.org git.openwrt.org gitlab.com; do
    git config --global "url.http://${git_proxy_cache}${git_site}/.insteadOf" "https://${git_site}/"
  done
else
  git config --global http.proxy "${http_proxy:-http://proxy.cid.lab:3128}"
  git config --global https.proxy "${https_proxy:-http://proxy.cid.lab:3128}"
  git config --global http.sslVerify false
fi

