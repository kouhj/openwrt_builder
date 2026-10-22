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

