# GalaxyPort One UI 8 Builder for Samsung Galaxy Tab S6 Lite LTE (`SM-P615` / `gta4xl`)

Automated ROM & kernel builder adapting the `MerPen44/QuantumROM` + `GalaxyPort` One UI 8 pipeline from the Wi-Fi `SM-P610` (`gta4xlwifi`) to the LTE **`SM-P615` (`gta4xl`)**.

> **Warning:** Custom ROM porting is experimental. Always back up your **EFS**, **Boot**, **Vendor**, and internal data in TWRP/OrangeFox before flashing, and make sure you have official `SM-P615` Android 13 stock firmware + Odin ready to recover if anything bootloops.

---

## What This Builder Produces

1. **SM-P615 Device Profile (extracted automatically from official `SM-P615` stock Android 13 firmware):**
   - Stock `vendor.img` and `odm.img` (LTE RIL/modem HALs, audio, sensors, GPU)
   - `product/overlay/` RRO packages (`framework-res`, `SystemUI`, `TeleService`)
   - `cameradata`, SoundBooster libraries, sensorhub XML, boot/charging assets, and `floating_feature.xml` (`FCC_ID=A3LSMP615`)
2. **SM-P615 Kernel & Boot (`boot.img`, `dtbo.img`, `vbmeta_disabled.img`):**
   - Built from `LineageOS/android_kernel_samsung_gta4xl` (`lineage-23.2`, Linux `4.14.356+`) with `exynos9611-gta4xl_defconfig` (includes `SEC_SIPC_MODEM_IF` / `SS310AP` LTE modem drivers)
   - Packed with `gta4xl` DTBOs (`configs/gta4xl.cfg`) and a patched `fstab.exynos9611` ramdisk (AVB & file encryption removed for TWRP/custom `ext4` images)
3. **One UI 8 System/Product Port (`GalaxyPort-OneUI8-SM-P615-TWRP.zip`):**
   - Defaults to **`SM-P625` (Galaxy Tab S6 Lite 2024 LTE, `EUX`)** — the official One UI 8 / Android 16 LTE sibling of `SM-P620` — or accepts any compatible One UI 8 firmware/URL (such as XROM A51).
   - Repacks `system`, `product`, `system_ext`, `vendor`, and `odm` into a properly sized `super.img` (`6585057280` bytes) and packages a streaming TWRP/OrangeFox flashable zip.

---

## How to Build (No Local Linux Needed)

1. Create a new GitHub repository and push the contents of `SM-P615-OneUI8-Builder/`.
2. Open the **Actions** tab → select **Build SM-P615 One UI 8 ROM** → click **Run workflow**.
3. Keep the defaults (`STOCK_CSC=DBT`, `TARGET_DEVICE=SM-P625`, `TARGET_CSC_OR_URL=EUX`, `BUILD_KERNEL=True`, `USE_UI_8_TETHERING_APEX=True`, `OUTPUT_FILESYSTEM=erofs`) or adjust to your region/preferences.
4. Once finished (~20–35 minutes), download the `GalaxyPort-OneUI8-SM-P615` artifact containing `GalaxyPort-OneUI8-SM-P615-TWRP.zip`.

---

## Before Flashing on Your `SM-P615`

1. Verify your tablet is **SM-P615 (`gta4xl`, 2020 LTE Exynos 9611)** — do **not** flash on `SM-P610`, `SM-P613`, `SM-P619`, or `SM-P625`.
2. Ensure the tablet is already updated to **official Android 13 stock firmware** (for matching bootloader/modem/TEE).
3. Unlock the bootloader, flash **TWRP / OrangeFox** for `gta4xl` + `vbmeta_disabled.img` via Odin.
4. In recovery, **back up `EFS`** first (protects your IMEI), then flash `GalaxyPort-OneUI8-SM-P615-TWRP.zip`, **Format Data** (`yes`), and reboot.
5. If first boot fails or LTE RIL crashes, pull logs over USB (`adb logcat -b all > logcat.txt` and `adb shell dmesg > dmesg.txt`) so we can inspect and patch the exact SELinux denial or RIL/prop mismatch.
