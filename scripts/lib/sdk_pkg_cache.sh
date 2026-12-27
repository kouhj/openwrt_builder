#!/bin/bash
# Per-package SDK build cache.
#
# After a package was compiled successfully by the SDK, pack the files that the
# build system needs to consider it "already built" into
#   <cache-root>/<target>/<pkg-dir>/<pkg-dir>_<version>_cache.tar.xz
# and unpack them into a fresh SDK directory next time, so dependencies such as
# libreadline/openssl/ncurses do not have to be compiled again.
#
# Cached per package (paths relative to the SDK directory):
#   build_dir/target-*/<pkg>*          build tree incl. .prepared/.configured/.built
#   staging_dir/target-*/packages/<pkg>.list   files the package staged for dependents
#   the staged files themselves (usr/include, usr/lib, ...)
#   staging_dir/target-*/stamp/.<pkg>_installed
#   staging_dir/target-*/pkginfo/<Package>.*   install metadata
#   bin/packages/*/*/<Package>*<Version>.apk   built binary package(s)
#
# Caveats:
#   - Only target packages are cached (host packages do not record their staged
#     files, so they cannot be recreated reliably).
#   - The cache is tied to the SDK version/configuration. If the package
#     configuration or its dependencies change, OpenWrt's hash-named stamps do
#     not match and the package is simply rebuilt (cache miss, no breakage).
#   - The cache is only used as a build-time accelerator; the binary package is
#     still taken from bin/packages (cached too), so `package/index` and the
#     ImageBuilder see the same files as after a normal build.
#
# Environment:
#   SDK_PKG_CACHE=0|1            enable/disable (default 0: ccache is the primary cache)
#   SDK_PKG_CACHE_REPO_DIR       cache directory or git clone (default
#                                ${BUILDER_WORK_DIR}/kbuilder/pkg_cache_repo)
#   SDK_PKG_CACHE_REPO_URL       git repo to clone/push (default
#                                https://github.com/kouhj/openwrt_build_cache.git)
#   SDK_PKG_CACHE_PUSH=0|1       push new/updated caches from the host (default 0)
#   SDK_PKG_CACHE_PACKAGES       space separated pkg-dir allowlist (default all)
#   SDK_PKG_CACHE_MAX_MB         split a cache tarball above this size (default 90)
#   SDK_PKG_CACHE_PART_MB        size of each split part (default 64)
#   SDK_PKG_CACHE_KEEP_VERSIONS  versions kept per package/target (default 3)

sdk_pkg_cache_enabled() {
  [ "x${SDK_PKG_CACHE:-0}" = "x1" ]
}

sdk_pkg_cache_repo_dir() {
  echo "${SDK_PKG_CACHE_REPO_DIR:-${BUILDER_WORK_DIR:-/home/builder}/kbuilder/pkg_cache_repo}"
}

# Clone the cache repository when it is missing, and fast-forward it when it is
# present. Runs inside the container: pulling a public repo needs no credentials.
sdk_pkg_cache_prepare_repo() {
  sdk_pkg_cache_enabled || return 0
  local repo
  repo="$(sdk_pkg_cache_repo_dir)"

  if [ -d "${repo}/.git" ]; then
    # A previous save may have pruned old versions without pushing; that leaves
    # tracked deletions behind and makes "git pull --ff-only" fail. The cache
    # files themselves are disposable, so restore the tracked tree first.
    git -C "${repo}" checkout -- . >/dev/null 2>&1 || true
    if git -C "${repo}" fetch -q 2>/dev/null; then
      # Local cache commits (not yet pushed) are normal: only fast-forward when
      # there is nothing local ahead of the remote.
      if [ "$(git -C "${repo}" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)" -eq 0 ]; then
        git -C "${repo}" merge --ff-only -q '@{u}' 2>/dev/null || true
      fi
    else
      echo "::warning::cannot fetch package cache repo ${repo}"
    fi
  elif [ -d "${repo}" ] && [ -n "$(ls -A "${repo}" 2>/dev/null)" ]; then
    : # plain directory cache, nothing to sync
  else
    local url="${SDK_PKG_CACHE_REPO_URL:-https://github.com/kouhj/openwrt_build_cache.git}"
    mkdir -p "$(dirname "${repo}")"
    git clone -q "${url}" "${repo}" 2>/dev/null || {
      echo "::warning::cannot clone package cache repo ${url}; using a local-only cache"
      mkdir -p "${repo}"
    }
  fi
}

# sdk_pkg_cache_version <packageinfo> <pkg-dir>  -> prints the package version
sdk_pkg_cache_version() {
  local info="$1" pkg="$2" version
  # .packageinfo is a sequence of records ended by a blank line; Source-Makefile
  # comes before Package/Version, so collect the whole record first.
  version="$(awk -v p="${pkg}" '
    /^Source-Makefile: / { sf = $0; next }
    /^Package: / { name = substr($0, 10); next }
    /^Version: / { ver = substr($0, 10); next }
    /^@@$/ {
      if (sf ~ ("(^|/)" p "/Makefile$")) { print ver; exit }
      name = ""; ver = ""; sf = ""
    }
  ' "${info}" 2>/dev/null)"
  [ -n "${version}" ] || version="unknown"
  echo "${version}"
}

# sdk_pkg_cache_gc <pkg-cache-dir>
# Keep the newest SDK_PKG_CACHE_KEEP_VERSIONS version groups; split parts belong
# to the group of the unsuffixed file name.
sdk_pkg_cache_gc() {
  local outdir="$1"
  local keep="${SDK_PKG_CACHE_KEEP_VERSIONS:-3}"
  [ -d "${outdir}" ] || return 0
  local -a groups=()
  mapfile -t groups < <(
    find "${outdir}" -maxdepth 1 -type f \
      \( -name '*_cache.tar.xz' -o -name '*_cache.tar.xz.part*' \) \
      -printf '%T@ %f\n' 2>/dev/null |
    awk '{ b = $2; sub(/\.part[0-9]+$/, "", b); if (($1 + 0) > t[b]) t[b] = $1 + 0 }
         END { for (b in t) print t[b], b }' |
    sort -rn |
    awk '{ $1 = ""; sub(/^ /, ""); print }'
  )
  local i
  for ((i = keep; i < ${#groups[@]}; i++)); do
    rm -f "${outdir}/${groups[$i]}" "${outdir}/${groups[$i]}".part* 2>/dev/null || true
  done
}

# sdk_pkg_cache_save <sdk-dir> <target>
sdk_pkg_cache_save() {
  sdk_pkg_cache_enabled || return 0
  local sdk="$1" target="$2"
  local repo info staging list pkg version outdir out
  local -a files
  local allow="${SDK_PKG_CACHE_PACKAGES:-}"

  repo="$(sdk_pkg_cache_repo_dir)"
  info="${sdk}/tmp/.packageinfo"
  if [ ! -f "${info}" ]; then
    echo "::warning::no ${info}; skipping package cache save"
    return 0
  fi

  for staging in "${sdk}"/staging_dir/target-*/; do
    [ -d "${staging}/packages" ] || continue
    for list in "${staging}"/packages/*.list; do
      [ -f "${list}" ] || continue
      pkg="$(basename "${list}" .list)"
      if [ -n "${allow}" ]; then
        case " ${allow} " in *" ${pkg} "*) ;; *) continue ;; esac
      fi
      # Our own feeds change often and are cheap to rebuild; the cache is for
      # the (mostly official) dependency packages.
      case "${pkg}" in
        ksoftethervpn*|vlmcsd*|chnroutes*|config-script*|dnspod-script*|wireguard-script*|smartdns-list-update*|luci-app-vlmcsd*|appfilter*|oaf*|luci-app-oaf*|luci-i18n-oaf*|kmod-oaf*) continue ;;
      esac

      version="$(sdk_pkg_cache_version "${info}" "${pkg}")"
      # Kernel-module packages use a placeholder in their version string; use
      # the real kernel version and strip characters that do not belong in a
      # file name.
      if [[ "${version}" == *"<LINUX_VERSION>"* ]]; then
        local kver
        kver="$(cat "${sdk}"/staging_dir/target-*/kernel.version 2>/dev/null | head -1)"
        kver="${kver%%~*}"
        version="${version//<LINUX_VERSION>/${kver:-unknown}}"
      fi
      version="$(printf '%s' "${version}" | tr -c 'A-Za-z0-9._~-' '_')"
      outdir="${repo}/${target}/${pkg}"
      out="${outdir}/${pkg}_${version}_cache.tar.xz"
      if [ -d "${outdir}" ]; then
        rm -f "${outdir}"/*_cache.tar.xz.tmp 2>/dev/null || true
      fi
      [ -f "${out}" ] && continue
      compgen -G "${out}.part*" >/dev/null 2>&1 && continue

      files=()
      local f bd name
      for bd in "${sdk}"/build_dir/target-*/"${pkg}" "${sdk}"/build_dir/target-*/"${pkg}"-*; do
        [ -e "${bd}" ] || continue
        files+=("${bd#"${sdk}"/}")
      done
      files+=("${list#"${sdk}"/}")
      while IFS= read -r f; do
        f="${f#./}"
        [ -n "${f}" ] || continue
        # The list also records directory entries; only tar actual files.
        if [ -f "${staging}${f}" ] || [ -L "${staging}${f}" ]; then
          files+=("staging_dir/$(basename "${staging}")/${f}")
        fi
      done < "${list}"
      for f in "${staging}"/stamp/."${pkg}"_installed; do
        [ -e "${f}" ] && files+=("${f#"${sdk}"/}")
      done
      while IFS= read -r name; do
        [ -n "${name}" ] || continue
        for f in "${staging}"/pkginfo/"${name}".*; do
          [ -e "${f}" ] && files+=("${f#"${sdk}"/}")
        done
        for f in "${sdk}"/bin/packages/*/*/"${name}"-*.apk; do
          [ -e "${f}" ] && files+=("${f#"${sdk}"/}")
        done
      done < <(awk -v p="${pkg}" '
        /^Source-Makefile: / { sf = $0; next }
        /^Package: / { name = substr($0, 10); next }
        /^@@$/ {
          if (sf ~ ("(^|/)" p "/Makefile$")) print name
          name = ""; sf = ""
        }
      ' "${info}")

      [ ${#files[@]} -gt 0 ] || continue
      mkdir -p "${outdir}"
      # Object/static/archive files are not needed to make the build system
      # accept the package as built, and they make big caches (openssl alone
      # used to exceed GitHub's 100 MB per-file limit).
      if tar -C "${sdk}" -cJf "${out}.tmp" \
           --exclude='*.o' --exclude='*.o.*' --exclude='*.a' \
           --exclude='*.lo' --exclude='*.la' --exclude='*.d' \
           "${files[@]}"; then
        local max_mb="${SDK_PKG_CACHE_MAX_MB:-90}"
        local part_mb="${SDK_PKG_CACHE_PART_MB:-64}"
        local size_bytes size_mb
        size_bytes="$(stat -c %s "${out}.tmp")"
        size_mb=$(( size_bytes / 1048576 ))
        if [ "${size_bytes}" -gt $(( max_mb * 1048576 )) ]; then
          # GitHub rejects files over 100 MB, so store big caches as parts.
          rm -f "${out}".part* 2>/dev/null || true
          if split -b "${part_mb}M" -d -a 3 "${out}.tmp" "${out}.part"; then
            rm -f "${out}.tmp"
            local nparts
            nparts="$(compgen -G "${out}.part*" | wc -l)"
            echo "package cache: saved ${target}/${pkg} (${version}, ${size_mb} MiB in ${nparts} parts)"
          else
            rm -f "${out}.tmp" "${out}".part* 2>/dev/null || true
            echo "::warning::package cache: failed to split ${target}/${pkg}"
          fi
        else
          mv -f "${out}.tmp" "${out}"
          echo "package cache: saved ${target}/${pkg} (${version}, $(du -h "${out}" | cut -f1))"
        fi
        sdk_pkg_cache_gc "${outdir}"
      else
        rm -f "${out}.tmp"
        echo "::warning::package cache: failed to pack ${target}/${pkg}"
      fi
    done
  done
}

# sdk_pkg_cache_restore <sdk-dir> <target>
sdk_pkg_cache_restore() {
  sdk_pkg_cache_enabled || return 0
  local sdk="$1" target="$2"
  local repo cache count=0
  repo="$(sdk_pkg_cache_repo_dir)"
  [ -d "${repo}/${target}" ] || return 0

  local -a bases=()
  mapfile -t bases < <(
    find "${repo}/${target}" -type f \
      \( -name '*_cache.tar.xz' -o -name '*_cache.tar.xz.part*' \) 2>/dev/null |
    sed -E 's/\.part[0-9]+$//' | sort -u
  )
  local base
  for base in "${bases[@]}"; do
    [ -n "${base}" ] || continue
    local -a parts=()
    mapfile -t parts < <(compgen -G "${base}.part*" 2>/dev/null | sort)
    if [ ${#parts[@]} -gt 0 ]; then
      if cat "${parts[@]}" | tar -C "${sdk}" -xJf - 2>/dev/null; then
        count=$((count + 1))
      else
        echo "::warning::package cache: failed to unpack ${base} (${#parts[@]} parts)"
      fi
    elif tar -C "${sdk}" -xJf "${base}" 2>/dev/null; then
      count=$((count + 1))
    else
      echo "::warning::package cache: failed to unpack ${base}"
    fi
  done
  if [ "${count}" -gt 0 ]; then
    # Extraction preserves the archived mtimes. The SDK sources/config are
    # newer, so some packages were still treated as stale and rebuilt. Refreshing
    # the restored stamps is safe: hashed stamp names (.configured_<hash> etc.)
    # are not touched, so a real configuration change still forces a rebuild.
    find "${sdk}"/build_dir/target-* -maxdepth 2 \
      \( -name '.built' -o -name '.built_check' -o -name '.configured_*' -o -name '.prepared_*' \) \
      -exec touch {} + 2>/dev/null || true
    find "${sdk}"/staging_dir/target-*/stamp -maxdepth 1 -name '.*_installed' -exec touch {} + 2>/dev/null || true
    find "${sdk}"/staging_dir/target-*/pkginfo -maxdepth 1 -type f -exec touch {} + 2>/dev/null || true
    echo "package cache: restored ${count} package(s) for ${target}"
  fi
}

# Host side: commit and push cache updates (needs credentials).
sdk_pkg_cache_publish() {
  local target="$1" repo
  sdk_pkg_cache_enabled || return 0
  [ "x${SDK_PKG_CACHE_PUSH:-0}" = "x1" ] || return 0
  repo="$(sdk_pkg_cache_repo_dir)"
  [ -d "${repo}/.git" ] || return 0

  if [ -z "$(git -C "${repo}" status --porcelain)" ]; then
    return 0
  fi
  git -C "${repo}" add -A
  git -C "${repo}" -c user.name="${GIT_AUTHOR_NAME:-openwrt-build-cache}" \
    -c user.email="${GIT_AUTHOR_EMAIL:-build-cache@localhost}" \
    commit -q -m "cache: ${target} $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if git -C "${repo}" push -q 2>/dev/null; then
    echo "package cache: pushed ${target}"
  else
    echo "::warning::package cache: push failed (credentials?)"
  fi
}
