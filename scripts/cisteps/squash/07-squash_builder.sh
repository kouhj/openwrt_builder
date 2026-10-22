#!/bin/bash

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck disable=SC1090
source "${SCRIPT_DIR}/../../host/docker.sh"

DK_LAYER_NUMBER_LIMIT=20 squash_image_when_necessary "${BUILDER_IMAGE_ID_INC}"
