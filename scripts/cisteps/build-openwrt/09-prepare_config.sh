#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../host/docker.sh"

docker_exec "${BUILDER_CONTAINER_ID}" "${BUILDER_WORK_DIR}/scripts/config.sh"
if [ "x${OPT_UPLOAD_CONFIG}" = "x1" ] && [ "x${TEST}" != "x1" ]; then
  set +eo pipefail
  TERMBIN_URL="$( docker_exec -w "${OPENWRT_CUR_DIR}" "${BUILDER_CONTAINER_ID}" "${OPENWRT_CUR_DIR}/scripts/diffconfig.sh" | nc termbin.com 9999 | tr -d '\0')"
  echo "Your config.diff can be downloaded at: ${TERMBIN_URL}"
fi
