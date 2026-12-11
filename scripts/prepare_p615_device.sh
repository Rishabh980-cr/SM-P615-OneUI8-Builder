#!/usr/bin/env bash
set -euo pipefail

# Prepare SM-P615 (gta4xl) device profile and stock vendor/boot assets
# inside a checked-out MerPen44/QuantumROM working tree.

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <QUANTUM_DIR> <BUILDER_DIR> <STOCK_CSC> [SIM_SLOTS_COUNT] [KEEP_SPEN_AIRCOMMAND]"
    exit 1
fi

QUANTUM_DIR="$(realpath "$1")"
BUILDER_DIR="$(realpath "$2")"
STOCK_CSC="$3"
SIM_SLOTS_COUNT="${4:-1}"
KEEP_SPEN_AIRCOMMAND="${5:-True}"

STOCK_FW_DIR="${QUANTUM_DIR}/FW/SM-P615_STOCK"
DEVICE_DIR="${QUANTUM_DIR}/QuantumROM/Devices/SM-P615"
ASSETS_DIR="${QUANTUM_DIR}/P615_ASSETS"

mkdir -p "$STOCK_FW_DIR" "$DEVICE_DIR/Stock/product/overlay" \
         "$DEVICE_DIR/Stock/system/system" "$ASSETS_DIR"

# Load QuantumROM helpers
pushd "$QUANTUM_DIR" >/dev/null
source "${QUANTUM_DIR}/scripts/QuantumRom.sh"

echo "=== [1/5] Downloading SM-P615 stock firmware (requested CSC: ${STOCK_CSC}) ==="
RESOLVED_CSC=""
for candidate_csc in "$STOCK_CSC" DBT XEF BTU INS; do
    if "$samloader" check-update --model "SM-P615" --region "$candidate_csc" >/dev/null 2>&1; then
        RESOLVED_CSC="$candidate_csc"
        break
    fi
    echo "CSC '${candidate_csc}' unavailable for SM-P615, trying fallback..."
done

if [ -z "$RESOLVED_CSC" ]; then
    echo "Error: Could not find valid SM-P615 firmware on Samsung FUS."
    exit 1
fi

echo "Using SM-P615 stock CSC: ${RESOLVED_CSC}"
DOWNLOAD_FIRMWARE "SM-P615" "$RESOLVED_CSC" "$STOCK_FW_DIR"

echo "=== [2/5] Extracting archives and preserving boot/dtbo/modem/vbmeta ==="
for zf in "$STOCK_FW_DIR"/*.zip; do
    [ -e "$zf" ] || continue
    7z x -y -bd -o"$STOCK_FW_DIR" "$zf"
    rm -f "$zf"
done

for md5f in "$STOCK_FW_DIR"/*.md5; do
    [ -e "$md5f" ] || continue
    mv -- "$md5f" "${md5f%.md5}"
done

for tf in "$STOCK_FW_DIR"/AP_*.tar "$STOCK_FW_DIR"/CP_*.tar; do
    [ -e "$tf" ] || continue
    tar -xf "$tf" -C "$STOCK_FW_DIR"
done
rm -f "$STOCK_FW_DIR"/AP_*.tar "$STOCK_FW_DIR"/BL_*.tar "$STOCK_FW_DIR"/CP_*.tar \
      "$STOCK_FW_DIR"/CSC_*.tar "$STOCK_FW_DIR"/HOME_CSC_*.tar "$STOCK_FW_DIR"/USERDATA_*.tar

# Preserve low-level stock images before EXTRACT_FIRMWARE removes them
for lzimg in boot.img.lz4 dtbo.img.lz4 vbmeta.img.lz4 modem.bin.lz4; do
    if [ -f "${STOCK_FW_DIR}/${lzimg}" ]; then
        lz4 -d -f "${STOCK_FW_DIR}/${lzimg}" "${ASSETS_DIR}/${lzimg%.lz4}"
    fi
done

for rawimg in boot.img dtbo.img vbmeta.img modem.bin; do
    if [ -f "${STOCK_FW_DIR}/${rawimg}" ] && [ ! -f "${ASSETS_DIR}/${rawimg}" ]; then
        cp -f "${STOCK_FW_DIR}/${rawimg}" "${ASSETS_DIR}/${rawimg}"
    fi
done

# Decompress super.img.lz4 if present
if [ -f "${STOCK_FW_DIR}/super.img.lz4" ]; then
    lz4 -d -f "${STOCK_FW_DIR}/super.img.lz4" "${STOCK_FW_DIR}/super.img"
    rm -f "${STOCK_FW_DIR}/super.img.lz4"
fi

echo "=== [3/5] Unpacking SM-P615 super.img ==="
EXTRACT_SUPER_IMG "$STOCK_FW_DIR"
PREPARE_PARTITIONS "$STOCK_FW_DIR" || true

# Preserve stock vendor.img and odm.img (convert sparse -> raw so lpmake can repack)
for part in vendor odm; do
    if [ -f "${STOCK_FW_DIR}/${part}.img" ]; then
        if [ "$(DETECT_FILESYSTEM "${STOCK_FW_DIR}/${part}.img")" = "sparse" ]; then
            simg2img "${STOCK_FW_DIR}/${part}.img" "${ASSETS_DIR}/${part}.img"
        else
            cp -f "${STOCK_FW_DIR}/${part}.img" "${ASSETS_DIR}/${part}.img"
        fi
        echo "Preserved SM-P615 ${part}.img -> ${ASSETS_DIR}/${part}.img"
    fi
done

# Only extract system and product from stock to build Stock/ overlay tree
find "$STOCK_FW_DIR" -mindepth 1 -maxdepth 1 \
    ! -name 'system.img' ! -name 'product.img' -exec rm -rf {} +

sudo bash -c 'source "'"${QUANTUM_DIR}"'/scripts/QuantumRom.sh"; EXTRACT_FIRMWARE_IMG "'"${STOCK_FW_DIR}"'" "all"'
sudo chown -R "$(id -u):$(id -g)" "$STOCK_FW_DIR"
chmod -R u+rwX "$STOCK_FW_DIR"

echo "=== [4/5] Building QuantumROM/Devices/SM-P615 profile ==="
cp -f "${BUILDER_DIR}/configs/p615_config" "${DEVICE_DIR}/config"

# Floating feature from stock SM-P615
if [ -f "${STOCK_FW_DIR}/system/system/etc/floating_feature.xml" ]; then
    cp -f "${STOCK_FW_DIR}/system/system/etc/floating_feature.xml" "${DEVICE_DIR}/floating_feature.xml"
elif [ -f "${STOCK_FW_DIR}/vendor/etc/floating_feature.xml" ]; then
    cp -f "${STOCK_FW_DIR}/vendor/etc/floating_feature.xml" "${DEVICE_DIR}/floating_feature.xml"
else
    echo "Error: SM-P615 floating_feature.xml not found!"
    exit 1
fi

# Product overlays (including TeleService RRO for LTE)
for rro in \
    SystemUI__auto_generated_rro_product.apk \
    TeleService__auto_generated_rro_product.apk \
    framework-res__auto_generated_rro_product.apk; do
    if [ -f "${STOCK_FW_DIR}/product/overlay/${rro}" ]; then
        cp -f "${STOCK_FW_DIR}/product/overlay/${rro}" "${DEVICE_DIR}/Stock/product/overlay/"
    fi
done

# System stock assets
if [ -d "${STOCK_FW_DIR}/system/system/cameradata" ]; then
    cp -a "${STOCK_FW_DIR}/system/system/cameradata" "${DEVICE_DIR}/Stock/system/system/"
fi

mkdir -p "${DEVICE_DIR}/Stock/system/system/etc/permissions"
cp -f "${STOCK_FW_DIR}/system/system/etc/permissions/"com.sec.feature.sensorhub_level*.xml \
    "${DEVICE_DIR}/Stock/system/system/etc/permissions/" 2>/dev/null || true

for libdir in lib lib64; do
    mkdir -p "${DEVICE_DIR}/Stock/system/system/${libdir}"
    cp -f "${STOCK_FW_DIR}/system/system/${libdir}/"lib_SoundBooster_*.so \
        "${DEVICE_DIR}/Stock/system/system/${libdir}/" 2>/dev/null || true
    cp -f "${STOCK_FW_DIR}/system/system/${libdir}/"libsamsungSoundbooster_plus_legacy.so \
        "${DEVICE_DIR}/Stock/system/system/${libdir}/" 2>/dev/null || true
done

if [ -d "${STOCK_FW_DIR}/system/system/media" ]; then
    mkdir -p "${DEVICE_DIR}/Stock/system/system/media"
    find "${STOCK_FW_DIR}/system/system/media" -maxdepth 1 -type f \
        \( -iname "*.spi" -o -iname "*.qmg" -o -iname "lcd_density.txt" \) \
        -exec cp -f {} "${DEVICE_DIR}/Stock/system/system/media/" \;
fi

# Preserve VNDK v33 APEX required by SM-P615 vendor v33 binaries (vndservicemanager, audio HAL, libGLES_mali).
# Stock SM-P615 Android 13 ships unversioned vndk.current; One UI 8 linkerconfig requires com.android.vndk.v33.apex.
VNDK33_SHA256="4a5fcea314af053296c8c18905efc985e482898eee4703a69a1e2df9a498a97e"
VNDK33_URL="https://github.com/Rishabh980-cr/SM-P615-OneUI8-Builder/releases/download/vndk-v33/com.android.vndk.v33.apex"
VNDK33_SRC="$(find "${STOCK_FW_DIR}" -name 'com.android.vndk.v33.apex' -type f -print -quit 2>/dev/null || true)"
if [ -n "$VNDK33_SRC" ] && [ -f "$VNDK33_SRC" ]; then
    cp -f "$VNDK33_SRC" "${ASSETS_DIR}/com.android.vndk.v33.apex"
else
    echo "Downloading verified Exynos 9611 com.android.vndk.v33.apex..."
    curl -fsSL "$VNDK33_URL" -o "${ASSETS_DIR}/com.android.vndk.v33.apex"
    echo "${VNDK33_SHA256}  ${ASSETS_DIR}/com.android.vndk.v33.apex" | sha256sum -c -
fi
python3 - "${ASSETS_DIR}/com.android.vndk.v33.apex" <<'PYEOF'
import sys, zipfile
p = sys.argv[1]
with zipfile.ZipFile(p) as z:
    info = z.getinfo('apex_payload.img')
    assert info.compress_type == 0, f"apex_payload.img must be stored uncompressed: {info.compress_type}"
    assert info.header_offset >= 0, f"Invalid header offset: {info.header_offset}"
    with z.open('apex_payload.img') as f:
        hdr = f.read(2048)
    assert hdr[1080:1082] == b'\x53\xef', "Missing ext4 superblock magic in apex_payload.img"
print(f"Verified APEX package structure: {p} (payload={info.file_size} bytes, ext4 OK)")
PYEOF
echo "Prepared SM-P615 VNDK v33 APEX ($(stat -c%s "${ASSETS_DIR}/com.android.vndk.v33.apex") bytes) -> ${ASSETS_DIR}/com.android.vndk.v33.apex"

# Clean up temporary extracted stock system/product to save disk space
rm -rf "$STOCK_FW_DIR"

echo "=== [5/5] Patching QuantumRom.sh and debloat.sh for SM-P615 LTE ==="
# Set single-SIM (or configured) slot count and ensure RIL properties
sed -i "s|BUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.telephony.sim_slots.count\" \"2\"|BUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.telephony.sim_slots.count\" \"${SIM_SLOTS_COUNT}\"\n\tBUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.radio.noril\" \"no\"|" \
    "${QUANTUM_DIR}/scripts/QuantumRom.sh"

# Ensure device codename / product props reflect gta4xl / SM-P615
sed -i "s|BUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.product.system.model\" \"\$STOCK_DEVICE\"|BUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.product.system.model\" \"SM-P615\"\n\tBUILD_PROP \"\$EXTRACTED_FIRM_DIR\" \"system\" \"ro.product.system.device\" \"gta4xl\"|" \
    "${QUANTUM_DIR}/scripts/QuantumRom.sh"

if [ "$KEEP_SPEN_AIRCOMMAND" = "True" ]; then
    sed -i 's/"AirCommand"//g; s/"FactoryAirCommandManager"//g' "${QUANTUM_DIR}/scripts/debloat.sh"
fi

popd >/dev/null
echo "SM-P615 device profile and stock assets prepared successfully."
