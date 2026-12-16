#!/bin/bash
# Restore pre-built rust/host toolchain from Cloudflare R2 cache and
# synthesize OpenWrt build stamps matching THIS runner's feeds/packages/lang/rust
# file mtimes (OpenWrt's find_md5 hashes path + mtime into HOST_STAMP_PREPARED,
# so stamps saved from another runner never match and caused 1.5-2h full rustc
# rebuilds on every shard).
# Required env: R2_CACHE_ENABLED, R2_BUCKET, SDK_VER, TARGET, GITHUB_OUTPUT.
# Run from the workspace root (openwrt/ is a subdirectory).
set -euo pipefail

if [ ! -d openwrt/feeds/packages/lang/rust ]; then
  echo "key=" >> "$GITHUB_OUTPUT"
  echo "hit=false" >> "$GITHUB_OUTPUT"
  exit 0
fi

rhash=$(find openwrt/feeds/packages/lang/rust -type f | sort | xargs sha256sum | sha256sum | awk '{print $1}')
key="rust-host-v1-${SDK_VER}-${TARGET}-${rhash:0:16}"
echo "key=${key}" >> "$GITHUB_OUTPUT"

hit="false"
if [ "${R2_CACHE_ENABLED:-}" = "true" ]; then
  r2_dir="r2:${R2_BUCKET}/toolchain-cache/${key}"

  # Ask OpenWrt's own Makefile for the exact STAGING_DIR and stamp paths on this runner.
  # Match top-level Makefile exports (LC_ALL=C LANG=C TZ=UTC) and pass BUILD_SUBDIR=package/...
  # on the make command line so rules.mk sets IS_PACKAGE_BUILD=1 (staging_dir/hostpkg/stamp)
  # and find_md5 sort order matches real package builds identically.
  mapfile -t rust_vals < <(
    cd openwrt && \
    LC_ALL=C LANG=C TZ=UTC TOPDIR="$PWD" SDK=1 PATH="$PWD/staging_dir/host/bin:$PATH" \
      make -s -r -C feeds/packages/lang/rust \
        BUILD_SUBDIR=package/feeds/packages/rust \
        val.STAGING_DIR \
        val.HOST_STAMP_PREPARED \
        val.HOST_STAMP_CONFIGURED \
        val.HOST_STAMP_BUILT \
        val.HOST_STAMP_INSTALLED
  )

  staging_dir="${rust_vals[0]:-}"
  stamp_prepared="${rust_vals[1]:-}"
  stamp_configured="${rust_vals[2]:-}"
  stamp_built="${rust_vals[3]:-}"
  stamp_installed="${rust_vals[4]:-}"

  if [ -n "$staging_dir" ]; then
    rust_host_dir="${staging_dir}/host"
  else
    rust_host_dir=""
    for d in openwrt/staging_dir/target-*/host; do [ -d "$d" ] && rust_host_dir="$d" && break; done
    [ -n "$rust_host_dir" ] || rust_host_dir="openwrt/staging_dir/target-${TARGET}_musl/host"
  fi

  mkdir -p _rust_host_cache "$rust_host_dir"
  if rclone copyto --error-on-no-transfer "${r2_dir}/rust-host.tar.zst" _rust_host_cache/rust-host.tar.zst \
     && [ -s _rust_host_cache/rust-host.tar.zst ]; then
    if tar -C "$rust_host_dir" --zstd -xf _rust_host_cache/rust-host.tar.zst \
       && [ -x "$rust_host_dir/bin/rustc" ] && "$rust_host_dir/bin/rustc" --version \
       && [[ "$stamp_prepared" == /* && "$stamp_configured" == /* && "$stamp_built" == /* && "$stamp_installed" == /* ]]; then
      host_build_dir="$(dirname "$stamp_prepared")"
      rm -rf "$host_build_dir"
      mkdir -p "$host_build_dir" "$(dirname "$stamp_installed")"
      # Ensure dl/rustc-*-src.tar.xz exists BEFORE touching HOST_STAMP_PREPARED:
      # include/download.mk makes HOST_STAMP_PREPARED depend on $(DL_DIR)/$(PKG_SOURCE)
      # and checks its sha256, so a missing tarball triggers a re-download whose newer
      # mtime invalidates HOST_STAMP_PREPARED and forces a full 2h rustc rebuild.
      (cd openwrt && make package/feeds/packages/rust/download)
      # Wait 1s so stamps are strictly newer than feeds/packages/lang/rust and dl/*.tar.xz.
      sleep 1
      touch "$stamp_prepared"
      touch "$stamp_configured"
      touch "$stamp_built"
      touch "$stamp_installed"
      # Self-verify against OpenWrt's top-level make: must no-op cleanly within 30s.
      if (cd openwrt && timeout 30 make package/feeds/packages/rust/host/compile V=s); then
        hit="true"
        echo "Restored rust/host from R2 cache (${key}) and verified no-op host-compile:"
        echo "  prepared:  ${stamp_prepared}"
        echo "  installed: ${stamp_installed}"
      else
        echo "WARNING: rust/host no-op verification failed, falling back to full build"
        rm -rf "$host_build_dir" "$stamp_installed"
      fi
    else
      echo "WARNING: cached rust/host restore or stamp resolution failed, falling back to full build"
      rm -rf openwrt/build_dir/target-*/host/rustc-* openwrt/staging_dir/hostpkg/stamp/.rust_installed
    fi
  else
    echo "No R2 rust/host cache for ${key}"
  fi
  rm -rf _rust_host_cache
fi

echo "hit=${hit}" >> "$GITHUB_OUTPUT"
