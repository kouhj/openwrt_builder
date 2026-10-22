#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../host/docker.sh"

STRICT_PULL=1 pull_image "${BUILDER_IMAGE_ID_INC}"
