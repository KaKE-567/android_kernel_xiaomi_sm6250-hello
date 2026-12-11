#!/usr/bin/env bash
set -e

# Kernel Directory
KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${KERNEL_DIR}/out"
DEFCONFIG="${1:-curtana_defconfig}"
AK3_DIR="${AK3_DIR:-/workspaces/AnyKernel3}"
TG_ENV_FILE="${TG_ENV_FILE:-${HOME}/.kernel_tg.env}"
BUILD_NUM_FILE="${BUILD_NUM_FILE:-${HOME}/.kernel_build_num}"

# Load optional Telegram credentials without storing secrets in git
if [ -f "${TG_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    source "${TG_ENV_FILE}"
fi

# Toolchain paths
TC_ROOT="/workspaces/toolchains"
CLANG_DIR="${TC_ROOT}/clang-r353983c"
GCC_DIR="${TC_ROOT}/aarch64-linux-android-4.9"
GCC32_DIR="${TC_ROOT}/arm-linux-androideabi-4.9"

# Verify toolchains exist
if [ ! -d "${CLANG_DIR}" ] || [ ! -d "${GCC_DIR}" ] || [ ! -d "${GCC32_DIR}" ]; then
    echo "[-] Error: Toolchain directory missing in ${TC_ROOT}!"
    echo "    Clang: ${CLANG_DIR}"
    echo "    GCC 64: ${GCC_DIR}"
    echo "    GCC 32: ${GCC32_DIR}"
    exit 1
fi

# Environment Setup
export PATH="${CLANG_DIR}/bin:${GCC_DIR}/bin:${GCC32_DIR}/bin:${PATH}"
export ARCH=arm64
export SUBARCH=arm64
export CC=clang
export CLANG_TRIPLE=aarch64-linux-gnu-
export CROSS_COMPILE=aarch64-linux-android-
export CROSS_COMPILE_ARM32=arm-linux-androideabi-
export HOSTCFLAGS="-fcommon"
export HOSTCXXFLAGS="-fcommon"

# Build arguments passed to make
MAKE_ARGS=(
    O="${OUT_DIR}"
    ARCH="${ARCH}"
    SUBARCH="${SUBARCH}"
    CC="${CC}"
    CLANG_TRIPLE="${CLANG_TRIPLE}"
    CROSS_COMPILE="${CROSS_COMPILE}"
    CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32}"
    HOSTCFLAGS="${HOSTCFLAGS}"
    HOSTCXXFLAGS="${HOSTCXXFLAGS}"
    KALLSYMS_EXTRA_PASS=1
)

CLANG_INFO="$("${CLANG_DIR}/bin/clang" --version | head -n 1)"
LD_INFO="$("${GCC_DIR}/bin/aarch64-linux-android-ld" --version | head -n 1)"

package_and_send_tg() {
    local image_path="$1"
    local build_secs="$2"
    local tz="${BUILD_TZ:-Asia/Kolkata}"
    local human_date zip_name zip_path stage_dir build_num last_num
    local image_list zip_bytes zip_md5 commit_msg caption

    if [ ! -d "${AK3_DIR}" ]; then
        echo "[!] Skipping AnyKernel3 zip: ${AK3_DIR} not found."
        return 0
    fi
    if ! command -v zip >/dev/null 2>&1; then
        echo "[!] Skipping AnyKernel3 zip: zip command not found."
        return 0
    fi

    if [ -n "${BUILD_NUM:-}" ]; then
        build_num="${BUILD_NUM}"
    else
        last_num=34
        if [ -f "${BUILD_NUM_FILE}" ]; then
            last_num="$(tr -dc "0-9" < "${BUILD_NUM_FILE}")"
            last_num="${last_num:-34}"
        fi
        build_num=$((last_num + 1))
    fi

    human_date="$(TZ="${tz}" date +"%A, %d %B %Y")"
    zip_name="ahello+_${build_num}.zip"
    zip_path="${OUT_DIR}/${zip_name}"

    stage_dir="$(mktemp -d)"
    cp -a "${AK3_DIR}/." "${stage_dir}/"
    rm -f "${stage_dir}"/*.zip "${stage_dir}"/Image*
    cp -f "${image_path}" "${stage_dir}/"
    image_list="$(basename "${image_path}")"

    # The bootloader ignores DTBs appended to Image.gz-dtb and uses the boot
    # image's own dtb section; ak3-core.sh's fdt loop ($home/dtb before
    # $split_img/dtb) makes magiskboot repack with ours if staged as `dtb`.
    base_dtb="${OUT_DIR}/arch/arm64/boot/dts/qcom/cust-atoll-ab.dtb"
    if [ -f "${base_dtb}" ]; then
        cp -f "${base_dtb}" "${stage_dir}/dtb"
        image_list="${image_list}, dtb"
    fi

    if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
        cp -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" "${stage_dir}/dtbo.img"
    fi
    if [ -f "${stage_dir}/dtbo.img" ]; then
        image_list="${image_list}, dtbo.img"
    fi

    rm -f "${zip_path}"
    (cd "${stage_dir}" && zip -rq9 "${zip_path}" * -x "*.zip")
    rm -rf "${stage_dir}"

    if [ -z "${BUILD_NUM:-}" ]; then
        echo "${build_num}" > "${BUILD_NUM_FILE}"
    fi

    zip_bytes="$(wc -c < "${zip_path}")"
    zip_md5="$(md5sum "${zip_path}" | cut -d" " -f1)"
    echo "    Zip:   ${zip_path} (${zip_md5})"

    if [ -z "${TG_BOT_TOKEN:-}" ] || [ -z "${TG_CHAT_ID:-}" ]; then
        echo "[!] Telegram not configured (set TG_BOT_TOKEN/TG_CHAT_ID or ${TG_ENV_FILE}); skipping upload."
        return 0
    fi

    commit_msg="$(git -C "${KERNEL_DIR}" log -1 --pretty=format:"%s%n%n%b" 2>/dev/null || true)"

    caption="$(python3 - "${CLANG_INFO}" "${LD_INFO}" "${build_secs}" "${zip_bytes}" "${human_date}" "${image_list}" "${zip_md5}" "${commit_msg}" << "PY"
import html
import re
import sys

clang_raw, ld_raw, secs_s, size_s, date_s, imgs, md5_s, commit = sys.argv[1:9]
m_clang = re.search(r"clang version ([0-9.]+)", clang_raw)
clang_v = f"Android Clang {m_clang.group(1)}" if m_clang else clang_raw.strip()
m_ld = re.search(r"([0-9]+\.[0-9]+(?:\.[0-9]+)?)", ld_raw)
ld_v = f"GNU ld {m_ld.group(1)}" if m_ld else ld_raw.strip()

secs = int(secs_s)
build_time = f"{secs // 60}m {secs % 60}s"
size_mib = f"{int(size_s) / 1048576:.1f} MiB"

header = (
    "\u2705 <b>Kernel Compiled Successfully</b>\n\n"
    f"\U0001f529 <b>ToolChain:</b> {html.escape(clang_v)}\n"
    f"\U0001f9f6 <b>Linker:</b> {html.escape(ld_v)}\n"
    f"\u23f3 <b>Build Time:</b> {build_time}\n"
    f"\u303d\ufe0f <b>Zip Size:</b> {size_mib}\n"
    f"\U0001f4c5 <b>Date:</b> {html.escape(date_s)}\n"
    f"\U0001f4e6 <b>Image:</b> {html.escape(imgs)}\n\n"
    f"\U0001f511 <b>MD5 hash</b>\n<pre>{html.escape(md5_s)}</pre>\n\n"
    "\U0001f4dd <b>Latest commit</b>\n<pre>"
)
footer = "</pre>"
max_commit = max(0, 1024 - len(header) - len(footer) - 16)
escaped_commit = html.escape(commit.strip())
if len(escaped_commit) > max_commit:
    escaped_commit = escaped_commit[:max_commit].rsplit("\n", 1)[0].rstrip() + "..."
print(header + escaped_commit + footer, end="")
PY
)"

    echo "[*] Uploading $(basename "${zip_path}") to Telegram..."
    local tg_resp
    tg_resp="$(curl -sS --form-string "chat_id=${TG_CHAT_ID}" \
        -F "document=@${zip_path}" \
        --form-string "caption=${caption}" \
        --form-string "parse_mode=HTML" \
        "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendDocument")"
    if ! echo "${tg_resp}" | grep -q '"ok":true'; then
        echo "[-] Telegram upload failed: ${tg_resp}"
        return 1
    fi
    echo "[+] Telegram response: ${tg_resp}"
}

BUILD_START=$(date +"%s")

echo "================================================"
echo " Starting Kernel Build"
echo " Defconfig: ${DEFCONFIG}"
echo " Clang:     ${CLANG_INFO}"
echo " GCC 64:    $(${GCC_DIR}/bin/aarch64-linux-android-gcc --version | head -n 2 | tail -n 1)"
echo " GCC 32:    $(${GCC32_DIR}/bin/arm-linux-androideabi-gcc --version | head -n 2 | tail -n 1)"
echo " Output:    ${OUT_DIR}"
echo "================================================"

case "$1" in
    clean)
        echo "[*] Cleaning output directory..."
        make "${MAKE_ARGS[@]}" clean mrproper
        rm -rf "${OUT_DIR}"
        echo "[+] Done."
        exit 0
        ;;
    menuconfig)
        make "${MAKE_ARGS[@]}" menuconfig
        exit 0
        ;;
    *)
        ;;
esac

mkdir -p "${OUT_DIR}"

# Generate configuration if not already configured or if defconfig requested
if [ ! -f "${OUT_DIR}/.config" ] || [ -n "$1" ]; then
    echo "[*] Generating config from ${DEFCONFIG}..."
    make "${MAKE_ARGS[@]}" "${DEFCONFIG}"
fi

# Compile Kernel
THREADS=$(nproc --all)
echo "[*] Compiling kernel using ${THREADS} threads..."
make "${MAKE_ARGS[@]}" -j"${THREADS}"

BUILD_END=$(date +"%s")
DIFF=$((BUILD_END - BUILD_START))

KERNEL_IMG=""
echo "================================================"
if [ -f "${OUT_DIR}/arch/arm64/boot/Image.gz-dtb" ]; then
    KERNEL_IMG="${OUT_DIR}/arch/arm64/boot/Image.gz-dtb"
    echo "[+] Build successful!"
    echo "    Image: ${KERNEL_IMG}"
elif [ -f "${OUT_DIR}/arch/arm64/boot/Image.gz" ]; then
    KERNEL_IMG="${OUT_DIR}/arch/arm64/boot/Image.gz"
    echo "[+] Build successful!"
    echo "    Image: ${KERNEL_IMG}"
elif [ -f "${OUT_DIR}/vmlinux" ]; then
    echo "[+] Build successful!"
    echo "    vmlinux: ${OUT_DIR}/vmlinux"
else
    echo "[-] Build completed, but kernel image not found."
fi

if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
    echo "    DTBO:  ${OUT_DIR}/arch/arm64/boot/dtbo.img"
fi

echo " Total build time: $((DIFF / 60)) minute(s) and $((DIFF % 60)) seconds."
echo "================================================"

if [ -n "${KERNEL_IMG}" ]; then
    package_and_send_tg "${KERNEL_IMG}" "${DIFF}"
fi
