#!/bin/bash

#=================================================
# https://github.com/tete1030/openwrt-fastbuild-actions
# Description: FAST building OpenWrt with Github Actions and Docker!
# Lisence: MIT
# Author: Texot
#=================================================

set -eo pipefail

link_bin() {
  local BIN_DIR="${OPENWRT_COMPILE_DIR}/bin"
  local BIN_MOUNT_POINT="${BUILDER_BIN_DIR}"

  if mountpoint "${BIN_MOUNT_POINT}" ; then
    if [[ ! -L "${BIN_DIR}" || ! -d "${BIN_DIR}" || "$(readlink "${BIN_DIR}")" != "${BIN_MOUNT_POINT}" ]]; then
      echo "'bin' link does not exist, creating"
      rm -rf "${BIN_DIR}" || true
      ln -sf "${BIN_MOUNT_POINT}" "${BIN_DIR}"
    fi
  else
    echo "::error::'${BIN_MOUNT_POINT}' not mounted!" >&2
    exit 1
  fi
}

if [ -z "${OPENWRT_COMPILE_DIR}" ] || [ -z "${OPENWRT_CUR_DIR}" ] || [ -z "${OPENWRT_SOURCE_DIR}" ]; then
  echo "::error::'OPENWRT_COMPILE_DIR', 'OPENWRT_CUR_DIR' or 'OPENWRT_SOURCE_DIR' is empty" >&2
  exit 1
fi

if [ -z "${REPO_URL}" ] || [ -z "${REPO_BRANCH}" ]; then
  echo "::error::'REPO_URL' or 'REPO_BRANCH' is empty" >&2
  exit 1
fi

if [ "x${TEST}" = "x1" ]; then
  mkdir -p "${OPENWRT_COMPILE_DIR}" || true
  link_bin
  exit 0
fi

# A prebuilt-SDK/IB build only needs the source tree as a scratch directory for
# the profile files and patches; cloning upstream feeds is pure overhead.
if [ "x${SDK_PREBUILT:-0}" = "x1" ]; then
  mkdir -p "${OPENWRT_CUR_DIR}"
  link_bin
  exit 0
fi

# A local bare repository (file://) is usually owned by a different user than
# the one building inside the container (root). Git refuses to read it as a
# "dubious ownership" repository, so whitelist this exact path first.
if [ "x${REPO_URL#file://}" != "x${REPO_URL}" ]; then
  git config --global --add safe.directory "${REPO_URL#file://}" || true
fi

# The following will reset all non-building changes,
# including some not managed by git, preseve timestamps
# of unchanged files (even if their timestamp changed)
# and make changed files' timestamps most recent
echo -e "OPENWRT_CUR_DIR=${OPENWRT_CUR_DIR}\nOPENWRT_COMPILE_DIR=$OPENWRT_COMPILE_DIR\nOPT_UPDATE_REPO=$OPT_UPDATE_REPO"

# The SDK/ImageBuilder tarballs are downloaded for REPO_VERSION (e.g. 25.12.6),
# but the source tree was checked out on REPO_BRANCH (usually master). Its
# package versions then move with master, so the version-keyed package cache
# never matches and dependency libraries are rebuilt on every run. Pin the
# source tree to the release tag the SDK/IB belong to.
_pin_tag=""
if [ -n "${REPO_VERSION}" ] && [ "x${REPO_PIN_VERSION:-1}" != "x0" ] \
   && printf '%s' "${REPO_VERSION}" | grep -qE '^[0-9]+\.[0-9]+'; then
  _pin_tag="v${REPO_VERSION}"
fi

if [ "x${OPENWRT_CUR_DIR}" != "x${OPENWRT_COMPILE_DIR}" ] && [ -d "${OPENWRT_COMPILE_DIR}/.git" ] && [ "x${OPT_UPDATE_REPO}" != "x1" ]; then
  git clone "${OPENWRT_COMPILE_DIR}" "${OPENWRT_CUR_DIR}"
  git -C "${OPENWRT_CUR_DIR}" remote set-url origin "${REPO_URL}"
  git -C "${OPENWRT_CUR_DIR}" fetch
  git -C "${OPENWRT_CUR_DIR}" checkout "${REPO_BRANCH}"
else
  if [ -d "${OPENWRT_CUR_DIR}/.git" ] && git -C "${OPENWRT_CUR_DIR}" rev-parse --verify HEAD >/dev/null 2>&1; then
    if [ -n "${_pin_tag}" ]; then
      # The pinned checkout is a detached tag, so "git pull" fails with
      # "You are not currently on a branch". The tag is immutable; just make
      # sure the ref exists and let the pin step below check it out.
      git -C "${OPENWRT_CUR_DIR}" fetch -q origin "refs/tags/${_pin_tag}:refs/tags/${_pin_tag}" 2>/dev/null || true
    else
      git -C "${OPENWRT_CUR_DIR}" pull
    fi
  else
    # A full OpenWrt clone carries years of history (hundreds of MiB); over
    # the lab proxy it takes hours and often dies with curl 18 / early EOF.
    # The build only needs one release commit, so clone shallowly and retry.
    # When REPO_VERSION is a release, check out its tag directly instead of
    # downloading REPO_BRANCH first and then fetching the tag separately.
    _clone_ok=0
    for _attempt in 1 2 3; do
      rm -rf "${OPENWRT_CUR_DIR}"
      if [ -n "${_pin_tag}" ]; then
        if git clone --depth 1 --branch "${_pin_tag}" "${REPO_URL}" "${OPENWRT_CUR_DIR}"; then _clone_ok=1; break; fi
      else
        if git clone --depth 1 --branch "${REPO_BRANCH}" "${REPO_URL}" "${OPENWRT_CUR_DIR}"; then _clone_ok=1; break; fi
      fi
      echo "::warning::OpenWrt source clone failed (attempt ${_attempt}/3); retrying" >&2
      sleep 5
    done
    if [ "${_clone_ok}" != "1" ]; then
      echo "::error::failed to clone OpenWrt source ${REPO_URL} (${_pin_tag:-${REPO_BRANCH}})" >&2
      exit 1
    fi
  fi
fi

if [ -n "${_pin_tag}" ]; then
  if ! git -C "${OPENWRT_CUR_DIR}" rev-parse -q --verify "refs/tags/${_pin_tag}^{commit}" >/dev/null 2>&1; then
    git -C "${OPENWRT_CUR_DIR}" fetch -q origin "refs/tags/${_pin_tag}:refs/tags/${_pin_tag}" 2>/dev/null || true
  fi
  if git -C "${OPENWRT_CUR_DIR}" rev-parse -q --verify "refs/tags/${_pin_tag}^{commit}" >/dev/null 2>&1; then
    echo "Pinning OpenWrt source to ${_pin_tag} (SDK/IB release)"
    git -C "${OPENWRT_CUR_DIR}" checkout -q -f "${_pin_tag}"
  else
    echo "::warning::release tag ${_pin_tag} not found; staying on ${REPO_BRANCH}"
  fi
fi

link_bin
