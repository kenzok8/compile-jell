#!/bin/bash
# Merge existing Cloudflare R2 feed packages with this run's newly built
# packages before building the final Packages.gz (24.10) or packages.adb (25.12),
# so incremental builds never shrink the published feed index and superseded old
# package versions are listed in _superseded.txt for safe targeted cleanup.
#
# Required env: SDK_VER, TARGET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY,
#               R2_BUCKET, R2_ENDPOINT.
# Expects: packages/ (newly built *.ipk or *.apk); for 25.12 also host-tools/.apk.bin
#          and lib/ + host-tools/lib/.
# Outputs: updates packages/Packages + packages/Packages.gz (24.10) or
#          packages/packages.adb (25.12) in-place with the complete merged index,
#          and writes _superseded.txt (old R2 filenames replaced by newer builds).
set -euo pipefail

: > _superseded.txt

if [ "${SDK_VER}" = "25.12" ]; then
  ext="apk"
else
  ext="ipk"
fi

new_count=$(find packages -maxdepth 1 -type f -name "*.${ext}" 2>/dev/null | wc -l)
if [ "$new_count" -eq 0 ]; then
  echo "No newly built *.${ext} files in packages/, skipping R2 feed merge"
  exit 0
fi

if [ -z "${R2_ACCESS_KEY_ID:-}" ] || [ -z "${R2_SECRET_ACCESS_KEY:-}" ] || [ -z "${R2_BUCKET:-}" ] || [ -z "${R2_ENDPOINT:-}" ]; then
  echo "WARNING: R2 credentials incomplete, keeping local shard-only index"
  exit 0
fi

if ! command -v rclone >/dev/null 2>&1; then
  curl -fsSL https://rclone.org/install.sh | sudo bash
fi

mkdir -p ~/.config/rclone
cat > ~/.config/rclone/rclone.conf <<EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = ${R2_ACCESS_KEY_ID}
secret_access_key = ${R2_SECRET_ACCESS_KEY}
endpoint = ${R2_ENDPOINT}
acl = private
no_check_bucket = true
EOF

REMOTE="r2:${R2_BUCKET}/openwrt-feed/jell/${SDK_VER}/${TARGET}"
rm -rf _r2_existing _merged _r2_list.tsv
mkdir -p _r2_existing _merged

# List existing remote package files with server modtimes for duplicate tie-breaking.
rclone lsf "$REMOTE" --files-only --fast-list --include "*.${ext}" \
  --use-server-modtime --format pt --separator "$(printf '\t')" > _r2_list.tsv || true

remote_pkg_count=$(grep -c . _r2_list.tsv || true)
echo "R2 ${SDK_VER}/${TARGET} currently has ${remote_pkg_count} *.${ext} file(s); this run built ${new_count}"

if [ "$remote_pkg_count" -eq 0 ]; then
  echo "No existing *.${ext} files on R2 (first publish), keeping freshly built index"
  exit 0
fi

echo "Downloading existing *.${ext} files from R2 for complete index merge..."
rclone copy "$REMOTE" _r2_existing/ --include "*.${ext}" --fast-list --transfers 24 --checkers 32

dl_count=$(find _r2_existing -maxdepth 1 -type f -name "*.${ext}" | wc -l)
if [ "$dl_count" -lt "$remote_pkg_count" ]; then
  echo "ERROR: downloaded only ${dl_count}/${remote_pkg_count} *.${ext} files from R2; refusing to risk shrinking index" >&2
  exit 1
fi

if [ "$ext" = "ipk" ]; then
  python3 - <<'PY'
import os, shutil, sys

mtimes = {}
with open("_r2_list.tsv") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t", 1)
        mtimes[parts[0]] = parts[1] if len(parts) > 1 else ""

new_files = sorted(f for f in os.listdir("packages") if f.endswith(".ipk"))
new_by_name = {f.split("_", 1)[0]: f for f in new_files}
new_set = set(new_files)

r2_files = sorted(f for f in os.listdir("_r2_existing") if f.endswith(".ipk"))
r2_groups = {}
for f in r2_files:
    name = f.split("_", 1)[0]
    r2_groups.setdefault(name, []).append(f)

superseded = []
kept_r2 = 0
for name, flist in sorted(r2_groups.items()):
    if name in new_by_name:
        for old_f in flist:
            if old_f not in new_set:
                superseded.append(old_f)
    else:
        # Keep the newest mtime if R2 already accumulated multiple versions.
        flist.sort(key=lambda fn: (mtimes.get(fn, ""), fn))
        winner = flist[-1]
        for old_f in flist[:-1]:
            superseded.append(old_f)
        os.link(os.path.join("_r2_existing", winner), os.path.join("_merged", winner))
        kept_r2 += 1

for f in new_files:
    os.link(os.path.join("packages", f), os.path.join("_merged", f))

merged_count = kept_r2 + len(new_files)
r2_unique = len(r2_groups)
print(f"ipk merge: r2_unique={r2_unique}, kept_r2={kept_r2}, new={len(new_files)}, merged={merged_count}, superseded={len(superseded)}")
if merged_count < r2_unique:
    sys.stderr.write(f"ERROR: merged ipk count ({merged_count}) < r2_unique ({r2_unique})\n")
    sys.exit(1)

with open("_superseded.txt", "w") as out:
    for fn in sorted(set(superseded)):
        out.write(fn + "\n")
PY

  # Rebuild official opkg Packages + Packages.gz over the complete merged set.
  curl -fsSL --retry 5 --retry-delay 3 -o _ipkg-make-index.sh \
    https://raw.githubusercontent.com/openwrt/openwrt/openwrt-24.10/scripts/ipkg-make-index.sh
  mkdir -p "${RUNNER_TEMP:-/tmp}/r2-merge-bin"
  cat > "${RUNNER_TEMP:-/tmp}/r2-merge-bin/mkhash" <<'EOF'
#!/bin/sh
algo="$1"; file="$2"
case "$algo" in
  sha256) sha256sum "$file" | cut -d' ' -f1 ;;
  md5) md5sum "$file" | cut -d' ' -f1 ;;
  *) echo "unsupported algo: $algo" >&2; exit 1 ;;
esac
EOF
  chmod +x "${RUNNER_TEMP:-/tmp}/r2-merge-bin/mkhash"
  (
    cd _merged
    MKHASH="${RUNNER_TEMP:-/tmp}/r2-merge-bin/mkhash" bash ../_ipkg-make-index.sh . > Packages.manifest
    grep -vE '^(Maintainer|LicenseFiles|Source|SourceName|Require|SourceDateEpoch)' Packages.manifest > Packages
    case "$(((64 + $(stat -L -c%s Packages)) % 128))" in
      110|111) { echo ""; echo ""; } >> Packages ;;
    esac
    gzip -9nc Packages > Packages.gz
  )
  idx_count=$(grep -c '^Package: ' _merged/Packages || true)
  echo "Rebuilt complete opkg index: ${idx_count} packages"
  [ "$idx_count" -ge "$new_count" ] || { echo "ERROR: opkg index count (${idx_count}) < new_count (${new_count})" >&2; exit 1; }
  cp -f _merged/Packages _merged/Packages.gz packages/
  rm -f packages/Packages.sig _ipkg-make-index.sh

else
  if [ ! -x host-tools/.apk.bin ]; then
    echo "ERROR: host-tools/.apk.bin missing; cannot rebuild complete packages.adb" >&2
    exit 1
  fi
  mkdir -p /tmp/apk-mkndx-root
  APK_LD="$PWD/lib:$PWD/host-tools/lib"
  APK_BIN="$PWD/host-tools/.apk.bin"

  # Inspect exact (name, version) pairs via OpenWrt host apk mkndx + adbdump.
  (cd packages && LD_LIBRARY_PATH="$APK_LD" "$APK_BIN" mkndx \
    --root /tmp/apk-mkndx-root --keys-dir /tmp/apk-mkndx-root --allow-untrusted \
    --output /tmp/r2-new.adb *.apk)
  (cd _r2_existing && LD_LIBRARY_PATH="$APK_LD" "$APK_BIN" mkndx \
    --root /tmp/apk-mkndx-root --keys-dir /tmp/apk-mkndx-root --allow-untrusted \
    --output /tmp/r2-old.adb *.apk)

  LD_LIBRARY_PATH="$APK_LD" "$APK_BIN" adbdump /tmp/r2-new.adb > /tmp/r2-new.dump
  LD_LIBRARY_PATH="$APK_LD" "$APK_BIN" adbdump /tmp/r2-old.adb > /tmp/r2-old.dump

  python3 - <<'PY'
import os, re, sys

def parse_adbdump(path):
    entries = []
    cur_name = None
    in_pkgs = False
    with open(path) as f:
        for raw in f:
            line = raw.rstrip("\n")
            if line.startswith("packages:"):
                in_pkgs = True
                continue
            if not in_pkgs:
                continue
            if line and not line[0].isspace():
                break
            m_name = re.match(r"^\s*-\s*name:\s*(.+?)\s*$", line)
            if m_name:
                cur_name = m_name.group(1).strip().strip("'\"")
                continue
            m_ver = re.match(r"^\s+version:\s*(.+?)\s*$", line)
            if m_ver and cur_name is not None:
                ver = m_ver.group(1).strip().strip("'\"")
                entries.append((cur_name, ver))
                cur_name = None
    return entries

mtimes = {}
with open("_r2_list.tsv") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t", 1)
        mtimes[parts[0]] = parts[1] if len(parts) > 1 else ""

new_files = sorted(f for f in os.listdir("packages") if f.endswith(".apk"))
new_set = set(new_files)
new_entries = parse_adbdump("/tmp/r2-new.dump")
old_entries = parse_adbdump("/tmp/r2-old.dump")

if not new_entries or not old_entries:
    sys.stderr.write(f"ERROR: adbdump parse yielded new={len(new_entries)}, old={len(old_entries)}\n")
    for p in ("/tmp/r2-new.dump", "/tmp/r2-old.dump"):
        sys.stderr.write(f"--- head {p} ---\n")
        with open(p) as fh:
            for _, ln in zip(range(25), fh):
                sys.stderr.write(ln)
    sys.exit(1)

new_names = {name for name, _ in new_entries}
r2_files_set = {f for f in os.listdir("_r2_existing") if f.endswith(".apk")}

# Map each package name present on R2 to its matching .apk filenames.
r2_groups = {}
matched_r2_files = set()
for name, ver in old_entries:
    fn = f"{name}-{ver}.apk"
    if fn in r2_files_set:
        r2_groups.setdefault(name, []).append(fn)
        matched_r2_files.add(fn)

superseded = []
kept_r2 = 0
for name, flist in sorted(r2_groups.items()):
    flist = sorted(set(flist))
    if name in new_names:
        for old_f in flist:
            if old_f not in new_set:
                superseded.append(old_f)
    else:
        flist.sort(key=lambda fn: (mtimes.get(fn, ""), fn))
        winner = flist[-1]
        for old_f in flist[:-1]:
            superseded.append(old_f)
        os.link(os.path.join("_r2_existing", winner), os.path.join("_merged", winner))
        kept_r2 += 1

# Preserve any R2 .apk whose filename did not follow <name>-<ver>.apk (safety net).
unmatched = sorted(r2_files_set - matched_r2_files - new_set)
for fn in unmatched:
    os.link(os.path.join("_r2_existing", fn), os.path.join("_merged", fn))
    kept_r2 += 1

for fn in new_files:
    os.link(os.path.join("packages", fn), os.path.join("_merged", fn))

merged_count = kept_r2 + len(new_files)
r2_unique = len(r2_groups)
print(f"apk merge: r2_unique={r2_unique}, kept_r2={kept_r2}, unmatched={len(unmatched)}, new={len(new_files)}, merged={merged_count}, superseded={len(superseded)}")
if merged_count < r2_unique:
    sys.stderr.write(f"ERROR: merged apk count ({merged_count}) < r2_unique ({r2_unique})\n")
    sys.exit(1)

with open("_superseded.txt", "w") as out:
    for fn in sorted(set(superseded)):
        out.write(fn + "\n")
PY

  (
    cd _merged
    LD_LIBRARY_PATH="$APK_LD" "$APK_BIN" mkndx \
      --root /tmp/apk-mkndx-root \
      --keys-dir /tmp/apk-mkndx-root \
      --allow-untrusted \
      --output packages.adb \
      *.apk
  )
  cp -f _merged/packages.adb packages/packages.adb
  echo "Rebuilt complete apk index: packages/packages.adb ($(stat -c%s packages/packages.adb) bytes)"
  rm -f /tmp/r2-new.adb /tmp/r2-old.adb /tmp/r2-new.dump /tmp/r2-old.dump
fi

sup_count=$(grep -c . _superseded.txt || true)
echo "Superseded old R2 files queued for cleanup: ${sup_count}"
if [ "$sup_count" -gt 0 ]; then
  head -n 20 _superseded.txt
fi

rm -rf _r2_existing _merged _r2_list.tsv
