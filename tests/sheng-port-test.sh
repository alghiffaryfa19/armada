#!/usr/bin/env bash
# Verify the Xiaomi Pad 6S Pro (sheng) stock-ABL port wiring:
# required files, shell syntax, device-env mapping, ABL bootimg geometry,
# kernel build config, and Containerfile package ref contract.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DEV_DIR="${ROOT}/system_files/usr/lib/armada/devices"
DEVICE=sm8550-xiaomi-sheng
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1. Required files exist.
for f in \
    "kernel-sheng/BUILD.env" \
    "kernel-sheng/Containerfile" \
    "kernel-sheng/build.sh" \
    "kernel-sheng/sm8550.config" \
    "kernel-sheng/sheng-armada.config.overrides" \
    "kernel-sheng/patches/fix-nanosic-key-repeat.patch" \
    "system_files/usr/lib/armada/devices/${DEVICE}.conf" \
    "system_files/usr/lib/armada/bootimg-args.${DEVICE}" \
    "system_files/usr/lib/armada/supported-dtbs.${DEVICE}" \
    "build_files/72-sheng-packages.sh" \
    ".github/scripts/armada-export-flashable.sh" \
    ".github/workflows/build-sheng-container.yml" \
    ".github/workflows/build-sheng-flashable.yml" \
    "docs/flashing-xiaomi-sheng.md"; do
    [ -e "${ROOT}/${f}" ] || fail "missing file: ${f}"
done

# 2. Shell scripts pass syntax check.
for s in \
    "kernel-sheng/build.sh" \
    "build_files/72-sheng-packages.sh" \
    "build_files/build.sh" \
    ".github/scripts/armada-export-flashable.sh"; do
    bash -n "${ROOT}/${s}" || fail "syntax error in ${s}"
done

# 3. Kernel config and BUILD.env sanity.
# shellcheck source=/dev/null
. "${ROOT}/kernel-sheng/BUILD.env"
[[ "${KERNEL_REPO}" == *sm8550-mainline* ]] || fail "unexpected KERNEL_REPO: ${KERNEL_REPO}"
[ -f "${ROOT}/kernel-sheng/${KERNEL_CONFIG}" ] || fail "missing ${KERNEL_CONFIG}"
grep -q '^CONFIG_DRM_MSM=y' "${ROOT}/kernel-sheng/${KERNEL_CONFIG}" || fail "sm8550.config missing CONFIG_DRM_MSM=y"
grep -q '^CONFIG_EXT4_FS=y' "${ROOT}/kernel-sheng/${KERNEL_CONFIG}" || fail "sm8550.config missing CONFIG_EXT4_FS=y"

# 4. device-env maps Xiaomi Pad 6S Pro model strings to sm8550-xiaomi-sheng.
for model in "Xiaomi Pad 6S Pro" "Xiaomi Pad 6S Pro 12.4"; do
    ARMADA_MODEL="${model}" ARMADA_DEVICE_DIR="${DEV_DIR}" \
        bash "${ROOT}/system_files/usr/libexec/armada/device-env" > "${WORK}/env.out"
    grep -q 'ARMADA_DEVICE_ID=sm8550-xiaomi-sheng' "${WORK}/env.out" \
        || fail "device-env did not map model '${model}'"
    grep -q 'ARMADA_SOC_CLASS=SM8550' "${WORK}/env.out" \
        || fail "device-env missing SM8550 for '${model}'"
    grep -q 'ARMADA_VENDOR_ID=xiaomi' "${WORK}/env.out" \
        || fail "device-env missing vendor xiaomi for '${model}'"
done

# 5. Stock ABL bootimg geometry and DTB list.
grep -qx 'sm8550-xiaomi-sheng' "${ROOT}/system_files/usr/lib/armada/supported-dtbs.${DEVICE}" \
    || fail "supported-dtbs.${DEVICE} does not list sm8550-xiaomi-sheng"
# shellcheck source=/dev/null
. "${ROOT}/system_files/usr/lib/armada/bootimg-args.${DEVICE}"
[[ "${ARMADA_BOOTIMG_ARGS}" == *"--base 0x00000000"* ]] || fail "missing ABL base 0x00000000"
[[ "${ARMADA_BOOTIMG_ARGS}" == *"--pagesize 4096"* ]] || fail "missing ABL pagesize 4096"
[[ "${ARMADA_BOOTIMG_ARGS}" == *"--tags_offset 0x01e00000"* ]] || fail "missing ABL tags_offset 0x01e00000"
[[ "${ARMADA_BOOTIMG_ARGS}" == *"--header_version 0"* ]] || fail "missing ABL header_version 0"

# 6. Containerfile *_REF count still matches packages/*/.
expected=$(grep -c '^ARG [A-Z0-9_]*_REF$' "${ROOT}/Containerfile")
got=0
for dir in "${ROOT}"/packages/*/; do
    [ -f "${dir}/build.sh" ] || continue
    [ ! -f "${dir}/RELEASE.env" ] || continue
    got=$((got + 1))
done
[ "${expected}" -eq "${got}" ] || fail "Containerfile expects ${expected} _REF args, packages/ has ${got}"

echo "OK: sheng port verification passed"
