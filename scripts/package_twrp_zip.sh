#!/usr/bin/env bash
set -euo pipefail

# Patch SM-P615 vendor.img & odm.img for flashed filesystem/fstab/SELinux compatibility,
# build SM-P615 super.img, and package a TWRP/OrangeFox-flashable ZIP.

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <QUANTUM_DIR> <BUILDER_DIR> <OUT_DIR> [OUTPUT_FILESYSTEM]"
    exit 1
fi

QUANTUM_DIR="$(realpath "$1")"
BUILDER_DIR="$(realpath "$2")"
OUT_DIR="$(realpath "$3")"
OUTPUT_FILESYSTEM="${4:-${OUTPUT_FILESYSTEM:-erofs}}"

ASSETS_DIR="${QUANTUM_DIR}/P615_ASSETS"
STAGE_DIR="${QUANTUM_DIR}/STAGE_P615"
CIL_STAGE="${OUT_DIR}/p615_cil_stage"
LPMAKE="${QUANTUM_DIR}/bin/lp/lpmake"
chmod +x "$LPMAKE"

rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"

# Copy SM-P615 stock vendor.img & odm.img alongside QuantumROM's system/product/system_ext
for part in vendor odm; do
    if [ -f "${ASSETS_DIR}/${part}.img" ] && [ ! -f "${OUT_DIR}/${part}.img" ]; then
        cp -f "${ASSETS_DIR}/${part}.img" "${OUT_DIR}/${part}.img"
    fi
done

# Ensure raw images before patching
for part in vendor odm; do
    img="${OUT_DIR}/${part}.img"
    if [ -f "$img" ] && file -b "$img" | grep -q "Android sparse image"; then
        simg2img "$img" "${img}.raw"
        mv -f "${img}.raw" "$img"
    fi
done

# Patch odm.img: remove stale precompiled_sepolicy so init uses /vendor or compiles fresh
if [ -f "${OUT_DIR}/odm.img" ]; then
    set +e
    e2fsck -fy -E unshare_blocks "${OUT_DIR}/odm.img"
    rc=$?
    set -e
    [ "$rc" -le 2 ] || { echo "e2fsck odm.img failed with rc=$rc"; exit "$rc"; }
    MNT_ODM="${STAGE_DIR}/mnt_odm"
    mkdir -p "$MNT_ODM"
    sudo mount -o loop,rw "${OUT_DIR}/odm.img" "$MNT_ODM"
    sudo rm -f "${MNT_ODM}/etc/selinux/precompiled_sepolicy"*
    sync
    sudo umount "$MNT_ODM"
    rmdir "$MNT_ODM"
    echo "Cleaned stale /odm/etc/selinux/precompiled_sepolicy*"
fi

# Patch vendor.img: fstab.exynos9611, VNDK fallback (if v33 absent), SELinux validation
if [ -f "${OUT_DIR}/vendor.img" ]; then
    # Unshare ext4 deduplicated blocks & expand vendor.img by 16MB so edits never hit ENOSPC
    set +e
    e2fsck -fy -E unshare_blocks "${OUT_DIR}/vendor.img"
    rc=$?
    set -e
    [ "$rc" -le 2 ] || { echo "e2fsck vendor.img failed with rc=$rc"; exit "$rc"; }
    VND_CUR_SZ=$(stat -c%s "${OUT_DIR}/vendor.img")
    VND_NEW_SZ=$(( ((VND_CUR_SZ + 16 * 1024 * 1024) / 4096) * 4096 ))
    truncate -s "$VND_NEW_SZ" "${OUT_DIR}/vendor.img"
    resize2fs "${OUT_DIR}/vendor.img"
    echo "Resized vendor.img: ${VND_CUR_SZ} -> ${VND_NEW_SZ} bytes"

    MNT_VND="${STAGE_DIR}/mnt_vnd"
    mkdir -p "$MNT_VND"
    sudo mount -o loop,rw "${OUT_DIR}/vendor.img" "$MNT_VND"

    # Delete stale stock vendor precompiled_sepolicy* first (frees ~1.6MB and ensures fresh compile)
    sudo rm -f "${MNT_VND}/etc/selinux/precompiled_sepolicy"*

    # Patch /vendor/etc/fstab.exynos9611 IN-PLACE to preserve SELinux file_context xattrs
    VND_FSTAB="${MNT_VND}/etc/fstab.exynos9611"
    if [ -f "$VND_FSTAB" ]; then
        sudo python3 - "$VND_FSTAB" "$OUTPUT_FILESYSTEM" <<'PYEOF'
import re
import sys

fstab_path, out_fs = sys.argv[1], sys.argv[2]
raw_lines = open(fstab_path, 'r', encoding='utf-8', errors='replace').read().splitlines()
kept = []
for line in raw_lines:
    s = line.strip()
    if not s or s.startswith('#'):
        kept.append(line)
        continue
    parts = s.split()
    if len(parts) >= 3:
        mnt = parts[1]
        if mnt in ('/system', '/system_ext', '/product', '/vendor', '/odm', '/data'):
            continue
        flags = parts[4] if len(parts) >= 5 else ''
        flags = re.sub(r',?avb_keys=[^,\s]+', '', flags)
        flags = re.sub(r',?avb=[^,\s]+', '', flags)
        flags = re.sub(r'(^|,)avb(,|$)', r'\1', flags).strip(',')
        if len(parts) >= 5:
            parts[4] = flags or 'defaults'
        kept.append('\t'.join(parts))
    else:
        kept.append(line)

kept.extend([
    f'system\t/system\t{out_fs}\tro\twait,logical,first_stage_mount',
    f'product\t/product\t{out_fs}\tro\twait,logical,first_stage_mount',
    'vendor\t/vendor\text4\tro,barrier=1\twait,logical,first_stage_mount',
    'odm\t/odm\text4\tro,errors=panic\twait,logical,first_stage_mount',
    '/dev/block/by-name/userdata\t/data\text4\tnoatime,nosuid,nodev,noauto_da_alloc,discard,journal_checksum,data=ordered,errors=panic\tlatemount,wait,check,reservedsize=128M',
])

new_txt = '\n'.join(kept) + '\n'
with open(fstab_path, 'r+', encoding='utf-8') as f:
    f.seek(0)
    f.write(new_txt)
    f.truncate()
PYEOF
        echo "Updated /vendor/etc/fstab.exynos9611 (${OUTPUT_FILESYSTEM}, /data=ext4)"
    fi

    # Upgrade stock SM-P615 Audio HIDL manifest 5.0 -> 6.0 for Android 16 compatibility_matrix.6.xml
    # Stock SM-P615 vendor already ships android.hardware.audio@6.0-impl.so and audio.effect@6.0-impl.so.
    if [ -f "${MNT_VND}/etc/vintf/manifest.xml" ] && \
       { [ -f "${MNT_VND}/lib/hw/android.hardware.audio@6.0-impl.so" ] || [ -f "${MNT_VND}/lib64/hw/android.hardware.audio@6.0-impl.so" ]; } && \
       { [ -f "${MNT_VND}/lib/hw/android.hardware.audio.effect@6.0-impl.so" ] || [ -f "${MNT_VND}/lib64/hw/android.hardware.audio.effect@6.0-impl.so" ]; }; then
        sudo python3 - "${MNT_VND}/etc/vintf/manifest.xml" <<'PYEOF'
import re
import sys

manifest_path = sys.argv[1]
txt = open(manifest_path, 'r', encoding='utf-8', errors='replace').read()
targets = ('<name>android.hardware.audio</name>', '<name>android.hardware.audio.effect</name>')

def upgrade_audio_hal(match):
    block = match.group(0)
    if any(t in block for t in targets):
        block = block.replace('<version>5.0</version>', '<version>6.0</version>')
        block = block.replace('@5.0::', '@6.0::')
    return block

new_txt = re.sub(r'<hal\b[\s\S]*?</hal>', upgrade_audio_hal, txt)
if new_txt != txt:
    with open(manifest_path, 'r+', encoding='utf-8') as f:
        f.seek(0)
        f.write(new_txt)
        f.truncate()
    print("Upgraded /vendor/etc/vintf/manifest.xml audio HALs 5.0 -> 6.0")
PYEOF
    fi

    # Update ro.vndk.version in-place if system_ext lacks vndk.v33.apex
    DETECTED_VNDK="33"
    if [ -f "${OUT_DIR}/detected_vndk.txt" ]; then
        DETECTED_VNDK="$(tr -d '[:space:]' < "${OUT_DIR}/detected_vndk.txt")"
    fi
    if [ "$DETECTED_VNDK" != "33" ] && [ -f "${MNT_VND}/build.prop" ]; then
        echo "Adjusting vendor ro.vndk.version -> ${DETECTED_VNDK} and checking health-V1-ndk.so"
        sudo python3 - "${MNT_VND}/build.prop" "$DETECTED_VNDK" <<'PYEOF'
import re
import sys

prop_path, vndk = sys.argv[1], sys.argv[2]
txt = open(prop_path, 'r', encoding='utf-8', errors='replace').read()
new_txt = re.sub(r'^ro\.vndk\.version=.*$', f'ro.vndk.version={vndk}', txt, flags=re.M)
with open(prop_path, 'r+', encoding='utf-8') as f:
    f.seek(0)
    f.write(new_txt)
    f.truncate()
PYEOF
        if [ ! -f "${MNT_VND}/lib64/android.hardware.health-V1-ndk.so" ] && [ -f "${CIL_STAGE}/health_ndk_64.so" ]; then
            sudo cp -f "${CIL_STAGE}/health_ndk_64.so" "${MNT_VND}/lib64/android.hardware.health-V1-ndk.so"
            sudo chmod 0644 "${MNT_VND}/lib64/android.hardware.health-V1-ndk.so"
            if command -v setfattr >/dev/null 2>&1; then
                sudo setfattr -n security.selinux -v "u:object_r:vendor_file:s0" "${MNT_VND}/lib64/android.hardware.health-V1-ndk.so"
            fi
        fi
    fi

    # Compile & install precompiled_sepolicy in CI (fails build fast if any CIL issue remains)
    if ! command -v secilc >/dev/null 2>&1; then
        echo "Error: secilc not found on host; cannot validate/precompile SELinux CILs!"
        exit 1
    fi
    if [ -d "$CIL_STAGE" ]; then
        CIL_INPUTS=()
        for cf in "${CIL_STAGE}"/*.cil; do
            [ -f "$cf" ] && CIL_INPUTS+=("$cf")
        done
        for vf in "${MNT_VND}/etc/selinux/plat_pub_versioned.cil" "${MNT_VND}/etc/selinux/vendor_sepolicy.cil"; do
            [ -f "$vf" ] && CIL_INPUTS+=("$vf")
        done
        echo "Compiling SELinux CIL policy in CI (${#CIL_INPUTS[@]} files)..."
        secilc -m -M true -G -N -c 31 -o "${STAGE_DIR}/precompiled_sepolicy" -f /dev/null "${CIL_INPUTS[@]}"
        sudo cp -f "${STAGE_DIR}/precompiled_sepolicy" "${MNT_VND}/etc/selinux/precompiled_sepolicy"
        sudo chmod 0644 "${MNT_VND}/etc/selinux/precompiled_sepolicy"
        if command -v setfattr >/dev/null 2>&1; then
            sudo setfattr -n security.selinux -v "u:object_r:vendor_configs_file:s0" "${MNT_VND}/etc/selinux/precompiled_sepolicy"
        fi
        for sha_name in plat_sepolicy_and_mapping.sha256 system_ext_sepolicy_and_mapping.sha256 product_sepolicy_and_mapping.sha256; do
            if [ -f "${CIL_STAGE}/${sha_name}" ]; then
                dst="${MNT_VND}/etc/selinux/precompiled_sepolicy.${sha_name}"
                sudo cp -f "${CIL_STAGE}/${sha_name}" "$dst"
                sudo chmod 0644 "$dst"
                if command -v setfattr >/dev/null 2>&1; then
                    sudo setfattr -n security.selinux -v "u:object_r:vendor_configs_file:s0" "$dst"
                fi
            fi
        done
        rm -f "${STAGE_DIR}/precompiled_sepolicy"
        echo "Installed precompiled_sepolicy ($(stat -c%s "${MNT_VND}/etc/selinux/precompiled_sepolicy") bytes) into /vendor/etc/selinux/"
    fi

    sync
    sudo umount "$MNT_VND"
    rmdir "$MNT_VND"
    echo "Updated vendor.img with SM-P615 audio HAL 6.0 & precompiled_sepolicy"
fi

# Verify required partition images exist and convert any sparse images to raw
PARTITIONS=""
IMAGES=""
TOTAL_USED=0

for part in system system_ext product vendor odm; do
    img="${OUT_DIR}/${part}.img"
    [ -f "$img" ] || continue

    if file -b "$img" | grep -q "Android sparse image"; then
        simg2img "$img" "${img}.raw"
        mv -f "${img}.raw" "$img"
    fi

    size=$(stat -c%s "$img")
    [ "$size" -gt 0 ] || continue

    echo "Super partition slot: ${part} -> ${size} bytes"
    PARTITIONS+=" --partition ${part}:readonly:${size}:samsung_dynamic_partitions"
    IMAGES+=" --image ${part}=${img}"
    TOTAL_USED=$((TOTAL_USED + size))
done

# Physical SM-P615 super partition size from LineageOS gta4xl BoardConfigCommon.mk
SUPER_SIZE=6585057280
GROUP_SIZE=6580862976

if [ "$TOTAL_USED" -gt "$GROUP_SIZE" ]; then
    echo "Error: Combined partition size (${TOTAL_USED}) exceeds SM-P615 super group size (${GROUP_SIZE})!"
    echo "Tip: Enable DEBLOAT_ROM=True or choose OUTPUT_FILESYSTEM=erofs."
    exit 1
fi

echo "=== Building SM-P615 super.img (${TOTAL_USED} / ${GROUP_SIZE} bytes used) ==="
LPMAKE_ARGS=(
    --device "super:${SUPER_SIZE}"
    --metadata-size 65536
    --metadata-slots 2
    --group "samsung_dynamic_partitions:${GROUP_SIZE}"
    --block-size 4096
    $PARTITIONS
    $IMAGES
    --output "${STAGE_DIR}/super.img"
)

if "$LPMAKE" --help >/dev/null 2>&1; then
    "$LPMAKE" "${LPMAKE_ARGS[@]}"
elif command -v docker >/dev/null 2>&1; then
    echo "Host GLIBC too old for bundled lpmake; running lpmake inside ubuntu:24.04 container..."
    docker run --rm \
        -v "${QUANTUM_DIR}/bin/lp:/lp:ro" \
        -v "${OUT_DIR}:${OUT_DIR}:ro" \
        -v "${STAGE_DIR}:${STAGE_DIR}" \
        ubuntu:24.04 \
        /lp/lpmake "${LPMAKE_ARGS[@]}"
else
    echo "Building static lpmake from LonelyFool/lpunpack_and_lpmake..."
    LP_SRC="${QUANTUM_DIR}/lp_tools_src"
    rm -rf "$LP_SRC"
    git clone --depth=1 https://github.com/LonelyFool/lpunpack_and_lpmake.git "$LP_SRC"
    (cd "$LP_SRC" && bash make.sh)
    BUILT_LPMAKE="${LP_SRC}/bin/lpmake"
    [ -x "$BUILT_LPMAKE" ] || BUILT_LPMAKE="${LP_SRC}/lpmake"
    "$BUILT_LPMAKE" "${LPMAKE_ARGS[@]}"
fi

echo "=== Compressing super.img with xz for TWRP zip ==="
xz -T0 -3 "${STAGE_DIR}/super.img"

cp -a "${BUILDER_DIR}/template/META-INF" "${STAGE_DIR}/"
chmod +x "${STAGE_DIR}/META-INF/com/google/android/update-binary"

for img in boot.img dtbo.img vbmeta_disabled.img; do
    if [ -f "${OUT_DIR}/${img}" ]; then
        cp -f "${OUT_DIR}/${img}" "${STAGE_DIR}/${img}"
    fi
done

ZIP_OUT="${OUT_DIR}/GalaxyPort-OneUI8-SM-P615-TWRP.zip"
rm -f "$ZIP_OUT"
pushd "$STAGE_DIR" >/dev/null
7z a -tzip "$ZIP_OUT" META-INF super.img.xz boot.img dtbo.img vbmeta_disabled.img -mx=0
popd >/dev/null

echo "Created flashable TWRP zip: $ZIP_OUT"
