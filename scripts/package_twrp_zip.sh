#!/usr/bin/env bash
set -euo pipefail

# Build SM-P615 super.img (combining QuantumROM system/product/system_ext with
# SM-P615 stock vendor/odm) and package a TWRP-flashable ZIP + Odin TAR.

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <QUANTUM_DIR> <BUILDER_DIR> <OUT_DIR>"
    exit 1
fi

QUANTUM_DIR="$(realpath "$1")"
BUILDER_DIR="$(realpath "$2")"
OUT_DIR="$(realpath "$3")"

ASSETS_DIR="${QUANTUM_DIR}/P615_ASSETS"
STAGE_DIR="${QUANTUM_DIR}/STAGE_P615"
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
