# Flashing Armada on Xiaomi Pad 6S Pro (sheng)

This port targets the Xiaomi Pad 6S Pro (`sheng`, SM8550) using the stock
Xiaomi Android Bootloader (ABL). No U-Boot, OpenABL, or UEFI ESP is needed.

## Architecture

- **Kernel (`kernel-sheng/`)**: Built from `alghiffaryfa19/sm8550-mainline`
  (`sheng-7.3.4` by default) with LLVM/clang, `sm8550.config`,
  `fix-nanosic-key-repeat.patch`, and `sheng-armada.config.overrides`.
- **Device packages (`build_files/72-sheng-packages.sh`)**: Installs Fedora
  device packages from the `a0d8c926/sheng-fedora-packages` and
  `pocketblue/common` COPR repositories (`xiaomi-sheng-firmware`,
  `alsa-xiaomi-sheng`, `sheng-sensors`, `sheng-device-support`,
  `xiaomi-mipps-auth`, `xiaomi-pen-status`, `xiaomi-sheng-fingerprint`,
  `qbootctl`, and SSC-enabled `iio-sensor-proxy`), while preserving Armada's
  ABL kernel, patched `libssc`, `fastrpc`, and `qcom-va-driver`.
- **Boot & Rootfs (`.github/scripts/armada-export-flashable.sh`)**:
  - `boot_b.img`: Android header-v0 boot image (`base 0x00000000`,
    `pagesize 4096`, `kernel_offset 0x00008000`, `tags_offset 0x01e00000`)
    containing `gzip(Image) + sm8550-xiaomi-sheng.dtb` and the Armada initramfs.
  - `rootfs.img`: Plain ext4 filesystem with `x-systemd.growfs` (no bootc OTA;
    upgrade by re-flashing).

## Building in GitHub Actions

1. Open the **Actions** tab and select **Build sheng container**
   (`.github/workflows/build-sheng-container.yml`).
2. Click **Run workflow**:
   - `boot_mode`: choose `single` (`root=PARTLABEL=userdata rootwait rw fsck.repair=yes`, replaces Android) or
     `dual` (`root=PARTLABEL=linux rootwait rw fsck.repair=yes`, requires a `linux` partition created in TWRP with
     `parted`).
   - `export_flashable`: keep `true` to automatically export `boot_b.img` and
     `rootfs.img` once the container build finishes.
   - `publish_release`: set `true` to split `rootfs.img` into 1.9 GB chunks and
     upload all files to a GitHub Release.
3. To re-export `boot_b.img` and `rootfs.img` from an already built
   `:sheng-latest` container without rebuilding the kernel or container, run
   **Build sheng flashable** (`.github/workflows/build-sheng-flashable.yml`).

## Flashing via fastboot

Prerequisites:
- Unlocked bootloader with stock Xiaomi ABL.
- `fastboot` installed on the host PC.
- For dual boot (`linux` partition), create the `linux` partition on
  `/dev/block/sda` first using `parted` in TWRP.

Verify checksums and flash from the extracted output directory:

```bash
sha256sum -c SHA256SUMS
./flash.sh
```

Equivalent manual commands (replace `userdata` with `linux` for dual boot):

```bash
fastboot erase dtbo_b
fastboot flash boot_b boot_b.img
fastboot erase userdata
fastboot flash userdata rootfs.img
fastboot set_active b
fastboot reboot
```

On Windows, run `merge-rootfs.bat` (if downloaded in split parts) and then
`flash.bat`.

## Switching back to Android (dual boot)

```bash
fastboot set_active a
fastboot reboot
```
