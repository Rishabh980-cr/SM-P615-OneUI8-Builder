#!/usr/bin/env bash
set -euo pipefail

# Build LineageOS exynos9611-gta4xl kernel + dtb + dtbo.img and repack
# SM-P615 boot.img with patched fstab.exynos9611 (unencrypted, AVB-disabled).

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <QUANTUM_DIR> <BUILDER_DIR> <OUT_DIR>"
    exit 1
fi

QUANTUM_DIR="$(realpath "$1")"
BUILDER_DIR="$(realpath "$2")"
OUT_DIR="$(realpath "$3")"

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
# and add EROFS entries alongside ext4 for dynamic partitions
FSTAB_PATH="$(find "${AIK_WORK}/ramdisk" -name 'fstab.exynos9611' | head -n1)"
if [ -n "$FSTAB_PATH" ]; then
    echo "Patching $FSTAB_PATH"
    sed -i -E 's/,?avb_keys=[^,\t ]+//g' "$FSTAB_PATH"
    sed -i -E 's/,?avb=[^,\t ]+//g' "$FSTAB_PATH"
    sed -i -E 's/,?avb([,\t ]|$)/\1/g' "$FSTAB_PATH"
    sed -i -E 's/,?fileencryption=[^,\t ]+//g' "$FSTAB_PATH"
    sed -i -E 's/,?metadata_encryption=[^,\t ]+//g' "$FSTAB_PATH"
    sed -i -E 's/,?inlinecrypt//g' "$FSTAB_PATH"
    sed -i -E 's|,wait,check,quota|,wait,check|g' "$FSTAB_PATH"

    for part in system system_ext vendor product odm; do
        if ! grep -Eq "^${part}[[:space:]]+/${part}[[:space:]]+erofs" "$FSTAB_PATH"; then
            printf '%s\t/%s\terofs\tro\twait,logical,first_stage_mount\n' "$part" "$part" >> "$FSTAB_PATH"
        fi
    done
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

# Also generate vbmeta_disabled.img (4096-byte AVB0 header with flags=3)
python3 - <<PYEOF
data = bytearray(4096)
data[0:4] = b'AVB0'
# avb_version_major=1, minor=0 (offset 4, 8)
data[7] = 1
# flags at offset 123 (big-endian uint32 at 120..124) -> 3 (verification + hashtree disabled)
data[123] = 3
data[128:140] = b'avbtool 1.2\x00'
with open("${OUT_DIR}/vbmeta_disabled.img", "wb") as f:
    f.write(data)
PYEOF

echo "Built SM-P615 boot.img -> ${OUT_DIR}/boot.img"
echo "Built vbmeta_disabled.img -> ${OUT_DIR}/vbmeta_disabled.img"
