#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../host/docker.sh"


# This script is used to config curl / wget / git to accept the local proxy creating the files:
# - ~/.curlrc
# - ~/.wgetrc
# - ~/.gitconfig

docker_exec "${BUILDER_CONTAINER_ID}" "${BUILDER_WORK_DIR}/scripts/config_local_proxy.sh"
