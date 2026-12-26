#!/bin/bash
# Export an Armada sheng container image into a fastboot-flashable plain ext4
# rootfs.img and a stock-ABL Android boot_b.img (no bootc, no OSTree, no OTA).
#
# Usage:
#   armada-export-flashable.sh <container-ref> <output-dir> [root-part] [quiet|verbose] [device]
#
# Defaults: root-part=userdata (single boot; pass "linux" for dual boot),
# mode=quiet, device=sm8550-xiaomi-sheng.
set -euxo pipefail

REF="${1:?container ref}"
OUT="${2:?output dir}"
ROOT_PART="${3:-userdata}"
MODE="${4:-quiet}"
DEVICE="${5:-${ARMADA_DEVICE:-sm8550-xiaomi-sheng}}"
IMG_SIZE="${IMG_SIZE:-16G}"

if [ -z "${ROOT_PART}" ] || ! [[ "${ROOT_PART}" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "ERROR: invalid root partition '${ROOT_PART}' (use letters, digits, '_' or '-')" >&2
    exit 1
fi

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DEV_LIB="${REPO}/system_files/usr/lib/armada"
DEV_CONF="${DEV_LIB}/devices/${DEVICE}.conf"
DTB_LIST_SRC="${DEV_LIB}/supported-dtbs.${DEVICE}"
ARGS_SRC="${DEV_LIB}/bootimg-args.${DEVICE}"
[ -r "${DEV_CONF}" ] || { echo "ERROR: missing device profile: ${DEV_CONF}" >&2; exit 1; }
[ -r "${DTB_LIST_SRC}" ] || { echo "ERROR: missing DTB list: ${DTB_LIST_SRC}" >&2; exit 1; }
[ -r "${ARGS_SRC}" ] || { echo "ERROR: missing bootimg args: ${ARGS_SRC}" >&2; exit 1; }

# shellcheck source=/dev/null
. "${DEV_CONF}"
BOOT_PARTS="${ARMADA_BOOT_PARTS:-boot_b}"
DTBO_PARTS="${ARMADA_DTBO_PARTS:-dtbo_b}"
# shellcheck source=/dev/null
. "${ARGS_SRC}"
DEVICE_BOOTIMG_ARGS="${ARMADA_BOOTIMG_ARGS}"
DEVICE_CMDLINE_MAX="${ARMADA_CMDLINE_MAX:-512}"
DEVICE_DTB="$(head -1 "${DTB_LIST_SRC}")"
[ -n "${DEVICE_DTB}" ] || { echo "ERROR: empty DTB list: ${DTB_LIST_SRC}" >&2; exit 1; }

ROOTFS="${OUT}/rootfs.img"
MNT="${OUT}/mnt"
mkdir -p "${OUT}" "${MNT}"

CID=""
cleanup() {
    if mountpoint -q "${MNT}" 2>/dev/null; then
        umount "${MNT}" || true
    fi
    if [ -n "${CID}" ]; then
        podman rm -f "${CID}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

echo "==> [1/6] Pull Armada container ${REF}"
podman pull "${REF}"
CID=$(podman create "${REF}")

echo "==> [2/6] Create ext4 rootfs image"
CONTENT_BYTES=$(podman export "${CID}" | wc -c 2>/dev/null || echo 0)
CONTENT_BYTES=$((CONTENT_BYTES + 2 * 1024 * 1024 * 1024))
GIGS=$(( (CONTENT_BYTES + 1023) / 1024 / 1024 / 1024 ))
if [ "${GIGS}" -gt 0 ] && [ "${IMG_SIZE}" = "16G" ]; then
    IMG_SIZE="${GIGS}G"
fi
truncate -s "${IMG_SIZE}" "${ROOTFS}"
mkfs.ext4 -F -L armada "${ROOTFS}"
mount -o loop "${ROOTFS}" "${MNT}"

echo "==> [3/6] Export container tree"
podman export "${CID}" | tar -x -C "${MNT}" --xattrs --selinux 2>/dev/null || \
    podman export "${CID}" | tar -x -C "${MNT}" --xattrs
podman rm "${CID}"
CID=""

echo "==> [4/6] Configure plain ext4 rootfs (no bootc/OSTree)"
rm -rf "${MNT}/boot"
mkdir -p "${MNT}/boot"
printf 'PARTLABEL=%s / ext4 defaults,x-systemd.growfs 0 1\n' "${ROOT_PART}" > "${MNT}/etc/fstab"

for svc in steamos-update steamos-select-branch; do
    cat > "${MNT}/usr/bin/${svc}" <<'EOF'
#!/bin/bash
echo "OTA is not available in this build (plain ext4 rootfs). Re-flash the image to upgrade." >&2
exit 1
EOF
    chmod 0755 "${MNT}/usr/bin/${svc}"
done

# Disable OSTree/ESP-only units that do not apply to a plain ext4 rootfs.
for unit in \
    armada-update-reserve.service \
    armada-bootimg-sync.service \
    armada-esp-rename.service \
    bootc-generic-growpart.service; do
    rm -f "${MNT}/etc/systemd/system/multi-user.target.wants/${unit}" \
          "${MNT}/etc/systemd/system/local-fs.target.wants/${unit}"
done

if [ -f "${MNT}/etc/selinux/config" ]; then
    sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' "${MNT}/etc/selinux/config"
fi

echo "==> [5/6] Bake stock-ABL boot_b.img"
KVER=$(ls "${MNT}/usr/lib/modules" | head -1)
[ -n "${KVER}" ] || { echo "ERROR: no kernel under /usr/lib/modules" >&2; exit 1; }
VMLINUZ="${MNT}/usr/lib/modules/${KVER}/vmlinuz"
INITRD="${MNT}/usr/lib/modules/${KVER}/initramfs.img"
DTB="${MNT}/usr/lib/modules/${KVER}/dtb/qcom/${DEVICE_DTB}.dtb"
[ -f "${VMLINUZ}" ] || { echo "ERROR: missing kernel image: ${VMLINUZ}" >&2; exit 1; }
[ -f "${INITRD}" ] || { echo "ERROR: missing initramfs: ${INITRD}" >&2; exit 1; }
[ -f "${DTB}" ] || { echo "ERROR: missing DTB: ${DTB}" >&2; exit 1; }

if [ -n "${BOOT_CMDLINE:-}" ]; then
    CMDLINE="${BOOT_CMDLINE}"
else
    CMDLINE="root=PARTLABEL=${ROOT_PART} rootwait rw fsck.repair=yes console=tty0 udmabuf.size_limit_mb=256 allow_mismatched_32bit_el0 psi=1 cgroup_disable=pressure cgroup.memory=nokmem,nosocket cpufreq.default_governor=schedutil swiotlb=8192"
    if [ "${MODE}" = "quiet" ]; then
        CMDLINE="${CMDLINE} quiet loglevel=3"
    else
        CMDLINE="${CMDLINE} loglevel=7"
    fi
fi

if [ "${#CMDLINE}" -gt "${DEVICE_CMDLINE_MAX}" ]; then
    echo "ERROR: cmdline length ${#CMDLINE} exceeds limit ${DEVICE_CMDLINE_MAX}" >&2
    exit 1
fi

KERNEL_GZ=$(mktemp)
gzip -c "${VMLINUZ}" > "${KERNEL_GZ}"
cat "${DTB}" >> "${KERNEL_GZ}"

# shellcheck disable=SC2086
python3 "${REPO}/build_files/vendor/mkbootimg/mkbootimg.py" \
    --kernel "${KERNEL_GZ}" \
    --ramdisk "${INITRD}" \
    ${DEVICE_BOOTIMG_ARGS} \
    --os_patch_level "$(date '+%Y-%m')" \
    --cmdline "${CMDLINE}" \
    -o "${OUT}/boot_b.img"
rm -f "${KERNEL_GZ}"

echo "==> [6/6] Unmount, shrink rootfs, and generate flash scripts"
sync
umount "${MNT}"
rmdir "${MNT}"

e2fsck -f -y "${ROOTFS}" >/dev/null 2>&1 || true
if command -v resize2fs >/dev/null 2>&1; then
    resize2fs -M "${ROOTFS}"
fi
sz=$(stat -c %s "${ROOTFS}")
pad=$(( (sz + 4095) / 4096 * 4096 ))
[ "${pad}" -gt "${sz}" ] && truncate -s "${pad}" "${ROOTFS}"
e2fsck -f -y "${ROOTFS}" >/dev/null 2>&1 || true

BOOT_FLASH_LINES=""
for p in ${BOOT_PARTS}; do
    BOOT_FLASH_LINES+="fastboot flash ${p} boot_b.img"$'\n'
done
DTBO_ERASE_LINES=""
for p in ${DTBO_PARTS}; do
    DTBO_ERASE_LINES+="fastboot erase ${p}"$'\n'
done

cat > "${OUT}/flash.sh" <<SH
#!/bin/bash
# Flash Armada to ${ARMADA_DEVICE_NAME:-${DEVICE}} using stock Android Bootloader (ABL).
# Root partition: ${ROOT_PART}
set -euo pipefail
cd "\$(dirname "\$0")"
sha256sum -c SHA256SUMS
${DTBO_ERASE_LINES}${BOOT_FLASH_LINES}fastboot erase ${ROOT_PART}
fastboot flash ${ROOT_PART} rootfs.img
fastboot set_active b
fastboot reboot
SH
chmod 0755 "${OUT}/flash.sh"

cat > "${OUT}/flash.bat" <<'BATHEAD'
@echo off
chcp 65001 >nul
title Armada @DEVICE@ fastboot flash (@ROOT_PART@)
echo.
echo  =============================================
echo   Armada @DEVICE@ fastboot flash (@ROOT_PART@)
echo  =============================================
echo.
where fastboot >nul 2>&1 || if not exist fastboot.exe (
  echo  [ERROR] fastboot not found. Install Android platform-tools and add to PATH.
  pause
  exit /b 1
)
if not exist boot_b.img (
  echo  [ERROR] boot_b.img is missing.
  pause
  exit /b 1
)
if not exist rootfs.img (
  echo  [ERROR] rootfs.img is missing. Run merge-rootfs.bat first if downloaded in parts.
  pause
  exit /b 1
)
fastboot devices
BATHEAD
for p in ${DTBO_PARTS}; do
    printf 'fastboot erase %s\n' "${p}" >> "${OUT}/flash.bat"
done
for p in ${BOOT_PARTS}; do
    printf 'fastboot flash %s boot_b.img\n' "${p}" >> "${OUT}/flash.bat"
done
cat >> "${OUT}/flash.bat" <<BATTAIL
fastboot erase ${ROOT_PART}
fastboot flash ${ROOT_PART} rootfs.img
fastboot set_active b
fastboot reboot
echo.
echo  Done. First boot expands the filesystem and may take several minutes.
pause
BATTAIL
sed -i "s/@DEVICE@/${DEVICE}/g; s/@ROOT_PART@/${ROOT_PART}/g" "${OUT}/flash.bat"

cd "${OUT}"
sha256sum boot_b.img rootfs.img flash.sh flash.bat > SHA256SUMS
cat > MANIFEST.txt <<EOF
Armada (stock ABL container export, no OTA): ${REF}
device: ${ARMADA_DEVICE_NAME:-${DEVICE}} (${DEVICE})
root: PARTLABEL=${ROOT_PART} ext4 growfs
boot: boot_b.img ${DEVICE_BOOTIMG_ARGS}
cmdline: ${CMDLINE}
kernel: ${KVER}
EOF

ls -lh "${OUT}"
