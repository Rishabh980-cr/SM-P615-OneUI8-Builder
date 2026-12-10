#!/usr/bin/env bash
set -euo pipefail

# Build LineageOS exynos9611-gta4xl kernel + dtb + dtbo.img and repack
# SM-P615 boot.img with patched fstab.exynos9611 (unencrypted, AVB-disabled).

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <QUANTUM_DIR> <BUILDER_DIR> <OUT_DIR> [OUTPUT_FILESYSTEM]"
    exit 1
fi

QUANTUM_DIR="$(realpath "$1")"
BUILDER_DIR="$(realpath "$2")"
OUT_DIR="$(realpath "$3")"
OUTPUT_FILESYSTEM="${4:-${OUTPUT_FILESYSTEM:-erofs}}"

ASSETS_DIR="${QUANTUM_DIR}/P615_ASSETS"
KERNEL_WORK="${QUANTUM_DIR}/KERNEL_BUILD"
STOCK_BOOT="${ASSETS_DIR}/boot.img"

if [ ! -f "$STOCK_BOOT" ]; then
    echo "Error: Stock SM-P615 boot.img not found at $STOCK_BOOT"
    exit 1
fi

mkdir -p "$KERNEL_WORK" "$OUT_DIR"

echo "=== [1/5] Cloning LineageOS gta4xl kernel (lineage-23.2) ==="
if [ ! -d "${KERNEL_WORK}/src/.git" ]; then
    git clone --depth=1 -b lineage-23.2 \
        https://github.com/LineageOS/android_kernel_samsung_gta4xl.git \
        "${KERNEL_WORK}/src"
fi

echo "=== [2/5] Fetching mkdtboimg.py ==="
if [ ! -f "${KERNEL_WORK}/mkdtboimg.py" ]; then
    curl -fsSL \
        "https://android.googlesource.com/platform/system/libufdt/+/refs/heads/main/utils/src/mkdtboimg.py?format=TEXT" \
        | base64 -d > "${KERNEL_WORK}/mkdtboimg.py"
    chmod +x "${KERNEL_WORK}/mkdtboimg.py"
fi

echo "=== [3/5] Compiling exynos9611-gta4xl_defconfig ==="
pushd "${KERNEL_WORK}/src" >/dev/null

MAKE_ARGS=(
    ARCH=arm64
    SUBARCH=arm64
    O="${KERNEL_WORK}/out"
    CC=clang
    CLANG_TRIPLE=aarch64-linux-gnu-
    CROSS_COMPILE=aarch64-linux-gnu-
    CROSS_COMPILE_ARM32=arm-linux-gnueabi-
    LD=ld.lld
    AR=llvm-ar
    NM=llvm-nm
    OBJCOPY=llvm-objcopy
    OBJDUMP=llvm-objdump
    STRIP=llvm-strip
)

make "${MAKE_ARGS[@]}" exynos9611-gta4xl_defconfig
make -j"$(nproc)" "${MAKE_ARGS[@]}" Image dtbs

KERNEL_IMAGE="${KERNEL_WORK}/out/arch/arm64/boot/Image"
if [ ! -f "$KERNEL_IMAGE" ]; then
    echo "Error: Kernel Image not built!"
    exit 1
fi

DTS_DIR="${KERNEL_WORK}/out/arch/arm64/boot/dts/exynos"
SAMSUNG_DTS_DIR="${KERNEL_WORK}/out/arch/arm64/boot/dts/samsung"

# Build DTB image using exynos9611.cfg
DTB_PATH="$(find "${KERNEL_WORK}/out/arch/arm64/boot/dts" -name 'exynos9610.dtb' | head -n1)"
if [ -n "$DTB_PATH" ]; then
    python3 "${KERNEL_WORK}/mkdtboimg.py" cfg_create \
        "${KERNEL_WORK}/dtb.img" \
        "${BUILDER_DIR}/configs/exynos9611.cfg" \
        -d "$(dirname "$DTB_PATH")"
else
    echo "Warning: exynos9610.dtb not found in kernel build; falling back to AIK stock dtb."
fi

# Build DTBO image using gta4xl.cfg
DTBO_SAMPLE="$(find "${KERNEL_WORK}/out/arch/arm64/boot/dts" -name 'exynos9611-gta4xl_eur_open_*.dtbo' | head -n1)"
if [ -n "$DTBO_SAMPLE" ]; then
    python3 "${KERNEL_WORK}/mkdtboimg.py" cfg_create \
        "${OUT_DIR}/dtbo.img" \
        "${BUILDER_DIR}/configs/gta4xl.cfg" \
        -d "$(dirname "$DTBO_SAMPLE")"
    echo "Built dtbo.img -> ${OUT_DIR}/dtbo.img"
elif [ -f "${ASSETS_DIR}/dtbo.img" ]; then
    cp -f "${ASSETS_DIR}/dtbo.img" "${OUT_DIR}/dtbo.img"
    echo "Copied stock SM-P615 dtbo.img -> ${OUT_DIR}/dtbo.img"
fi

popd >/dev/null

echo "=== [4/5] Unpacking SM-P615 stock boot.img and patching ramdisk ==="
AIK_DIR="${QUANTUM_DIR}/bin/AIK"
AIK_WORK="${KERNEL_WORK}/aik"
rm -rf "$AIK_WORK"
cp -a "$AIK_DIR" "$AIK_WORK"
chmod -R +x "${AIK_WORK}/bin" "${AIK_WORK}"/*.sh

cp -f "$STOCK_BOOT" "${AIK_WORK}/boot.img"
pushd "$AIK_WORK" >/dev/null
./unpackimg.sh --nosudo boot.img

# Replace kernel and dtb with newly compiled gta4xl artifacts
cp -f "$KERNEL_IMAGE" "${AIK_WORK}/split_img/boot.img-kernel"
if [ -f "${KERNEL_WORK}/dtb.img" ]; then
    cp -f "${KERNEL_WORK}/dtb.img" "${AIK_WORK}/split_img/boot.img-dtb"
fi

# Patch fstab.exynos9611 in ramdisk: remove avb verification flags & fileencryption,
# ensure single clean mount entries matching our flashed filesystems (no duplicates!)
FSTAB_PATH="$(find "${AIK_WORK}/ramdisk" -name 'fstab.exynos9611' | head -n1)"
if [ -n "$FSTAB_PATH" ]; then
    echo "Patching $FSTAB_PATH (OUTPUT_FILESYSTEM=${OUTPUT_FILESYSTEM})"
    python3 - "$FSTAB_PATH" "$OUTPUT_FILESYSTEM" <<'PYEOF'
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
        # Strip avb flags from /prism, /optics, etc.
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

with open(fstab_path, 'w', encoding='utf-8') as f:
    f.write('\n'.join(kept) + '\n')
print(open(fstab_path).read())
PYEOF
fi

echo "=== [5/5] Repacking SM-P615 boot.img via AIK ==="
export TERM="${TERM:-xterm}"
mkdir -p "${AIK_WORK}/OUT"
# MerPen44's AIK fork writes to OUT/ and leaves unsigned-new.img when AVBv2 sigtype is set
rm -f "${AIK_WORK}/split_img/"*-sigtype "${AIK_WORK}/split_img/"*-avbtype
./repackimg.sh

REPACKED_BOOT=""
for candidate in "${AIK_WORK}/OUT/image-new.img" "${AIK_WORK}/image-new.img" "${AIK_WORK}/OUT/unsigned-new.img"; do
    if [ -f "$candidate" ]; then
        REPACKED_BOOT="$candidate"
        break
    fi
done

if [ -z "$REPACKED_BOOT" ]; then
    echo "Error: AIK repackimg.sh did not produce a repacked boot image!"
    exit 1
fi

cp -f "$REPACKED_BOOT" "${OUT_DIR}/boot.img"
if ! tail -c 16 "${OUT_DIR}/boot.img" | grep -q "SEANDROIDENFORCE"; then
    printf 'SEANDROIDENFORCE' >> "${OUT_DIR}/boot.img"
fi

popd >/dev/null

# Generate blank 65536-byte AVB0 vbmeta (flags=0, algorithm=NONE) without Samsung footer.
# Copying signed stock SM-P615 vbmeta fails with 'invalid vbmeta header (6)', while flags=3
# triggers 'OK_NOT_SIGNED (3) / VERIFICATION_DISABLED bit is set' on Exynos 9611 bootloader.
python3 - <<PYEOF
data = bytearray(65536)
data[0:4] = b'AVB0'
data[7] = 1
data[128:142] = b'avbtool 1.2.0\x00'
with open("${OUT_DIR}/vbmeta_disabled.img", "wb") as f:
    f.write(data)
PYEOF
echo "Generated 65536-byte empty AVB0 vbmeta -> ${OUT_DIR}/vbmeta_disabled.img"

echo "Built SM-P615 boot.img -> ${OUT_DIR}/boot.img"
echo "Built vbmeta_disabled.img -> ${OUT_DIR}/vbmeta_disabled.img"
