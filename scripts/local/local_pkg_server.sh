#!/bin/bash
# Serve the local OpenWrt package mirror over HTTP.
#
# The mirror is a normal directory tree that mimics downloads.openwrt.org:
#   <root>/ax3000t/releases/<release>/targets/<board>/<subtarget>/...
#   <root>/ax3000t/releases/<release>/packages/<arch>/<feed>/...
# so a target's settings.ini can set:
#   PRE_BUILT_PACKAGES_SITE_URL="http://<host-ip>:<port>/ax3000t"
#
# Usage:
#   scripts/local/local_pkg_server.sh start|stop|restart|status|url
#
# Environment:
#   OPENWRT_LOCAL_MIRROR_ROOT  default /mnt/vfs/openwrt
#   OPENWRT_LOCAL_PKG_PORT     default 8080
#   OPENWRT_LOCAL_PKG_BIND     default 0.0.0.0
#
# The server is a plain Python http.server (no dependencies, directory listings
# enabled). It is installed as a systemd unit when systemd and passwordless sudo
# are available; otherwise it runs as a nohup background process with a pidfile.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ROOT="${OPENWRT_LOCAL_MIRROR_ROOT:-}"
if [ -z "${ROOT}" ]; then
  # target-agnostic default: first existing mirror root, then a repo-local dir
  for candidate in /mnt/vfs/openwrt "${REPO_ROOT}/.cache/mirror" "${HOME:-/tmp}/openwrt-mirror"; do
    if [ -d "${candidate}" ]; then ROOT="${candidate}"; break; fi
  done
fi
ROOT="${ROOT:-${REPO_ROOT}/.cache/mirror}"
PORT="${OPENWRT_LOCAL_PKG_PORT:-8080}"
BIND="${OPENWRT_LOCAL_PKG_BIND:-0.0.0.0}"
PIDFILE="${ROOT}/.pkg-server.pid"
LOG="${ROOT}/.pkg-server.log"
UNIT="openwrt-local-pkg.service"
PYTHON="/usr/bin/python3"

log() { echo "[pkg-server] $*"; }
die() { echo "[pkg-server] ERROR: $*" >&2; exit 1; }

has_systemd() { command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; }
sudo_ok() { [ "$(id -u)" -eq 0 ] || sudo -n true >/dev/null 2>&1; }

host_ip() {
  # The build containers use the default bridge network, so they reach the host
  # through one of its addresses, never through 127.0.0.1.
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}'
}

start_systemd() {
  sudo -n tee "/etc/systemd/system/${UNIT}" >/dev/null <<EOF
[Unit]
Description=Local OpenWrt package mirror (downloads.openwrt.org layout)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${PYTHON} -m http.server ${PORT} --bind ${BIND} --directory ${ROOT}
Restart=on-failure
RestartSec=2
User=$(id -un)
Group=$(id -gn)

[Install]
WantedBy=multi-user.target
EOF
  sudo -n systemctl daemon-reload
  sudo -n systemctl enable "${UNIT}"
  sudo -n systemctl restart "${UNIT}"
}

start_nohup() {
  [ -d "${ROOT}" ] || { log "creating ${ROOT}"; mkdir -p "${ROOT}"; }
  if [ -f "${PIDFILE}" ] && kill -0 "$(cat "${PIDFILE}")" 2>/dev/null; then
    log "already running (pid $(cat "${PIDFILE}"))"
    return 0
  fi
  nohup "${PYTHON}" -m http.server "${PORT}" --bind "${BIND}" --directory "${ROOT}" \
    >"${LOG}" 2>&1 &
  echo $! > "${PIDFILE}"
  sleep 1
  if ! kill -0 "$(cat "${PIDFILE}")" 2>/dev/null; then
    die "failed to start; see ${LOG}"
  fi
  log "started (pid $(cat "${PIDFILE}"))"
}

case "${1:-start}" in
  start)
    [ -d "${ROOT}" ] || die "mirror root ${ROOT} does not exist (run the publish script first, or create it)"
    if has_systemd && sudo_ok; then
      start_systemd
      log "systemd unit ${UNIT} active"
    else
      start_nohup
    fi
    "${0}" status
    ;;
  stop)
    if has_systemd && sudo_ok && systemctl list-unit-files "${UNIT}" >/dev/null 2>&1; then
      sudo -n systemctl disable --now "${UNIT}" 2>/dev/null || true
    fi
    if [ -f "${PIDFILE}" ]; then
      pid="$(cat "${PIDFILE}")"
      kill "${pid}" 2>/dev/null || true
      rm -f "${PIDFILE}"
      log "stopped pid ${pid}"
    fi
    ;;
  restart)
    "${0}" stop || true
    "${0}" start
    ;;
  status)
    if has_systemd && sudo_ok && systemctl is-active --quiet "${UNIT}"; then
      log "active (systemd ${UNIT}); root=${ROOT} port=${PORT}"
    elif [ -f "${PIDFILE}" ] && kill -0 "$(cat "${PIDFILE}")" 2>/dev/null; then
      log "active (pid $(cat "${PIDFILE}")); root=${ROOT} port=${PORT}"
    elif ss -ltn 2>/dev/null | grep -q ":${PORT} "; then
      log "port ${PORT} is listening (unknown owner)"
    else
      log "inactive"
      exit 1
    fi
    "${0}" url
    ;;
  url)
    ip="$(host_ip || true)"
    [ -n "${ip}" ] || ip="<host-ip>"
    echo "http://${ip}:${PORT}"
    ;;
  *)
    sed -n '2,25p' "$0"
    exit 1
    ;;
esac
