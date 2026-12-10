#!/bin/bash
# Save the built rust/host toolchain to the R2 cache.
# Called twice from Auto-Package.yml: once right after the cache-miss
# pre-build (so the cache seeds even if the full compile later times
# out) and once after Compile as a backstop.
# Required env: RUST_CACHE_KEY, R2_BUCKET, SDK_VER, TARGET.
# Run from the workspace root (openwrt/ is a subdirectory).
set -euo pipefail
# In seed mode an incomplete install is a hard failure: the whole point
# of the seed run is to produce a cache, so silently saving nothing
# must fail the job instead of letting Verify print a false green.
if [ "${SEED_ONLY:-false}" = "true" ]; then
  fail_incomplete() { echo "$1"; exit 1; }
else
  fail_incomplete() { echo "$1"; exit 0; }
fi
# rust Host/Install uses --prefix=$(STAGING_DIR)/host, and in this SDK
# STAGING_DIR is staging_dir/target-<arch>_<libc>, NOT staging_dir/host
# (proven 2026-12-10: rustc 1.94.1 installed fine to
# staging_dir/target-x86_64_musl/host while every check looked at
# staging_dir/host). Derive the real dir; one target per matrix job,
# so the glob matches exactly one directory.
HOST_DIR=""
for d in "$PWD"/openwrt/staging_dir/target-*/host; do
  [ -d "$d" ] && HOST_DIR="$d" && break
done
if [ -z "$HOST_DIR" ]; then
  fail_incomplete "rust/host install dir not found under openwrt/staging_dir/target-*/host"
fi
if [ ! -f openwrt/staging_dir/hostpkg/stamp/.rust_installed ]; then
  fail_incomplete "rust/host not installed yet, nothing to save (${RUST_CACHE_KEY})"
fi
if [ ! -x "$HOST_DIR/bin/rustc" ] || ! ls "$HOST_DIR"/lib/rustlib/manifest-* >/dev/null 2>&1; then
  fail_incomplete "rust/host install incomplete (no rustc/manifest), nothing to save (${RUST_CACHE_KEY})"
fi
mkdir -p _rust_host_cache
grep -h '^file:' "$HOST_DIR"/lib/rustlib/manifest-* \
  | sed -e 's|^file:||' -e "s|^$HOST_DIR/||" \
  | sort -u \
  | while IFS= read -r f; do
      case "$f" in lib/rustlib/*) continue ;; esac
      if [ -e "$HOST_DIR/$f" ] || [ -L "$HOST_DIR/$f" ]; then
        printf '%s\n' "$f"
      fi
    done > /tmp/rust_files.list
tar -C "$HOST_DIR" --zstd -cf _rust_host_cache/rust-host.tar.zst -T /tmp/rust_files.list lib/rustlib
rm -f /tmp/rust_files.list
(
  cd openwrt
  shopt -s nullglob
  # Literal stamp paths must be existence-filtered: nullglob only drops
  # unmatched globs, and tar dies on a missing literal path.
  stamps=()
  for s in build_dir/target-*/host/rustc-*/.prepared* build_dir/target-*/host/rustc-*/.configured build_dir/target-*/host/rustc-*/.built staging_dir/hostpkg/stamp/.rust_installed; do
    [ -e "$s" ] && stamps+=( "$s" )
  done
  if [ ${#stamps[@]} -gt 0 ]; then
    tar -cf "$OLDPWD/_rust_host_cache/rust-stamps.tar" "${stamps[@]}"
  fi
)
ls -lh _rust_host_cache/
r2_base="r2:${R2_BUCKET}/toolchain-cache"
rclone copy _rust_host_cache/ "${r2_base}/${RUST_CACHE_KEY}/" --checksum
echo "Saved rust/host cache to R2 (${RUST_CACHE_KEY})"
# Prune older rust/host caches for the same (sdk, target) so R2 stays lean.
prefix="rust-host-v1-${SDK_VER}-${TARGET}-"
for old in $(rclone lsf "${r2_base}/" --dirs-only 2>/dev/null | sed 's:/$::' || true); do
  case "$old" in
    "${prefix}"*)
      [ "$old" = "$RUST_CACHE_KEY" ] || rclone purge "${r2_base}/${old}" || true
      ;;
  esac
done
rm -rf _rust_host_cache
