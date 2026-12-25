#!/bin/bash
# Install Fedora device-specific packages and services for Xiaomi Pad 6S Pro
# (sheng), following mumuxiao722/fedora-sheng and GhfunNiHe/sheng-fedora-packages.
# Runs only when ARMADA_DEVICE=sm8550-xiaomi-sheng, after 70-cleanup.sh so
# sheng's Cirrus speaker firmware is preserved and Armada's patched libssc,
# fastrpc, qcom-va-driver, and ABL kernel remain intact.
set -euxo pipefail

COPR_SHENG_ID="copr:copr.fedorainfracloud.org:a0d8c926:sheng-fedora-packages"
COPR_SHENG_URL="https://download.copr.fedorainfracloud.org/results/a0d8c926/sheng-fedora-packages"
COPR_PB_ID="copr:copr.fedorainfracloud.org:pocketblue:common"
COPR_PB_URL="https://download.copr.fedorainfracloud.org/results/pocketblue/common"

# ---- 1. Configure COPR repositories -----------------------------------------
cat > "/etc/yum.repos.d/_${COPR_SHENG_ID}.repo" <<EOF
[${COPR_SHENG_ID}]
name=Copr repo for sheng-fedora-packages owned by a0d8c926
baseurl=${COPR_SHENG_URL}/fedora-\$releasever-\$basearch/
type=rpm-md
skip_if_unavailable=True
gpgcheck=1
gpgkey=${COPR_SHENG_URL}/pubkey.gpg
repo_gpgcheck=0
enabled=1
enabled_metadata=1
# Keep Armada's ABL kernel, patched libssc, and qcom-va-driver.
excludepkgs=kernel-sm8550* libssc* libva-v4l2-iris*
EOF

cat > "/etc/yum.repos.d/_${COPR_PB_ID}.repo" <<EOF
[${COPR_PB_ID}]
name=Copr repo for common owned by pocketblue
baseurl=${COPR_PB_URL}/fedora-\$releasever-\$basearch/
type=rpm-md
skip_if_unavailable=True
gpgcheck=1
gpgkey=${COPR_PB_URL}/pubkey.gpg
repo_gpgcheck=0
enabled=1
enabled_metadata=1
includepkgs=iio-sensor-proxy
EOF

# ---- 2. Install non-conflicting Fedora RPMs ---------------------------------
dnf5 -y --setopt=install_weak_deps=False install \
    alsa-xiaomi-sheng \
    xiaomi-mipps-auth \
    xiaomi-pen-status \
    xiaomi-sheng-fingerprint \
    qbootctl \
    acl \
    alsa-utils \
    python3-gobject \
    pulseaudio-utils

# Replace Fedora's non-SSC iio-sensor-proxy with pocketblue's SSC build without
# removing reverse dependencies (sddm, kwin, plasma-desktop, plasma-workspace).
if rpm -q iio-sensor-proxy >/dev/null 2>&1; then
    rpm -e --nodeps iio-sensor-proxy
fi
dnf5 -y --setopt=install_weak_deps=False \
    --setopt=fedora.excludepkgs=iio-sensor-proxy \
    --setopt=updates.excludepkgs=iio-sensor-proxy \
    install iio-sensor-proxy

for must_keep in sddm kwin plasma-desktop plasma-workspace; do
    rpm -q "${must_keep}" >/dev/null || { echo "ERROR: ${must_keep} was removed" >&2; exit 1; }
done

# ---- 3. Unpack COPR RPMs whose file layout overlaps Armada ------------------
# xiaomi-sheng-firmware overlaps qcom-firmware/atheros-firmware paths;
# sheng-sensors symlinks /usr/share/hexagon-dsp (a directory in Armada);
# sheng-device-support requires U-Boot's kernel-sm8550 RPM.
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

dnf5 -y download --destdir="${WORK}/rpms" \
    --disablerepo='*' \
    --enablerepo="${COPR_SHENG_ID}" \
    xiaomi-sheng-firmware.noarch sheng-sensors.noarch sheng-device-support.aarch64

unpack_rpm() {
    local pattern="$1" dest="$2"
    local rpm_file
    rpm_file=$(find "${WORK}/rpms" -maxdepth 1 -name "${pattern}" ! -name '*.src.rpm' | head -1)
    [ -n "${rpm_file}" ] || { echo "ERROR: missing downloaded RPM matching ${pattern}" >&2; exit 1; }
    mkdir -p "${dest}"
    ( cd "${dest}" && rpm2cpio "${rpm_file}" | cpio -idmu --quiet )
}

unpack_rpm "xiaomi-sheng-firmware-*.rpm" "${WORK}/fw"
cp -a "${WORK}/fw/usr/lib/firmware/." /usr/lib/firmware/
# nt36532e driver looks for novatek/nt36532e.bin on firmware recovery.
if [ -f /usr/lib/firmware/novatek/novatek_nt36532_n81a_fw_csot.bin ] && \
   [ ! -f /usr/lib/firmware/novatek/nt36532e.bin ]; then
    cp /usr/lib/firmware/novatek/novatek_nt36532_n81a_fw_csot.bin \
       /usr/lib/firmware/novatek/nt36532e.bin
fi

unpack_rpm "sheng-sensors-*.rpm" "${WORK}/sensors"
rm -f "${WORK}/sensors/usr/share/hexagon-dsp"
cp -a "${WORK}/sensors/usr/." /usr/
if [ -f "${WORK}/sensors/usr/share/qcom/conf.d/sheng.yaml" ]; then
    install -Dm0644 "${WORK}/sensors/usr/share/qcom/conf.d/sheng.yaml" \
        /usr/share/hexagon-dsp/conf.d/sheng.yaml
fi
# sheng.yaml sets DSP_LIBRARY_PATH="/sm8550/Xiaomi/sheng/", which libadsprpc
# resolves under /usr/share/hexagon-dsp/.
mkdir -p /usr/share/hexagon-dsp/sm8550
ln -sfn /usr/share/qcom/sm8550/Xiaomi /usr/share/hexagon-dsp/sm8550/Xiaomi
# Start adsprpcd-sensorspd on udev hotplug instead of blocking multi-user.target.
install -d /usr/lib/systemd/system/adsprpcd-sensorspd.service.d
cat > /usr/lib/systemd/system/adsprpcd-sensorspd.service.d/10-nonblocking.conf <<'EOF'
[Unit]
JobTimeoutSec=10s
EOF
cat > /usr/lib/udev/rules.d/82-sheng-adsprpcd-sensorspd.rules <<'EOF'
ACTION=="add", SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp", TAG+="systemd", ENV{SYSTEMD_WANTS}+="adsprpcd-sensorspd.service"
EOF

unpack_rpm "sheng-device-support-*.rpm" "${WORK}/support"
# Armada disables getty@tty1 so armada-splash and gamescope own tty1.
rm -rf "${WORK}/support/usr/lib/systemd/system/getty@tty1.service.d"
cp -a "${WORK}/support/usr/." /usr/
if [ -d "${WORK}/support/etc" ]; then
    cp -a "${WORK}/support/etc/." /etc/
fi
# /mnt is a symlink to /var/mnt on fedora-bootc; systemd rejects non-canonical
# Where=/mnt/persist, so install the mount unit at /var/mnt/persist instead.
rm -f /usr/lib/systemd/system/mnt-persist.mount
cat > /usr/lib/systemd/system/var-mnt-persist.mount <<'EOF'
[Unit]
Description=Xiaomi Pad 6S Pro persist partition (read-only)

[Mount]
What=/dev/disk/by-partlabel/persist
Where=/var/mnt/persist
Type=ext4
Options=ro,noload,nosuid,nodev,noexec,x-systemd.device-timeout=10s

[Install]
WantedBy=multi-user.target
EOF

# Do not block ath12k_wifi7 loading if var-mnt-persist.mount fails.
sed -i 's|^RequiresMountsFor=/mnt/persist|Wants=var-mnt-persist.mount\nAfter=var-mnt-persist.mount|' \
    /usr/lib/systemd/system/sheng-wlan.service

# hid_nanosic_wn8030 probes during initramfs before nanosic/MCU_Upgrade.bin is
# available on the real rootfs; reload it before starting xiaomi_devauth.
install -d /usr/lib/systemd/system/sheng-devauth.service.d
cat > /usr/lib/systemd/system/sheng-devauth.service.d/20-load-nanosic.conf <<'EOF'
[Service]
ExecStartPre=-/usr/sbin/modprobe -r hid_nanosic_wn8030
ExecStartPre=/usr/sbin/modprobe hid_nanosic_wn8030
EOF
# Create /mnt/persist, /odm, and /mnt/vendor symlinks at boot via tmpfiles.d so bootc container lint stays clean.
cat > /usr/lib/tmpfiles.d/sheng-paths.conf <<'EOF'
d /var/mnt/persist 0755 root root -
d /odm/etc/sensors 0755 root root -
L+ /odm/etc/sensors/config - - - - /usr/share/qcom/sm8550/Xiaomi/sheng/config
d /var/mnt/vendor 0755 root root -
L+ /var/mnt/vendor/persist - - - - /mnt/persist
d /var/lib/kbd-backlight 0755 root root -
EOF

# ---- 4. Remote access (sshd + RNDIS USB gadget) and Steam offline fallback --
install -d /etc/modules-load.d
echo uinput > /etc/modules-load.d/uinput.conf

cat > /usr/libexec/armada-usbgadget <<'GADGET'
#!/bin/bash
set -e
GADGET=/sys/kernel/config/usb_gadget/armada
up() {
    modprobe libcomposite || true
    mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config || true
    local udc=""
    for _ in $(seq 15); do
        udc=$(ls /sys/class/udc 2>/dev/null | head -1 || true)
        [ -n "$udc" ] && break
        sleep 1
    done
    [ -n "$udc" ] || { echo "armada-usbgadget: no UDC found" >&2; return 1; }
    mkdir -p "$GADGET"
    echo 0x1d6b > "$GADGET/idVendor"
    echo 0x0104 > "$GADGET/idProduct"
    mkdir -p "$GADGET/strings/0x409"
    echo armada > "$GADGET/strings/0x409/manufacturer"
    echo armada > "$GADGET/strings/0x409/product"
    mkdir -p "$GADGET/configs/c.1/strings/0x409"
    echo armada > "$GADGET/configs/c.1/strings/0x409/configuration"
    mkdir -p "$GADGET/functions/rndis.usb0"
    ln -sf "$GADGET/functions/rndis.usb0" "$GADGET/configs/c.1/"
    printf '%s\n' "$udc" > "$GADGET/UDC"
    for _ in $(seq 10); do
        [ -d /sys/class/net/usb0 ] && break
        sleep 0.5
    done
    ip link set usb0 up 2>/dev/null || true
    ip addr replace 192.168.42.1/24 dev usb0 2>/dev/null || true
}
down() {
    [ -d "$GADGET" ] || return 0
    echo "" > "$GADGET/UDC" || true
    rm -f "$GADGET/configs/c.1/rndis.usb0" || true
    rmdir "$GADGET/functions/rndis.usb0" "$GADGET/configs/c.1/strings/0x409" \
          "$GADGET/configs/c.1" "$GADGET/strings/0x409" "$GADGET" 2>/dev/null || true
}
case "${1:-}" in
    up) up ;;
    down) down ;;
esac
GADGET
chmod 0755 /usr/libexec/armada-usbgadget

install -d /etc/systemd/network
cat > /etc/systemd/network/10-armada-usbgadget.link <<'EOF'
[Match]
OriginalName=usb0

[Link]
NamePolicy=keep
EOF

install -d /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/99-armada-usbgadget.conf <<'EOF'
[keyfile]
unmanaged-devices=interface-name:usb0
EOF

cat > /usr/lib/systemd/system/armada-usbgadget.service <<'UNIT'
[Unit]
Description=USB Ethernet gadget (RNDIS) for host access
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/libexec/armada-usbgadget up
ExecStop=/usr/libexec/armada-usbgadget down

[Install]
WantedBy=multi-user.target
UNIT

cat > /usr/bin/steam-now <<'STEAM'
#!/bin/bash
set -u
if curl -m 3 -sI https://store.steampowered.com >/dev/null 2>&1; then
    exec /usr/bin/steam -steamdeck "$@"
else
    logger -t steam-now "Steam CDN unreachable; starting offline"
    exec /usr/bin/steam -steamdeck -offline "$@"
fi
STEAM
chmod 0755 /usr/bin/steam-now

# ---- 5. Enable sheng services and relax SELinux for container export --------
# Armada masks adsprpcd.service for handhelds using hexagonrpcd/armada-ssc;
# sheng uses fastrpc's adsprpcd (rootpd) + adsprpcd-sensorspd while keeping
# adsprpcd_audiopd masked.
systemctl unmask adsprpcd.service || true

for unit in \
    var-mnt-persist.mount \
    adsprpcd.service \
    qbootctl.service \
    sheng-wlan.service \
    bootmac-fix-bluetooth.service \
    sheng-suspend-tuning.service \
    sheng-devauth.service \
    qteesupplicant.service \
    sfsconfig.service \
    xiaomi-charger-mode.service \
    xiaomi-sheng-thp.service \
    xiaomi-sheng-keyboard-helper-angle.service \
    xiaomi-mipps-auth.service \
    iio-sensor-proxy.service \
    sshd.service \
    armada-usbgadget.service; do
    if [ -f "/usr/lib/systemd/system/${unit}" ]; then
        systemctl enable "${unit}"
    fi
done

for uunit in \
    xiaomi-sheng-keyboard-helper-micmute.service \
    kbd-backlight-sync.service; do
    if [ -f "/usr/lib/systemd/user/${uunit}" ]; then
        systemctl --global enable "${uunit}"
    fi
done

if [ -f /etc/selinux/config ]; then
    sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
fi
