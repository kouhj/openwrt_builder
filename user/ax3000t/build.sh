#!/bin/bash
# Build firmware for the Xiaomi AX3000T RD03v2 (Qualcomm IPQ5018 + QCN6122).
#
# Mainline OpenWrt does not support this hardware revision: the official
# xiaomi_mi-router-ax3000t profile in mediatek/filogic is the MediaTek MT7981
# "RD03" board. The official SDK/ImageBuilder pipeline can therefore only build
# an image for the MediaTek variant, so this target uses the community port
# instead:
#   https://github.com/ADCDS/openwrt-xiaomi-ax3000t-rd03v2
#
# The port is based on kuncy7/openwrt-nss-edma (kernel 6.18, Qualcomm NSS) and
# builds a complete image from source. The first build downloads several GB and
# takes a long time; later builds reuse .cache/rd03v2/{mirrors,dl-v2,ccache-v2}.
#
# Usage (from the repository root):
#   bash scripts/local/local_compile.sh -t ax3000t
#
# Environment overrides:
#   RD03V2_TAG             release tag (default: DEV-<date>-<time>)
#   RD03V2_JOBS            parallel make jobs (default: nproc)
#   RD03V2_REPO_URL        community port repository URL
#   RD03V2_IMAGE           builder docker image (default: kouhj/openwrt-buildenv:latest)
#   RD03V2_CONTAINER       builder container name (default: rd03v2-builder)
#   RD03V2_PREPARE_ONLY=1  stop after preparing the build tree (fast preflight)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

CACHE_DIR="${HOST_WORK_DIR}/.cache/rd03v2"
OUT_DIR="${HOST_WORK_DIR}/openwrt_firmware/rd03v2"
PORT_DIR="${CACHE_DIR}/port"
KEY_DIR="${CACHE_DIR}/keys/v2"
BUILD_LOG="${CACHE_DIR}/build.log"

PORT_REPO_URL="${RD03V2_REPO_URL:-https://github.com/ADCDS/openwrt-xiaomi-ax3000t-rd03v2.git}"
BUILDER_IMAGE="${RD03V2_IMAGE:-kouhj/openwrt-buildenv:latest}"
BUILDER_CONTAINER="${RD03V2_CONTAINER:-rd03v2-builder}"
JOBS="${RD03V2_JOBS:-$(nproc)}"
TAG="${RD03V2_TAG:-DEV-$(date +%Y%m%d-%H%M)}"
PREPARE_ONLY="${RD03V2_PREPARE_ONLY:-0}"
HTTP_PROXY_LOCAL="${http_proxy:-http://proxy.cid.lab:3128}"
HTTPS_PROXY_LOCAL="${https_proxy:-${HTTP_PROXY_LOCAL}}"

log() { echo "==> $*"; }

if docker version >/dev/null 2>&1; then
  DOCKER=(docker)
elif sudo -n docker version >/dev/null 2>&1; then
  DOCKER=(sudo -n docker)
else
  echo "docker is required to build this target" >&2
  exit 1
fi

docker_exec() {
  "${DOCKER[@]}" exec "$@"
}

log "RD03v2 community build (tag: ${TAG}, jobs: ${JOBS})"
mkdir -p "${CACHE_DIR}" "${OUT_DIR}"
# The builder container is stateless (workspace is a bind mount), so recreate it
# on every run to keep the mounts and proxy environment in sync.
"${DOCKER[@]}" rm -f "${BUILDER_CONTAINER}" >/dev/null 2>&1 || true
log "Creating builder container ${BUILDER_CONTAINER} (${BUILDER_IMAGE})"
"${DOCKER[@]}" run -d --name "${BUILDER_CONTAINER}" --network host -u 0 \
  -e "http_proxy=${HTTP_PROXY_LOCAL}" -e "https_proxy=${HTTPS_PROXY_LOCAL}" \
  -v "${CACHE_DIR}:/workspace" -v "${OUT_DIR}:/out" -w /workspace \
  "${BUILDER_IMAGE}" sleep infinity >/dev/null
"${DOCKER[@]}" start "${BUILDER_CONTAINER}" >/dev/null

log "Preparing workspace and builder dependencies"
docker_exec -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -lc '
set -e
git config --global --add http.sslVerify false 2>/dev/null || true
git config --global --add safe.directory /workspace/port 2>/dev/null || true
if [ ! -d port/.git ]; then
  git clone -q "'"${PORT_REPO_URL}"'" port
else
  git -C port fetch -q --depth 1 origin main
  git -C port checkout -q FETCH_HEAD
  git -C port reset -q --hard
fi
mkdir -p keys/v2
if [ ! -f keys/v2/private-key.pem ]; then
  echo "Generating a local package signing key (not the upstream project key)"
  openssl ecparam -genkey -name prime256v1 -noout -out keys/v2/private-key.pem
  chmod 600 keys/v2/private-key.pem
  openssl ec -in keys/v2/private-key.pem -pubout -out keys/v2/public-key.pem 2>/dev/null
fi
# build.sh refuses to run unless the tree carries the matching public key
cp -f keys/v2/public-key.pem port/keys/public-key.pem
# OpenWrt needs these host tools (missing from the builder image)
missing=""
for tool in cpio bc; do
  command -v "${tool}" >/dev/null 2>&1 || missing="${missing} ${tool}"
done
if [ -n "${missing}" ]; then
  echo "Installing missing host tools:${missing}"
  apt-get -qq update
  DEBIAN_FRONTEND=noninteractive apt-get -qq install -y ${missing}
fi
# build.sh refuses to reuse an existing tree; the download cache (dl-v2) and
# ccache stay, so only the git checkout has to be recreated.
rm -rf port/openwrt-v2
' || { echo "Failed to prepare the build workspace" >&2; exit 1; }

log "Running community build (log: ${BUILD_LOG})"
set +e
docker_exec -u 0 -e "TAG=${TAG}" -e "JOBS=${JOBS}" -e "PREPARE_ONLY=${PREPARE_ONLY}" \
  -w /workspace/port "${BUILDER_CONTAINER}" \
  bash -lc './build.sh 2>&1 | tee /workspace/build.log'
build_rc=$?
set -e

if [ "${build_rc}" -ne 0 ]; then
  echo "Build failed (rc=${build_rc}); see ${BUILD_LOG}" >&2
  exit "${build_rc}"
fi

if [ "${PREPARE_ONLY}" = "1" ]; then
  log "PREPARE_ONLY=1: build tree is prepared, skipping artifact collection"
  exit 0
fi

log "Collecting release artifacts"
docker_exec -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -lc '
set -e
rm -rf /out/*
if [ -d "/workspace/port/rel-v2-'"${TAG}"'" ]; then
  cp -a "/workspace/port/rel-v2-'"${TAG}"'"/. /out/
else
  echo "No rel-v2-'"${TAG}"' directory; keeping build output in the workspace" >&2
  exit 1
fi
'
"${DOCKER[@]}" exec -u 0 "${BUILDER_CONTAINER}" chown -R "$(id -u):$(id -g)" /out

log "Artifacts in ${OUT_DIR}"
ls -la "${OUT_DIR}"
( cd "${OUT_DIR}" && sha256sum * 2>/dev/null || true )
