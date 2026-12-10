#!/usr/bin/env bash
set -euo pipefail

# Clean SELinux CIL files in extracted firmware for Linux 4.14.356 compatibility,
# detect shipped VNDK APEX version, and stage helper libs if VNDK != 33.

if [ "$#" -lt 2 ]; then
    echo "Usage: $0 <FIRM_DIR> <OUT_DIR>"
    exit 1
fi

FIRM_DIR="$(realpath "$1")"
OUT_DIR="$(realpath "$2")"
STAGE_DIR="${OUT_DIR}/p615_cil_stage"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"

echo "=== Target ROM metadata ==="
grep -E '^(ro\.system\.build\.version\.sdk|ro\.build\.version\.oneui|ro\.build\.display\.id|ro\.system\.build\.id)=' \
    "${FIRM_DIR}/system/system/build.prop" 2>/dev/null || true

echo "=== Stripping unsupported CIL rules (heatmap_default & nlmsg xperms) ==="
python3 - "$FIRM_DIR" <<'PYEOF'
import pathlib
import re
import sys

firm = pathlib.Path(sys.argv[1])
nlmsg_re = re.compile(r'^\((?:allowx|auditallowx|dontauditx|neverallowx)\b.*\(nlmsg\b')
total_heatmap = 0
total_nlmsg = 0

for cil in sorted(firm.rglob('*.cil')):
    try:
        lines = cil.read_text(encoding='utf-8', errors='replace').splitlines(keepends=True)
    except Exception:
        continue
    new_lines = []
    changed = False
    for line in lines:
        s = line.strip()
        if s.startswith(';;*'):
            new_lines.append(line)
            continue
        if 'heatmap_default' in s:
            total_heatmap += 1
            changed = True
            continue
        if nlmsg_re.match(s):
            total_nlmsg += 1
            changed = True
            continue
        new_lines.append(line)
    if changed:
        cil.write_text(''.join(new_lines), encoding='utf-8')
        print(f"Cleaned {cil}")

print(f"Removed {total_heatmap} heatmap_default lines and {total_nlmsg} nlmsg xperm lines.")
PYEOF

# Collect system/system_ext/product CILs and SHA256 manifests for CI secilc compilation
for rel in \
    "system/system/etc/selinux/plat_sepolicy.cil" \
    "system/system/etc/selinux/mapping/33.0.cil" \
    "system/system/etc/selinux/mapping/33.0.compat.cil" \
    "system/system/system_ext/etc/selinux/system_ext_sepolicy.cil" \
    "system/system/system_ext/etc/selinux/mapping/33.0.cil" \
    "system/system/system_ext/etc/selinux/mapping/33.0.compat.cil" \
    "system_ext/etc/selinux/system_ext_sepolicy.cil" \
    "system_ext/etc/selinux/mapping/33.0.cil" \
    "system_ext/etc/selinux/mapping/33.0.compat.cil" \
    "product/etc/selinux/product_sepolicy.cil" \
    "product/etc/selinux/mapping/33.0.cil" \
    "product/etc/selinux/mapping/33.0.compat.cil"; do
    src="${FIRM_DIR}/${rel}"
    if [ -f "$src" ]; then
        flat="$(echo "$rel" | tr '/' '_')"
        cp -f "$src" "${STAGE_DIR}/${flat}"
    fi
done

for sha_rel in \
    "system/system/etc/selinux/plat_sepolicy_and_mapping.sha256" \
    "system/system/system_ext/etc/selinux/system_ext_sepolicy_and_mapping.sha256" \
    "system_ext/etc/selinux/system_ext_sepolicy_and_mapping.sha256" \
    "product/etc/selinux/product_sepolicy_and_mapping.sha256"; do
    src="${FIRM_DIR}/${sha_rel}"
    if [ -f "$src" ]; then
        cp -f "$src" "${STAGE_DIR}/$(basename "$sha_rel")"
    fi
done

# Detect shipped VNDK APEX version
DETECTED_VNDK="33"
VNDK_LIST="$(find "$FIRM_DIR" -maxdepth 5 -name 'com.android.vndk.v*.apex' 2>/dev/null || true)"
echo "=== Shipped VNDK APEXes ==="
echo "${VNDK_LIST:-NONE}"
if ! echo "$VNDK_LIST" | grep -q 'com\.android\.vndk\.v33\.apex'; then
    if echo "$VNDK_LIST" | grep -q 'com\.android\.vndk\.v31\.apex'; then
        DETECTED_VNDK="31"
    elif echo "$VNDK_LIST" | grep -q 'com\.android\.vndk\.v32\.apex'; then
        DETECTED_VNDK="32"
    fi
fi
echo "$DETECTED_VNDK" > "${OUT_DIR}/detected_vndk.txt"
echo "Detected effective vendor VNDK version: $DETECTED_VNDK"

# Stage health NDK lib in case vendor needs V1-ndk compatibility
for cand in \
    "${FIRM_DIR}/system/system/lib64/android.hardware.health-V1-ndk.so" \
    "${FIRM_DIR}/system/system/lib64/android.hardware.health-V2-ndk.so"; do
    if [ -f "$cand" ]; then
        cp -f "$cand" "${STAGE_DIR}/health_ndk_64.so"
        break
    fi
done
