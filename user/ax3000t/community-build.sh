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
#   RD03V2_RESUME=1        continue a tree prepared by RD03V2_PREPARE_ONLY=1
#   RD03V2_EXTRA_PACKAGES  space separated extra packages (default: the same
#                          official-feed CLI/network tools the other targets use)
#   RD03V2_NO_EXTRA=1      do not add extra packages
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_WORK_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

CACHE_DIR="${HOST_WORK_DIR}/.cache/rd03v2"
OUT_DIR="${HOST_WORK_DIR}/openwrt_firmware/rd03v2"
BUILD_LOG="${CACHE_DIR}/build.log"

PORT_REPO_URL="${RD03V2_REPO_URL:-https://github.com/ADCDS/openwrt-xiaomi-ax3000t-rd03v2.git}"
BUILDER_IMAGE="${RD03V2_IMAGE:-kouhj/openwrt-buildenv:latest}"
BUILDER_CONTAINER="${RD03V2_CONTAINER:-rd03v2-builder}"
JOBS="${RD03V2_JOBS:-$(nproc)}"
TAG="${RD03V2_TAG:-DEV-$(date +%Y%m%d-%H%M)}"
PREPARE_ONLY="${RD03V2_PREPARE_ONLY:-0}"
RESUME="${RD03V2_RESUME:-0}"
# Extra packages are limited to the feeds the community tree already carries
# (packages/luci/routing/telephony/video). The custom kouhj/openappfilter feeds
# (ksoftethervpn, vlmcsd, oaf, ...) are not part of that tree.
DEFAULT_EXTRA_PACKAGES="bash vim tmux htop gawk coreutils-stat coreutils-tty less ack nmap tcpdump tcpreplay netcat bind-dig iperf3 ip6tables-nft iptables-mod-extra iptables-mod-nflog kmod-ipt-raw wireguard-tools luci-proto-wireguard openssh-client openssh-sftp-server python3-pip iw-full smartdns luci-app-smartdns luci-app-pbr pbr luci-app-nlbwmon ksoftethervpn-base ksoftethervpn-client ksoftethervpn-server vlmcsd luci-app-vlmcsd chnroutes luci-app-chnroutes config-script dnspod-script wireguard-script smartdns-list-update"
EXTRA_PACKAGES="${RD03V2_EXTRA_PACKAGES-${DEFAULT_EXTRA_PACKAGES}}"
if [ "${RD03V2_NO_EXTRA:-0}" = "1" ]; then
  EXTRA_PACKAGES=""
fi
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

docker_exec() { "${DOCKER[@]}" exec "$@"; }

log "RD03v2 community build (tag: ${TAG}, jobs: ${JOBS})"
mkdir -p "${CACHE_DIR}" "${OUT_DIR}"

# The builder container is stateless (the workspace is a bind mount), so
# recreate it on every run to keep the mounts and proxy environment in sync.
"${DOCKER[@]}" rm -f "${BUILDER_CONTAINER}" >/dev/null 2>&1 || true
log "Creating builder container ${BUILDER_CONTAINER} (${BUILDER_IMAGE})"
"${DOCKER[@]}" run -d --name "${BUILDER_CONTAINER}" --network host -u 0 \
  -e "http_proxy=${HTTP_PROXY_LOCAL}" -e "https_proxy=${HTTPS_PROXY_LOCAL}" \
  -v "${CACHE_DIR}:/workspace" -v "${OUT_DIR}:/out" \
  -v "${HOST_WORK_DIR}/kouhj_src:/workspace/kouhj_src:ro" \
  -v "${HOST_WORK_DIR}/user/ax3000t:/rd03v2-target:ro" -w /workspace \
  "${BUILDER_IMAGE}" sleep infinity >/dev/null

# The lab proxy re-signs TLS connections, so curl/wget need to skip certificate
# verification (the same ~/.curlrc and ~/.wgetrc that the local SDK flow uses).
log "Configuring proxy helpers in the builder container"
docker_exec -u 0 "${BUILDER_CONTAINER}" bash -c \
  "printf 'insecure\nproxy = %s\n' '${HTTP_PROXY_LOCAL}' > /root/.curlrc; \
   printf 'check_certificate = off\nuse_proxy = on\nhttp_proxy = %s\nhttps_proxy = %s\n' \
     '${HTTP_PROXY_LOCAL}' '${HTTPS_PROXY_LOCAL}' > /root/.wgetrc"

# Host tools the community build/verify scripts need but the builder image lacks.
# unsquashfs comes from the squashfs-tools package.
log "Installing required host tools in the builder container"
docker_exec -i -u 0 "${BUILDER_CONTAINER}" bash -s <<'EOS'
set -e
missing=""
for tool in cpio bc unsquashfs fdtget; do
  command -v "${tool}" >/dev/null 2>&1 || missing="${missing} ${tool}"
done
if [ -n "${missing}" ]; then
  pkgs=""
  for tool in ${missing}; do
    case "${tool}" in
      unsquashfs) pkgs="${pkgs} squashfs-tools" ;;
      fdtget) pkgs="${pkgs} device-tree-compiler" ;;
      *) pkgs="${pkgs} ${tool}" ;;
    esac
  done
  echo "Installing:${pkgs}"
  apt-get -qq update
  DEBIAN_FRONTEND=noninteractive apt-get -qq install -y ${pkgs}
fi
# The port's host-side tests need a recent busybox; Ubuntu 22.04 ships 1.30
# which fails many applet scenarios. Prefer the official static 1.35 build.
bb_ok=0
if command -v busybox >/dev/null 2>&1; then
  bb_ver=$(busybox 2>/dev/null | sed -n '1s/.*v\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')
  if [ -n "${bb_ver}" ]; then
    set -- ${bb_ver}
    if [ "$1" -gt 1 ] || { [ "$1" -eq 1 ] && [ "$2" -ge 35 ]; }; then
      bb_ok=1
    fi
  fi
fi
if [ "${bb_ok}" = 0 ]; then
  curl -fsSL --insecure -o /usr/local/bin/busybox \
    https://busybox.net/downloads/binaries/1.35.0-x86_64-linux-musl/busybox \
    && chmod +x /usr/local/bin/busybox \
    || true
  if ! /usr/local/bin/busybox true 2>/dev/null; then
    apt-get -qq update
    DEBIAN_FRONTEND=noninteractive apt-get -qq install -y busybox-static
  fi
fi
EOS

# mkrelease-v2 verifies the assembled release with tools/verify-artifacts.py,
# which imports install.py from $WS/xiaomi-openwrt-install.
log "Preparing helper checkouts"
docker_exec -i -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -s <<'EOS'
set -e
git config --global --add http.sslVerify false 2>/dev/null || true
if [ ! -d /workspace/xiaomi-openwrt-install/.git ]; then
  rm -rf /workspace/xiaomi-openwrt-install
  git clone -q --depth 1 https://github.com/ADCDS/xiaomi-openwrt-install.git /workspace/xiaomi-openwrt-install
fi
EOS

# The port's release tooling needs Python 3.11 (hashlib.file_digest); the
# builder image has Python 3.10. Apply a small compatibility patch in both
# fresh and resumed runs.
log "Applying Python 3.10 compatibility patch"
docker_exec -u 0 "${BUILDER_CONTAINER}" python3 /rd03v2-target/patch_py310.py /workspace/port

if [ "${RESUME}" = "1" ]; then
  log "Resuming the prepared build tree (RD03V2_RESUME=1)"
  docker_exec -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -c \
    '[ -d /workspace/port/openwrt-v2 ] || { echo "no prepared tree to resume" >&2; exit 1; }'
else
  log "Preparing workspace"
  docker_exec -i -u 0 -w /workspace -e "PORT_REPO_URL=${PORT_REPO_URL}" \
    "${BUILDER_CONTAINER}" bash -s <<'EOS'
set -e
git config --global --add http.sslVerify false 2>/dev/null || true
git config --global --add safe.directory /workspace/port 2>/dev/null || true
if [ ! -d port/.git ]; then
  git clone -q "${PORT_REPO_URL}" port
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
# build.sh refuses to reuse an existing tree; the download cache (dl-v2) and
# ccache stay, so only the git checkout has to be recreated.
rm -rf port/openwrt-v2
EOS

  log "Seeding upstream mirrors"
  docker_exec -i -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -s <<'EOS'
set -e
. /workspace/port/upstream.lock
# The port's build.sh fetches the complete history of its base tree (775k
# objects, hundreds of MB) which is very slow through a proxy. A shallow fetch
# of the pinned release commit is enough: build.sh skips the fetch when the
# commit is already present in the mirror.
seed_mirror() {
  local mirror="$1" url="$2" commit="$3"
  if [ -d "$mirror" ] && git -C "$mirror" cat-file -e "$commit^{commit}" 2>/dev/null; then
    return 0
  fi
  rm -rf "$mirror"
  git init -q --bare "$mirror"
  echo "Seeding $(basename "$mirror") from $url (shallow)"
  git -C "$mirror" fetch -q --depth 1 "$url" "+refs/tags/rd03v2/${RELEASE}:refs/tags/rd03v2/${RELEASE}"
  git -C "$mirror" cat-file -e "$commit^{commit}" 2>/dev/null || {
    echo "Cannot fetch $commit from $url" >&2
    return 1
  }
}
seed_mirror "${MIRROR}" "${URL}" "${COMMIT}"
# scripts/feeds clones the nss feed with "git clone --depth 1", and Git refuses
# to serve a shallow repository to another depth-limited clone. The nss repo is
# small, so keep a full mirror for it.
NSS_COMMIT=$(awk '$1 == "nss" {print $2}' /workspace/port/feeds.lock)
NSS_MIRROR_PATH=/workspace/mirrors/nss-packages.git
if ! git -C "$NSS_MIRROR_PATH" cat-file -e "$NSS_COMMIT^{commit}" 2>/dev/null || [ -f "$NSS_MIRROR_PATH/shallow" ]; then
  rm -rf "$NSS_MIRROR_PATH"
  git clone -q --bare "$NSS_URL" "$NSS_MIRROR_PATH"
  git -C "$NSS_MIRROR_PATH" cat-file -e "$NSS_COMMIT^{commit}" 2>/dev/null ||
    git -C "$NSS_MIRROR_PATH" fetch -q origin "+refs/tags/rd03v2/${RELEASE}:refs/tags/rd03v2/${RELEASE}"
fi
git -C "$NSS_MIRROR_PATH" update-ref refs/heads/ipq50xx-rebase "$NSS_COMMIT"
git -C "$NSS_MIRROR_PATH" symbolic-ref HEAD refs/heads/ipq50xx-rebase
EOS
fi

inject_extra_packages() {
  [ -n "${EXTRA_PACKAGES}" ] || return 0
  log "Adding extra packages: ${EXTRA_PACKAGES}"
  docker_exec -i -u 0 -w /workspace/port/openwrt-v2 \
    -e "EXTRA_PACKAGE_LIST=${EXTRA_PACKAGES}" \
    "${BUILDER_CONTAINER}" bash -s <<'EOS'
set -e
cd /workspace/port/openwrt-v2
# The kouhj packages (ksoftethervpn, vlmcsd, helper scripts, LuCI apps) are not
# part of the community tree's feeds; expose the local checkout as a src-link
# feed so scripts/feeds can install them like any other package.
if [ -d /workspace/kouhj_src ]; then
  [ -f feeds.conf ] || cp feeds.conf.default feeds.conf
  if ! grep -q '^src-link kouhj ' feeds.conf; then
    echo 'src-link kouhj /workspace/kouhj_src' >> feeds.conf
  fi
  ./scripts/feeds update kouhj >/dev/null 2>&1 || true
  ./scripts/feeds install ksoftethervpn vlmcsd luci-app-vlmcsd chnroutes \
    luci-app-chnroutes config-script dnspod-script wireguard-script \
    smartdns-list-update >/dev/null 2>&1 || true
  # ksoftethervpn-base depends on kmod-tun, but the community release policy
  # (config/image-must-have.txt) requires the base image to *lack* kmod-tun
  # because that module is only shipped in their package repository. Our image
  # intentionally ships it for the VPN, so drop that one negative assertion;
  # all other must/must-not rules stay enforced.
  if [ -f /workspace/port/config/image-must-have.txt ]; then
    sed -i '/^!kmod-tun$/d' /workspace/port/config/image-must-have.txt
  fi
fi
for pkg in ${EXTRA_PACKAGE_LIST}; do
  ./scripts/feeds install "${pkg}" >/dev/null 2>&1 || true
done
for pkg in ${EXTRA_PACKAGE_LIST}; do
  if grep -q "^CONFIG_PACKAGE_${pkg}=" .config; then
    sed -i -E "s/^CONFIG_PACKAGE_${pkg}=.*/CONFIG_PACKAGE_${pkg}=y/" .config
  else
    printf 'CONFIG_PACKAGE_%s=y\n' "${pkg}" >> .config
  fi
done
make defconfig > /workspace/extras-defconfig.log 2>&1 || {
  echo "make defconfig failed (extra packages)" >&2
  tail -30 /workspace/extras-defconfig.log >&2
  exit 1
}
echo "Configured extra packages:"
grep -E "^CONFIG_PACKAGE_(${EXTRA_PACKAGE_LIST// /|})=" .config | head -60 || true
EOS
}

if [ "${RESUME}" = "1" ]; then
  # The tree is already prepared: inject the extra packages and let
  # finish-build-v2 do the incremental build/verification/release.
  inject_extra_packages
  BUILD_DRIVER='./tools/finish-build-v2.sh /workspace/port/openwrt-v2'
elif [ -n "${EXTRA_PACKAGES}" ] && [ "${PREPARE_ONLY}" != "1" ]; then
  log "Preparing the build tree before adding extra packages"
  docker_exec -u 0 -e "TAG=${TAG}" -e "JOBS=${JOBS}" -e "PREPARE_ONLY=1" \
    -e "FORCE_UNSAFE_CONFIGURE=1" -w /workspace/port "${BUILDER_CONTAINER}" \
    bash -c "set -o pipefail; ./build.sh 2>&1 | tee /workspace/prepare.log"
  prep_rc=$?
  if [ "${prep_rc}" -ne 0 ]; then
    echo "Prepare stage failed (rc=${prep_rc}); see ${CACHE_DIR}/prepare.log" >&2
    exit "${prep_rc}"
  fi
  inject_extra_packages
  BUILD_DRIVER='./tools/finish-build-v2.sh /workspace/port/openwrt-v2'
else
  BUILD_DRIVER='./build.sh'
fi

log "Running community build (log: ${BUILD_LOG})"
set +e
docker_exec -u 0 -e "TAG=${TAG}" -e "JOBS=${JOBS}" -e "PREPARE_ONLY=${PREPARE_ONLY}" \
  -e "FORCE_UNSAFE_CONFIGURE=1" \
  -w /workspace/port "${BUILDER_CONTAINER}" \
  bash -c "set -o pipefail; ${BUILD_DRIVER} 2>&1 | tee /workspace/build.log"
build_rc=$?
set -e

if [ "${build_rc}" -ne 0 ]; then
  echo "Build failed (rc=${build_rc}); see ${CACHE_DIR}/build.log" >&2
  exit "${build_rc}"
fi

if [ "${PREPARE_ONLY}" = "1" ]; then
  inject_extra_packages
  log "PREPARE_ONLY=1: build tree prepared (resume with RD03V2_RESUME=1, tag ${TAG})"
  exit 0
fi

log "Assembling the release directory (mkrelease-v2)"
docker_exec -i -u 0 -w /workspace/port -e "RD03V2_RELEASE_TAG=${TAG}" "${BUILDER_CONTAINER}" bash -s <<EOS
set -e
rm -rf "rel-v2-\${RD03V2_RELEASE_TAG}"
tools/mkrelease-v2.sh --local \
  --expect-repo-url "https://adcds.github.io/openwrt-xiaomi-ax3000t-rd03v2/v2/\${RD03V2_RELEASE_TAG}/packages.adb" \
  "openwrt-v2"
EOS

log "Collecting release artifacts"
docker_exec -i -u 0 -w /workspace "${BUILDER_CONTAINER}" bash -s <<EOS
set -e
rm -rf /out/*
if [ ! -d "/workspace/port/rel-v2-${TAG}" ]; then
  echo "missing /workspace/port/rel-v2-${TAG}" >&2
  exit 1
fi
cp -a "/workspace/port/rel-v2-${TAG}"/. /out/
EOS
"${DOCKER[@]}" exec -u 0 "${BUILDER_CONTAINER}" chown -R "$(id -u):$(id -g)" /out

log "Artifacts in ${OUT_DIR}"
ls -la "${OUT_DIR}"
( cd "${OUT_DIR}" && sha256sum * 2>/dev/null || true )
