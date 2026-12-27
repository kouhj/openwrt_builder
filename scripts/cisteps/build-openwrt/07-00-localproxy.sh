#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../host/docker.sh"


# This script is used to config curl / wget / git to accept the local proxy creating the files:
# - ~/.curlrc
# - ~/.wgetrc
# - ~/.gitconfig

docker_exec \
  -e "http_proxy=${http_proxy:-http://proxy.cid.lab:3128}" \
  -e "https_proxy=${https_proxy:-${http_proxy:-http://proxy.cid.lab:3128}}" \
  -e "git_proxy_cache=${git_proxy_cache:-}" \
  "${BUILDER_CONTAINER_ID}" "${BUILDER_WORK_DIR}/scripts/config_local_proxy.sh"
