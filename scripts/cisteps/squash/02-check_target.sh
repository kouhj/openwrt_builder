#!/bin/bash
# shellcheck disable=SC2034

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../lib/gaction.sh"

SKIP_TARGET=1
if [[ ( "${GITHUB_EVENT_NAME}" == "repository_dispatch" || "${GITHUB_EVENT_NAME}" == "deployment" ) && "${RD_TASK}" == "squash" && ( "${RD_TARGET}" == "all" || "${RD_TARGET}" == "${BUILD_TARGET}" ) ]]; then
    SKIP_TARGET=0
elif [[ "${GITHUB_EVENT_NAME}" == "schedule" ]]; then
    SKIP_TARGET=0
fi
persistent_env_set SKIP_TARGET
