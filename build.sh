#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Build & AnyKernel3 packaging script for Xiaomi POCO X5 Pro 5G / Redmi Note 12 Pro Speed (redwood)
# Usage:
#   ./build.sh            # Incremental build + AnyKernel3 zip
#   ./build.sh --clean    # Clean out/ before building
#   ./build.sh --regen    # Only configure .config and exit

set -euo pipefail

KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-${KERNEL_DIR}/out}"
AK3_DIR="${AK3_DIR:-${KERNEL_DIR}/AnyKernel3}"
ZIP_OUT_DIR="${ZIP_OUT_DIR:-${KERNEL_DIR}/out/releases}"

DEVICE="redwood"
BASE_DEFCONFIG="vendor/xiaomi-qgki_defconfig"
DEVICE_FRAGMENT="vendor/redwood.config"
KERNEL_NAME="whyGOTAO-chmod-linux-v1-${DEVICE}"

JOBS="${JOBS:-$(nproc --all)}"

# Optional custom toolchain directory (if TC_DIR is provided, prepend to PATH)
if [[ -n "${TC_DIR:-}" && -d "${TC_DIR}/bin" ]]; then
    export PATH="${TC_DIR}/bin:${PATH}"
fi

export ARCH=arm64
export SUBARCH=arm64
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-whyGOTAO}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-chmod}"

# Use ccache automatically when available
CC_BIN="clang"
if command -v ccache >/dev/null 2>&1; then
    CC_BIN="ccache clang"
fi

MAKE_ARGS=(
    O="${OUT_DIR}"
    ARCH=arm64
    LLVM=1
    LLVM_IAS=1
    CC="${CC_BIN}"
    CLANG_TRIPLE=aarch64-linux-gnu-
    CROSS_COMPILE=aarch64-linux-gnu-
    CROSS_COMPILE_COMPAT=arm-linux-gnueabi-
    PYTHON3=python3
)

CLEAN_BUILD=0
REGEN_ONLY=0

for arg in "$@"; do
    case "${arg}" in
        -c|--clean)
            CLEAN_BUILD=1
            ;;
        -r|--regen)
            REGEN_ONLY=1
            ;;
        -h|--help)
            echo "Usage: $0 [--clean] [--regen]"
            echo "  --clean, -c   Remove out/ directory before building"
            echo "  --regen, -r   Generate merged .config only"
            exit 0
            ;;
        *)
            echo "[!] Unknown option: ${arg}"
            exit 1
            ;;
    esac
done

check_deps() {
    local missing=()
    for cmd in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip aarch64-linux-gnu-gcc arm-linux-gnueabi-gcc bc flex bison dtc python3 zip make; do
        if ! command -v "${cmd}" >/dev/null 2>&1; then
            missing+=("${cmd}")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        echo "[ERROR] Missing required build tools: ${missing[*]}"
        exit 1
    fi
}

check_deps

if ! clang --version >/dev/null 2>&1; then
    echo "[ERROR] 'clang' was found in PATH but is not executable"
    exit 1
fi

cd "${KERNEL_DIR}"

echo "============================================================"
echo " Building ${KERNEL_NAME}"
echo " Kernel Dir : ${KERNEL_DIR}"
echo " Out Dir    : ${OUT_DIR}"
echo " Jobs       : ${JOBS}"
echo " Compiler   : $(clang --version | head -n 1)"
echo "============================================================"

if (( CLEAN_BUILD == 1 )); then
    echo "[*] Cleaning ${OUT_DIR}..."
    rm -rf "${OUT_DIR}"
fi

mkdir -p "${OUT_DIR}"

echo "[*] Generating defconfig (${BASE_DEFCONFIG} + ${DEVICE_FRAGMENT})..."
make -j"${JOBS}" "${MAKE_ARGS[@]}" "${BASE_DEFCONFIG}" "${DEVICE_FRAGMENT}"

# A defconfig that returns 0 but silently drops the feature fragment must not go unnoticed
CONFIG_FILE="${OUT_DIR}/.config"
if [[ ! -s "${CONFIG_FILE}" ]]; then
    echo "[ERROR] .config was not generated at ${CONFIG_FILE}"
    exit 1
fi

missing_cfgs=()
for flag in CONFIG_KSU CONFIG_KSU_SUSFS CONFIG_MEMKERNEL CONFIG_NOMOUNT CONFIG_MODULES CONFIG_MODULE_UNLOAD CONFIG_KPROBES CONFIG_UPROBES CONFIG_FTRACE_SYSCALLS CONFIG_LTO_CLANG CONFIG_THINLTO; do
    grep -qE "^${flag}=y$" "${CONFIG_FILE}" || missing_cfgs+=("${flag}")
done
if (( ${#missing_cfgs[@]} > 0 )); then
    echo "[ERROR] Required config flags missing after defconfig: ${missing_cfgs[@]}"
    echo "        Check ${DEVICE_FRAGMENT} and the corresponding Kconfig entries."
    exit 1
fi

# Module support must not move any driver out of the Image: only `make Image`
# is packaged, so an =m option would silently drop that driver from the zip
mod_cfgs=$(grep -E '^CONFIG_[A-Za-z0-9_]+=m$' "${CONFIG_FILE}" || true)
if [[ -n "${mod_cfgs}" ]]; then
    echo "[ERROR] These options became modules (=m) and would be missing from the Image:"
    echo "${mod_cfgs}"
    echo "        Set them to =y in ${DEVICE_FRAGMENT}."
    exit 1
fi

if (( REGEN_ONLY == 1 )); then
    echo "[+] Configuration generated at ${OUT_DIR}/.config"
    exit 0
fi

# Install kernel UAPI headers into out/usr/include if enabled (used by KernelSU-Next preinit runner)
if grep -q "^CONFIG_HEADERS_INSTALL=y" "${CONFIG_FILE}"; then
    echo "[*] Installing UAPI headers for KernelSU-Next preinit..."
    make -j"${JOBS}" "${MAKE_ARGS[@]}" headers_install
fi

START_TIME=$(date +%s)

echo "[*] Compiling Image and DTBs/DTBO..."
make -j"${JOBS}" "${MAKE_ARGS[@]}" Image dtbs

IMAGE_FILE="${OUT_DIR}/arch/arm64/boot/Image"
DTB_DIR="${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom"
DTBO_FILE="${DTB_DIR}/dtbo.img"
YUPIK_DTB="${DTB_DIR}/yupik.dtb"

if [[ ! -f "${IMAGE_FILE}" ]]; then
    echo "[ERROR] Kernel Image was not produced at ${IMAGE_FILE}"
    exit 1
fi

# Post-build verification: KernelSU-Next, SUSFS and MemKernel symbols must be linked in
SYMBOL_CHECK_FAILED=0

verify_symbol_group() {
    local system_map="${OUT_DIR}/System.map"
    local group="$1"
    shift
    local sym missing="" found=0

    for sym in "$@"; do
        if grep -qE " [A-Za-z] ${sym}$" "${system_map}"; then
            found=$(( found + 1 ))
        else
            missing+=" ${sym}"
        fi
    done

    if [[ -n "${missing}" ]]; then
        echo "[ERROR] ${group}: missing symbols:${missing}"
        SYMBOL_CHECK_FAILED=1
    else
        echo "[+] ${group}: all ${found} symbols present"
    fi
}

verify_symbols() {
    local system_map="${OUT_DIR}/System.map"

    if [[ ! -f "${system_map}" ]]; then
        echo "[ERROR] System.map not found at ${system_map}, cannot verify symbols"
        exit 1
    fi

    echo "[*] Verifying SUSFS / KernelSU-Next / MemKernel / NoMount symbols in System.map..."

    verify_symbol_group SUSFS \
        susfs_init susfs_add_sus_path susfs_set_uname susfs_start_sdcard_monitor_fn
    verify_symbol_group KernelSU-Next \
        ksu_handle_setresuid ksu_handle_umount ksu_handle_faccessat ksu_install_file_wrapper
    verify_symbol_group MemKernel \
        memkernel_entry readwrite_process_memory get_module_base
    verify_symbol_group NoMount \
        nomount_init nm_key_type

    if (( SYMBOL_CHECK_FAILED == 1 )); then
        echo "[ERROR] Symbol verification failed, aborting before packaging"
        exit 1
    fi

    echo "[+] Symbol verification passed"
}

verify_symbols

# dtbo.img is required by anykernel.sh (flash_generic dtbo): regenerate it or abort,
# never ship a zip that would fail on the device
if [[ ! -f "${DTBO_FILE}" ]]; then
    OVERLAY_DTBO="${DTB_DIR}/redwood-sm7325-overlay.dtbo"
    if [[ -f "${OVERLAY_DTBO}" ]]; then
        echo "[*] Creating dtbo.img via scripts/mkdtboimg.py..."
        python3 "${KERNEL_DIR}/scripts/mkdtboimg.py" create "${DTBO_FILE}" --page_size=4096 "${OVERLAY_DTBO}"
    fi
fi

if [[ ! -f "${DTBO_FILE}" ]]; then
    echo "[ERROR] dtbo.img was not produced at ${DTBO_FILE}"
    echo "        anykernel.sh flashes it via 'flash_generic dtbo', so the zip would not boot."
    exit 1
fi

# Also copy dtbo.img to arch/arm64/boot/dtbo.img for convenience
cp -f "${DTBO_FILE}" "${OUT_DIR}/arch/arm64/boot/dtbo.img"

echo "[*] Packaging with AnyKernel3..."
if [[ ! -d "${AK3_DIR}" ]]; then
    echo "[ERROR] AnyKernel3 directory not found at ${AK3_DIR}"
    exit 1
fi

STAGE_DIR="$(mktemp -d "${OUT_DIR}/ak3_stage.XXXXXX")"
trap 'rm -rf "${STAGE_DIR}"' EXIT

cp -a "${AK3_DIR}/." "${STAGE_DIR}/"
rm -rf "${STAGE_DIR}/.git" "${STAGE_DIR}/.github" "${STAGE_DIR}/README.md" "${STAGE_DIR}/LICENSE"
rm -f "${STAGE_DIR}/Image"* "${STAGE_DIR}/dtb" "${STAGE_DIR}/dtbo.img"

cp -f "${IMAGE_FILE}" "${STAGE_DIR}/Image"

if [[ -f "${YUPIK_DTB}" ]]; then
    cp -f "${YUPIK_DTB}" "${STAGE_DIR}/dtb"
else
    # Fallback: concatenate all generated base .dtb files if yupik.dtb is named differently
    shopt -s nullglob
    dtb_files=("${DTB_DIR}"/*.dtb)
    shopt -u nullglob
    if (( ${#dtb_files[@]} == 0 )); then
        echo "[ERROR] Neither ${YUPIK_DTB} nor any base .dtb was found in ${DTB_DIR}"
        exit 1
    fi
    echo "[WARN] yupik.dtb not found, concatenating ${#dtb_files[@]} base DTB(s) as dtb"
    cat "${dtb_files[@]}" > "${STAGE_DIR}/dtb"
fi

cp -f "${DTBO_FILE}" "${STAGE_DIR}/dtbo.img"

mkdir -p "${ZIP_OUT_DIR}"
TIMESTAMP="$(date +%Y%m%d-%H%M)"
ZIP_NAME="${KERNEL_NAME}-${TIMESTAMP}.zip"
ZIP_PATH="${ZIP_OUT_DIR}/${ZIP_NAME}"

# Remove a same-minute archive from a previous run so zip does not append to stale entries
rm -f "${ZIP_PATH}"

(
    cd "${STAGE_DIR}"
    zip -r9 "${ZIP_PATH}" . -x "*.placeholder" >/dev/null
)

if [[ ! -s "${ZIP_PATH}" ]]; then
    echo "[ERROR] AnyKernel3 zip was not produced at ${ZIP_PATH}"
    exit 1
fi

# Keep a symlink/copy at repository root or out/ for quick access
cp -f "${ZIP_PATH}" "${OUT_DIR}/${KERNEL_NAME}-latest.zip"

END_TIME=$(date +%s)
ELAPSED=$(( END_TIME - START_TIME ))

echo "============================================================"
echo " [+] Build completed in $((ELAPSED / 60))m $((ELAPSED % 60))s"
echo " [+] Image    : ${IMAGE_FILE}"
[[ -f "${YUPIK_DTB}" ]] && echo " [+] DTB      : ${YUPIK_DTB}"
[[ -f "${DTBO_FILE}" ]] && echo " [+] DTBO     : ${DTBO_FILE}"
echo " [+] Flashable: ${ZIP_PATH}"
echo "============================================================"
