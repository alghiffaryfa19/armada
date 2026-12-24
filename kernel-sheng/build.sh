#!/bin/bash
# Build the Xiaomi Pad 6S Pro (sheng) kernel for stock Android Bootloader (ABL)
# into the tarball layout build_files/20-install-kernel.sh consumes, plus
# Image.gz-dtb_sheng for direct ABL boot.img packaging.
#
# Usage: kernel-sheng/build.sh [OUT_DIR]

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=BUILD.env
. "${SCRIPT_DIR}/BUILD.env"

OUT_DIR="${1:-${SCRIPT_DIR}/out}"
WORK_DIR="${WORK_DIR:-/var/tmp/armada-sheng-kernel}"
JOBS=$(nproc)
HOST_ARCH=$(uname -m)

mkdir -p "${WORK_DIR}" "${OUT_DIR}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-armada}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-sheng-builder}"

MAKE_ARGS=(-j"${JOBS}" ARCH=arm64)

if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
    MAKE_ARGS+=(LLVM=1)
    if command -v ccache >/dev/null 2>&1; then
        MAKE_ARGS+=(CC="ccache clang")
    else
        MAKE_ARGS+=(CC="clang")
    fi
    echo "==> Building with LLVM/clang (${JOBS} jobs, host=${HOST_ARCH})"
elif [[ "${HOST_ARCH}" == "aarch64" ]]; then
    if command -v ccache >/dev/null 2>&1; then
        MAKE_ARGS+=(CC="ccache gcc")
    fi
    echo "==> Building natively with gcc (${JOBS} jobs)"
else
    command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || {
        echo "ERROR: need clang+lld or aarch64-linux-gnu-gcc" >&2
        exit 1
    }
    MAKE_ARGS+=(CROSS_COMPILE=aarch64-linux-gnu-)
    if command -v ccache >/dev/null 2>&1; then
        MAKE_ARGS+=(CC="ccache aarch64-linux-gnu-gcc")
    fi
    echo "==> Cross-compiling with aarch64-linux-gnu-gcc (${JOBS} jobs)"
fi

# ---- 1. Fetch kernel source -------------------------------------------------
echo "==> Fetching ${KERNEL_REPO} @ ${KERNEL_BRANCH}"
SRC="${WORK_DIR}/linux-${KERNEL_BRANCH#sheng-}"
if [ -n "${FAST:-}" ] && [ -d "${SRC}" ]; then
    echo "==> FAST=1: reusing ${SRC}"
else
    rm -rf "${SRC}"
    git clone --depth 1 --branch "${KERNEL_BRANCH}" "${KERNEL_REPO}" "${SRC}"
fi
cd "${SRC}"

# ---- 2. Apply local patches -------------------------------------------------
if [ -z "${FAST:-}" ] && [ -d "${SCRIPT_DIR}/patches" ]; then
    for p in "${SCRIPT_DIR}/patches"/*.patch; do
        [ -f "${p}" ] || continue
        if patch -p1 --batch --forward --dry-run -s < "${p}" >/dev/null 2>&1; then
            echo "==> Applying patch $(basename "${p}")"
            patch -p1 --batch --forward -s < "${p}"
        else
            echo "==> Skipping $(basename "${p}") (already applied or not applicable to ${KERNEL_BRANCH})"
        fi
    done
fi

# ---- 3. Config: sheng board config + Armada runtime overrides ---------------
[[ -f "${SCRIPT_DIR}/${KERNEL_CONFIG}" ]] || {
    echo "ERROR: ${KERNEL_CONFIG} missing in ${SCRIPT_DIR}" >&2
    exit 1
}
cp "${SCRIPT_DIR}/${KERNEL_CONFIG}" .config

fragment=$(mktemp)
preset=$(mktemp)
trap 'rm -f "${fragment}" "${preset}"' EXIT

while IFS= read -r line; do
    [[ -z "${line:-}" || "${line}" == \#* ]] && continue
    sym="${line%%=*}"
    [[ "${sym}" == CONFIG_* ]] || continue
    if grep -qE "^(# )?${sym}=|^# ${sym} is not set" .config; then
        printf '%s\n' "${line}" >> "${fragment}"
    else
        value="${line#*${sym}=}"
        case "${value}" in
            y) printf '%s\n' "scripts/config --enable ${sym}" >> "${preset}" ;;
            m) printf '%s\n' "scripts/config --module ${sym}" >> "${preset}" ;;
            *) printf '%s\n' "scripts/config --set-val ${sym} \"${value}\"" >> "${preset}" ;;
        esac
    fi
done < "${SCRIPT_DIR}/${KERNEL_OVERRIDES}"

# Ensure LOCALVERSION_AUTO is disabled for stable KVER and ccache hits.
scripts/config --disable LOCALVERSION_AUTO

if [ -s "${preset}" ]; then
    echo "==> Pre-setting Armada symbols absent from base config"
    bash "${preset}"
fi

if [ -s "${fragment}" ]; then
    export ARCH=arm64
    echo "==> Merging Armada config fragment ($(wc -l < "${fragment}") symbols)"
    bash scripts/kconfig/merge_config.sh .config "${fragment}"
fi
make "${MAKE_ARGS[@]}" olddefconfig

# ---- 4. Build ---------------------------------------------------------------
echo "==> Building Image + Image.gz + dtbs + modules"
make "${MAKE_ARGS[@]}" Image Image.gz dtbs modules

KVER=$(make "${MAKE_ARGS[@]}" -s kernelrelease)
echo "==> Kernel version: ${KVER}"

# ---- 5. Stage Armada kernel tarball layout ----------------------------------
STAGE="${WORK_DIR}/staging-${KVER}"
rm -rf "${STAGE}"
mkdir -p "${STAGE}/lib/modules/${KVER}/dtb/qcom"

cp arch/arm64/boot/Image "${STAGE}/lib/modules/${KVER}/vmlinuz"
make "${MAKE_ARGS[@]}" INSTALL_MOD_PATH="${STAGE}" INSTALL_MOD_STRIP=1 modules_install >/dev/null
rm -f "${STAGE}/lib/modules/${KVER}/build" "${STAGE}/lib/modules/${KVER}/source"

dtb_count=0
for dts in arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng*.dts; do
    [ -f "${dts}" ] || continue
    base=$(basename "${dts}" .dts)
    dtb="arch/arm64/boot/dts/qcom/${base}.dtb"
    [ -f "${dtb}" ] || { echo "ERROR: built DTB missing: ${dtb}" >&2; exit 1; }
    cp "${dtb}" "${STAGE}/lib/modules/${KVER}/dtb/qcom/"
    dtb_count=$((dtb_count + 1))
done
[[ "${dtb_count}" -ge 1 ]] || { echo "ERROR: no sm8550-xiaomi-sheng DTB built" >&2; exit 1; }

cat > "${STAGE}/lib/modules/${KVER}/.armada-source" <<EOF
Source: ${KERNEL_REPO} @ ${KERNEL_BRANCH}
Base config: ${KERNEL_CONFIG}
Built: sheng-builder on ${HOST_ARCH}
DTBs included: ${dtb_count} (sm8550-xiaomi-sheng*)
EOF

# Concatenated Image.gz + DTB for stock Xiaomi ABL mkbootimg.
if [ ! -f arch/arm64/boot/Image.gz ]; then
    gzip -9 -c arch/arm64/boot/Image > arch/arm64/boot/Image.gz
fi
cat arch/arm64/boot/Image.gz \
    arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng.dtb \
    > "${OUT_DIR}/Image.gz-dtb_sheng"

# ---- 6. Package tarball + checksum ------------------------------------------
cd "${STAGE}"
OUT_NAME="armada-kernel-${KVER}.tar.zst"
mkdir -p "${OUT_DIR}"
tar --owner=0 --group=0 -cf - lib | zstd -f -10 -T0 -o "${OUT_DIR}/${OUT_NAME}"
cd "${OUT_DIR}"
sha256sum "${OUT_NAME}" > "${OUT_NAME}.sha256"

echo "==> Done:"
ls -lh "${OUT_DIR}/${OUT_NAME}" "${OUT_DIR}/${OUT_NAME}.sha256" "${OUT_DIR}/Image.gz-dtb_sheng"
