#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Build verified OpenWrt firmware (initramfs-kernel.bin + squashfs-sysupgrade.bin)
# for Ruijie Reyee RG-EW3000GX and/or RG-EW3000GX PRO using OpenWrt's official
# prebuilt mediatek/filogic ImageBuilder.
#
# Why ImageBuilder instead of full source compilation:
# - Reuses OpenWrt's official prebuilt kernel & .apk packages, preserving the
#   exact upstream kernel vermagic so `apk add kmod-*` works out of the box.
# - Compiles only our board .dts -> .dtb with cpp + dtc (no toolchain build),
#   finishing both boards with full verification in ~2-3 minutes.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

OPENWRT_VERSION="latest"
TARGET_BOARD="all"
WORK_DIR="${REPO_ROOT}/build/imagebuilder"
OUT_DIR="${REPO_ROOT}/out"
SKIP_VERIFY="false"

# Default stock packages matching configs/rg-ew3000gx*.seed (LuCI + HTTPS, full WPA3/802.11r/k/v, SFTP)
# mt76 Wi-Fi packages (kmod-mt7915e, kmod-mt7981-firmware, mt7981-wo-firmware) come from DEVICE_PACKAGES.
BASE_PACKAGES="-wpad-basic-mbedtls wpad-mbedtls luci luci-ssl openssh-sftp-server"
USER_EXTRA_PACKAGES="${EXTRA_PACKAGES:-}"
CLI_EXTRA_PACKAGES_SET="false"

# Official mediatek/filogic reference board used only to extract:
# - Image.lzma (from ImageBuilder's prebuilt *-kernel.bin)
# - Image-initramfs.lzma (official kernel with CONFIG_RD_XZ=y) and /init script
REF_BOARD="ruijie_rg-x60-pro"

usage() {
  cat <<'EOF'
Usage: scripts/build-imagebuilder.sh [OPTIONS]

Build OpenWrt firmware for Ruijie RG-EW3000GX / RG-EW3000GX PRO using OpenWrt's
official prebuilt mediatek/filogic ImageBuilder.

Options:
  --version <ver>           OpenWrt release version (e.g. 25.12.7, v25.12.7, or "latest") [default: latest]
  --board <board>           Target board: all | rg-ew3000gx | rg-ew3000gx-pro [default: all]
  --extra-packages <pkgs>   Space-separated extra OpenWrt packages to add or -remove
                            (also reads EXTRA_PACKAGES env var; CLI flag overrides env var)
  --work-dir <dir>          Working/cache directory [default: <repo>/build/imagebuilder]
  --out-dir <dir>           Output directory for firmware, manifests, checksums [default: <repo>/out]
  --skip-verify             Skip post-build image & DTB verification (not recommended)
  -h, --help                Show this help message
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      OPENWRT_VERSION="$2"
      shift 2
      ;;
    --board)
      [[ $# -ge 2 ]] || die "--board requires a value"
      TARGET_BOARD="$2"
      shift 2
      ;;
    --extra-packages)
      [[ $# -ge 2 ]] || die "--extra-packages requires a value"
      if [[ "${CLI_EXTRA_PACKAGES_SET}" == "true" ]]; then
        USER_EXTRA_PACKAGES="${USER_EXTRA_PACKAGES} $2"
      else
        USER_EXTRA_PACKAGES="$2"
        CLI_EXTRA_PACKAGES_SET="true"
      fi
      shift 2
      ;;
    --extra-packages=*)
      if [[ "${CLI_EXTRA_PACKAGES_SET}" == "true" ]]; then
        USER_EXTRA_PACKAGES="${USER_EXTRA_PACKAGES} ${1#*=}"
      else
        USER_EXTRA_PACKAGES="${1#*=}"
        CLI_EXTRA_PACKAGES_SET="true"
      fi
      shift
      ;;
    --work-dir)
      [[ $# -ge 2 ]] || die "--work-dir requires a value"
      WORK_DIR="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -ge 2 ]] || die "--out-dir requires a value"
      OUT_DIR="$2"
      shift 2
      ;;
    --skip-verify)
      SKIP_VERIFY="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (use --help for usage)"
      ;;
  esac
done

case "${TARGET_BOARD}" in
  all)
    BOARDS=("rg-ew3000gx" "rg-ew3000gx-pro")
    ;;
  rg-ew3000gx|rg-ew3000gx-pro)
    BOARDS=("${TARGET_BOARD}")
    ;;
  *)
    die "Unsupported --board value: ${TARGET_BOARD} (expected: all, rg-ew3000gx, or rg-ew3000gx-pro)"
    ;;
esac

# Validate and normalize optional user extra packages (never eval/interpolate raw input)
EXTRA_PACKAGES_NORMALIZED=""
if [[ -n "${USER_EXTRA_PACKAGES}" ]]; then
  RAW_EXTRA_TOKENS=()
  IFS=$' \t\r\n' read -r -d '' -a RAW_EXTRA_TOKENS < <(printf '%s\0' "${USER_EXTRA_PACKAGES}") || true
  VALIDATED_EXTRA_TOKENS=()
  if [[ ${#RAW_EXTRA_TOKENS[@]} -gt 0 ]]; then
    for tok in "${RAW_EXTRA_TOKENS[@]}"; do
      [[ "${tok}" =~ ^[+-]?[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] \
        || die "Invalid package token '${tok}' in extra packages (allowed: ^[+-]?[A-Za-z0-9][A-Za-z0-9._+-]*$)"
      VALIDATED_EXTRA_TOKENS+=("${tok}")
    done
  fi
  if [[ ${#VALIDATED_EXTRA_TOKENS[@]} -gt 0 ]]; then
    EXTRA_PACKAGES_NORMALIZED="$(IFS=' '; printf '%s' "${VALIDATED_EXTRA_TOKENS[*]}")"
  fi
fi

PACKAGES_LIST="${BASE_PACKAGES}"
if [[ -n "${EXTRA_PACKAGES_NORMALIZED}" ]]; then
  PACKAGES_LIST="${BASE_PACKAGES} ${EXTRA_PACKAGES_NORMALIZED}"
fi

# Verify host dependencies up front
REQUIRED_CMDS=(
  curl tar zstd xz cpio git python3 patch cpp dtc mkimage dumpimage
  unsquashfs make rsync file gawk sha256sum strings
)
MISSING_CMDS=()
for cmd in "${REQUIRED_CMDS[@]}"; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    MISSING_CMDS+=("${cmd}")
  fi
done
if [[ ${#MISSING_CMDS[@]} -gt 0 ]]; then
  die "Missing required host tools: ${MISSING_CMDS[*]}"
fi

# Resolve OpenWrt release version (accepts "latest", "25.12.7", or "v25.12.7")
resolve_openwrt_version() {
  local req="$1"
  if [[ -z "${req}" || "${req}" == "latest" ]]; then
    local candidates
    candidates="$(git ls-remote --tags --refs https://github.com/openwrt/openwrt.git 'v[0-9]*.[0-9]*.[0-9]*' \
      | awk -F/ '{print $NF}' \
      | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
      | sort -Vr \
      | head -n 10)"
    [[ -n "${candidates}" ]] || die "Could not list OpenWrt release tags from GitHub"

    local tag ver url
    for tag in ${candidates}; do
      ver="${tag#v}"
      url="https://downloads.openwrt.org/releases/${ver}/targets/mediatek/filogic/sha256sums"
      if curl -fsSLI --connect-timeout 15 "${url}" >/dev/null 2>&1; then
        echo "${ver}"
        return 0
      fi
    done
    die "Could not find a published mediatek/filogic ImageBuilder release among recent tags"
  else
    local ver="${req#v}"
    [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid OpenWrt version '${req}' (expected X.Y.Z, vX.Y.Z, or latest)"
    echo "${ver}"
  fi
}

VER="$(resolve_openwrt_version "${OPENWRT_VERSION}")"
TAG="v${VER}"
BASE_URL="https://downloads.openwrt.org/releases/${VER}/targets/mediatek/filogic"

mkdir -p "${WORK_DIR}" "${OUT_DIR}"
WORK_DIR="$(cd "${WORK_DIR}" && pwd)"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"

DL_DIR="${WORK_DIR}/downloads/${VER}"
mkdir -p "${DL_DIR}"

if [[ -n "${EXTRA_PACKAGES_NORMALIZED}" ]]; then
  log "Target OpenWrt release: ${VER} (${TAG}), board(s): ${BOARDS[*]}, extra packages: ${EXTRA_PACKAGES_NORMALIZED}"
else
  log "Target OpenWrt release: ${VER} (${TAG}), board(s): ${BOARDS[*]} (stock packages)"
fi

# ---------------------------------------------------------------------------
# 1. Download & verify official OpenWrt ImageBuilder + reference initramfs
# ---------------------------------------------------------------------------
log "Downloading official OpenWrt ${VER} sha256sums..."
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/sha256sums" -o "${DL_DIR}/sha256sums"

IB_ARCHIVE="$(awk '{gsub(/^\*/, "", $2); if ($2 ~ /^openwrt-imagebuilder-.*-mediatek-filogic\.Linux-x86_64\.tar\.(zst|xz)$/) {print $2; exit}}' "${DL_DIR}/sha256sums")"
[[ -n "${IB_ARCHIVE}" ]] || die "Could not find mediatek/filogic Linux-x86_64 ImageBuilder archive in sha256sums"

REF_INITRAMFS="openwrt-${VER}-mediatek-filogic-${REF_BOARD}-initramfs-kernel.bin"
grep -Fq "${REF_INITRAMFS}" "${DL_DIR}/sha256sums" || die "Reference initramfs ${REF_INITRAMFS} not found in sha256sums"

verify_sha256() {
  local filename="$1"
  local expected actual
  expected="$(awk -v f="${filename}" '{gsub(/^\*/, "", $2); if ($2 == f) {print $1; exit}}' "${DL_DIR}/sha256sums")"
  [[ -n "${expected}" ]] || die "Missing checksum for ${filename} in sha256sums"
  actual="$(sha256sum "${DL_DIR}/${filename}" | awk '{print $1}')"
  [[ "${actual}" == "${expected}" ]]
}

download_verified() {
  local filename="$1"
  if [[ -f "${DL_DIR}/${filename}" ]] && verify_sha256 "${filename}"; then
    log "Using cached verified ${filename}"
    return 0
  fi
  log "Downloading ${filename}..."
  curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${filename}" -o "${DL_DIR}/${filename}.tmp"
  mv -f "${DL_DIR}/${filename}.tmp" "${DL_DIR}/${filename}"
  verify_sha256 "${filename}" || die "SHA-256 verification failed for ${filename}"
  log "Verified SHA-256 for ${filename}"
}

download_verified "${IB_ARCHIVE}" &
PID_DL_IB=$!
download_verified "${REF_INITRAMFS}" &
PID_DL_REF=$!
wait "${PID_DL_IB}" || die "Failed to download or verify ${IB_ARCHIVE}"
wait "${PID_DL_REF}" || die "Failed to download or verify ${REF_INITRAMFS}"

# ---------------------------------------------------------------------------
# 2. Extract ImageBuilder & official kernel images (sysupgrade + initramfs)
# ---------------------------------------------------------------------------
IB_EXTRACT_ROOT="${WORK_DIR}/ib-${VER}"
rm -rf "${IB_EXTRACT_ROOT}"
mkdir -p "${IB_EXTRACT_ROOT}"

log "Extracting ${IB_ARCHIVE}..."
case "${IB_ARCHIVE}" in
  *.tar.zst)
    tar --zstd -xf "${DL_DIR}/${IB_ARCHIVE}" -C "${IB_EXTRACT_ROOT}"
    ;;
  *.tar.xz)
    tar -xJf "${DL_DIR}/${IB_ARCHIVE}" -C "${IB_EXTRACT_ROOT}"
    ;;
  *)
    die "Unsupported ImageBuilder archive format: ${IB_ARCHIVE}"
    ;;
esac

IB_DIR="$(find "${IB_EXTRACT_ROOT}" -mindepth 1 -maxdepth 1 -type d -name 'openwrt-imagebuilder-*' | head -n 1)"
[[ -d "${IB_DIR}" ]] || die "Extracted ImageBuilder directory not found in ${IB_EXTRACT_ROOT}"

KDIR="$(find "${IB_DIR}/build_dir" -maxdepth 2 -type d -name 'linux-mediatek_filogic' | head -n 1)"
[[ -d "${KDIR}" ]] || die "linux-mediatek_filogic directory not found in ImageBuilder"

# Inspect kernel version, patchver, vermagic, and OpenWrt revision from ImageBuilder
KERNEL_APK="$(find "${IB_DIR}/packages" -maxdepth 1 -type f -name 'kernel-*.apk' | head -n 1)"
[[ -f "${KERNEL_APK}" ]] || die "Could not find kernel-*.apk inside ImageBuilder packages/"

KERNEL_APK_BASE="$(basename "${KERNEL_APK}")"
LINUX_VERSION="$(echo "${KERNEL_APK_BASE}" | sed -nE 's/^kernel-([0-9]+\.[0-9]+\.[0-9]+)~.*$/\1/p')"
KERNEL_VERMAGIC="$(echo "${KERNEL_APK_BASE}" | sed -nE 's/^kernel-[0-9]+\.[0-9]+\.[0-9]+~([0-9a-f]+)-r[0-9]+\.apk$/\1/p')"
[[ -n "${LINUX_VERSION}" ]] || die "Could not parse LINUX_VERSION from ${KERNEL_APK_BASE}"
[[ -n "${KERNEL_VERMAGIC}" ]] || die "Could not parse KERNEL_VERMAGIC from ${KERNEL_APK_BASE}"

KERNEL_PATCHVER="$(echo "${LINUX_VERSION}" | awk -F. '{print $1 "." $2}')"
OPENWRT_REV="$(sed -nE 's/^VERSION_CODE:=\$\(if \$\(VERSION_CODE\),\$\(VERSION_CODE\),([^)]+)\)$/\1/p' "${IB_DIR}/include/version.mk" | head -n 1)"
[[ -n "${OPENWRT_REV}" ]] || OPENWRT_REV="${TAG}"

log "ImageBuilder metadata: OpenWrt ${VER} (${OPENWRT_REV}), Linux ${LINUX_VERSION}, vermagic ${KERNEL_VERMAGIC}"

# Extract official LZMA-compressed sysupgrade kernel from ImageBuilder's prebuilt reference kernel FIT
REF_KERNEL_FIT="${KDIR}/${REF_BOARD}-kernel.bin"
[[ -f "${REF_KERNEL_FIT}" ]] || die "Expected ${REF_KERNEL_FIT} in ImageBuilder"
dumpimage -T flat_dt -p 0 -o "${KDIR}/Image.lzma" "${REF_KERNEL_FIT}" >/dev/null
[[ -s "${KDIR}/Image.lzma" ]] || die "Failed to extract Image.lzma from ${REF_KERNEL_FIT}"

# Extract official LZMA-compressed initramfs kernel (CONFIG_RD_XZ=y) and /init from reference initramfs FIT
INITRAMFS_ASSETS_DIR="${WORK_DIR}/initramfs-assets-${VER}"
rm -rf "${INITRAMFS_ASSETS_DIR}"
mkdir -p "${INITRAMFS_ASSETS_DIR}"

dumpimage -T flat_dt -p 0 -o "${INITRAMFS_ASSETS_DIR}/Image-initramfs.lzma" "${DL_DIR}/${REF_INITRAMFS}" >/dev/null
dumpimage -T flat_dt -p 1 -o "${INITRAMFS_ASSETS_DIR}/ref-initrd.xz" "${DL_DIR}/${REF_INITRAMFS}" >/dev/null

# Verify official initramfs kernel has CONFIG_RD_XZ=y and NMBM OOB override support
xz -dc --format=lzma "${INITRAMFS_ASSETS_DIR}/Image-initramfs.lzma" > "${INITRAMFS_ASSETS_DIR}/Image-initramfs"
grep -aq "XZ-compressed data is corrupt" "${INITRAMFS_ASSETS_DIR}/Image-initramfs" \
  || die "Official initramfs kernel is missing CONFIG_RD_XZ=y"
grep -aq "mediatek,bmt-mtd-overridden-oobsize" "${INITRAMFS_ASSETS_DIR}/Image-initramfs" \
  || die "Official initramfs kernel is missing mediatek,bmt-mtd-overridden-oobsize support"
rm -f "${INITRAMFS_ASSETS_DIR}/Image-initramfs"

# Extract official OpenWrt /init script from reference initrd
(
  cd "${INITRAMFS_ASSETS_DIR}"
  mkdir -p ref-initrd-extract
  cd ref-initrd-extract
  xzcat "${INITRAMFS_ASSETS_DIR}/ref-initrd.xz" | cpio -idmu --no-absolute-filenames init ./init 2>/dev/null || true
)
[[ -f "${INITRAMFS_ASSETS_DIR}/ref-initrd-extract/init" ]] || die "Could not extract /init from ${REF_INITRAMFS}"
cp -f "${INITRAMFS_ASSETS_DIR}/ref-initrd-extract/init" "${INITRAMFS_ASSETS_DIR}/init"
chmod 0755 "${INITRAMFS_ASSETS_DIR}/init"
head -n 1 "${INITRAMFS_ASSETS_DIR}/init" | grep -q '^#!/bin/sh' || die "Extracted /init does not start with #!/bin/sh"
rm -rf "${INITRAMFS_ASSETS_DIR}/ref-initrd-extract" "${INITRAMFS_ASSETS_DIR}/ref-initrd.xz"

# ---------------------------------------------------------------------------
# 3. Fetch official OpenWrt target/linux/mediatek + Linux DTS headers (sparse)
# ---------------------------------------------------------------------------
OPENWRT_SPARSE="${WORK_DIR}/openwrt-sparse-${VER}"
if [[ ! -d "${OPENWRT_SPARSE}/.git" ]]; then
  log "Sparse-cloning OpenWrt ${TAG} (target/linux/mediatek)..."
  rm -rf "${OPENWRT_SPARSE}"
  git clone --depth 1 --filter=blob:none --no-checkout --branch "${TAG}" \
    https://github.com/openwrt/openwrt.git "${OPENWRT_SPARSE}"
  git -C "${OPENWRT_SPARSE}" sparse-checkout set target/linux/mediatek
  git -C "${OPENWRT_SPARSE}" checkout -q
else
  log "Reusing cached OpenWrt ${TAG} sparse checkout..."
  git -C "${OPENWRT_SPARSE}" reset --hard -q HEAD
  git -C "${OPENWRT_SPARSE}" clean -fdq
fi

LINUX_DTS_DIR="${WORK_DIR}/linux-dts-${LINUX_VERSION}"
if [[ ! -f "${LINUX_DTS_DIR}/arch/arm64/boot/dts/mediatek/mt7981b.dtsi" ]]; then
  log "Sparse-cloning Linux v${LINUX_VERSION} DTS & dt-bindings headers..."
  rm -rf "${LINUX_DTS_DIR}"
  CLONE_OK="false"
  for repo_url in \
    "https://github.com/gregkh/linux.git" \
    "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"; do
    if git clone --depth 1 --filter=blob:none --no-checkout --branch "v${LINUX_VERSION}" \
      "${repo_url}" "${LINUX_DTS_DIR}" 2>/dev/null; then
      CLONE_OK="true"
      break
    fi
    rm -rf "${LINUX_DTS_DIR}"
  done
  [[ "${CLONE_OK}" == "true" ]] || die "Failed to sparse-clone Linux v${LINUX_VERSION} for DTS headers"

  git -C "${LINUX_DTS_DIR}" sparse-checkout set --no-cone \
    /arch/arm64/boot/dts/mediatek/mt7981b.dtsi \
    /include/dt-bindings/ \
    /include/uapi/linux/input-event-codes.h
  git -C "${LINUX_DTS_DIR}" checkout -q
else
  log "Reusing cached Linux v${LINUX_VERSION} DTS headers..."
fi

# Build a clean scratch DTS tree with OpenWrt's patches applied to mt7981b.dtsi / dt-bindings
DTS_BUILD_DIR="${WORK_DIR}/dts-build-${VER}"
rm -rf "${DTS_BUILD_DIR}"
mkdir -p "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek" "${DTS_BUILD_DIR}/include"
cp -a "${LINUX_DTS_DIR}/arch/arm64/boot/dts/mediatek/mt7981b.dtsi" "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek/"
cp -a "${LINUX_DTS_DIR}/include/dt-bindings" "${DTS_BUILD_DIR}/include/"
mkdir -p "${DTS_BUILD_DIR}/include/uapi/linux"
cp -a "${LINUX_DTS_DIR}/include/uapi/linux/input-event-codes.h" "${DTS_BUILD_DIR}/include/uapi/linux/"

log "Applying OpenWrt patches-${KERNEL_PATCHVER} for mt7981b.dtsi and dt-bindings..."
python3 - "${OPENWRT_SPARSE}/target/linux/mediatek/patches-${KERNEL_PATCHVER}" "${DTS_BUILD_DIR}" <<'PYEOF'
import re
import subprocess
import sys
from pathlib import Path

patches_dir = Path(sys.argv[1])
dts_build_dir = Path(sys.argv[2])

if not patches_dir.is_dir():
    sys.exit(f"ERROR: OpenWrt patch directory not found: {patches_dir}")

def is_relevant_target(rel_path: str) -> bool:
    return (
        rel_path == "arch/arm64/boot/dts/mediatek/mt7981b.dtsi"
        or rel_path.startswith("include/dt-bindings/")
    )

def extract_relevant_hunks(patch_text: str) -> str:
    # Split a unified diff into per-file sections starting with "--- "
    lines = patch_text.splitlines(keepends=True)
    sections: list[list[str]] = []
    cur: list[str] = []
    in_diff = False
    for line in lines:
        if line.startswith("diff --git ") or (line.startswith("--- ") and not (cur and cur[-1].startswith("diff --git "))):
            if cur and in_diff:
                sections.append(cur)
            cur = [line]
            in_diff = True
        elif in_diff:
            cur.append(line)
    if cur and in_diff:
        sections.append(cur)

    kept: list[str] = []
    for sec in sections:
        target = None
        for l in sec[:6]:
            m = re.match(r"^\+\+\+ [a-z]/([^\t\r\n]+)", l)
            if m:
                target = m.group(1)
                break
        if target and is_relevant_target(target):
            kept.extend(sec)
    return "".join(kept)

applied_mt7981 = 0
for patch_file in sorted(patches_dir.glob("*.patch")):
    text = patch_file.read_text(encoding="utf-8", errors="replace")
    if "mt7981b.dtsi" not in text and "include/dt-bindings/" not in text:
        continue
    filtered = extract_relevant_hunks(text)
    if not filtered.strip():
        continue
    res = subprocess.run(
        ["patch", "-p1", "--batch", "--forward", "-d", str(dts_build_dir)],
        input=filtered,
        text=True,
        capture_output=True,
    )
    if res.returncode != 0:
        sys.exit(f"ERROR: Failed to apply {patch_file.name}:\n{res.stdout}\n{res.stderr}")
    print(f"  [patched] {patch_file.name}")
    if "mt7981b.dtsi" in filtered:
        applied_mt7981 += 1

dtsi_text = (dts_build_dir / "arch/arm64/boot/dts/mediatek/mt7981b.dtsi").read_text(encoding="utf-8")
if applied_mt7981 == 0 or "wifi_dbdc_pins" not in dtsi_text or "mediatek,pnswap;" not in dtsi_text:
    sys.exit("ERROR: Patched mt7981b.dtsi is missing expected OpenWrt nodes (wifi_dbdc_pins / mediatek,pnswap)")
print("OK: Verified OpenWrt-patched mt7981b.dtsi.")
PYEOF

# ---------------------------------------------------------------------------
# 4. Generate patched base-files overlay & register boards in ImageBuilder
# ---------------------------------------------------------------------------
log "Applying board support via scripts/apply-board.py to prepare base-files overlay..."
python3 "${REPO_ROOT}/scripts/apply-board.py" "${OPENWRT_SPARSE}" --board all

FILES_OVERLAY="${WORK_DIR}/files-overlay-${VER}"
rm -rf "${FILES_OVERLAY}"
mkdir -p \
  "${FILES_OVERLAY}/etc/board.d" \
  "${FILES_OVERLAY}/etc/hotplug.d/ieee80211" \
  "${FILES_OVERLAY}/lib/upgrade"

for rel in \
  etc/board.d/01_leds \
  etc/board.d/02_network \
  etc/hotplug.d/ieee80211/11_fix_wifi_mac \
  lib/upgrade/platform.sh; do
  cp -f "${OPENWRT_SPARSE}/target/linux/mediatek/filogic/base-files/${rel}" "${FILES_OVERLAY}/${rel}"
  chmod 0644 "${FILES_OVERLAY}/${rel}"
done

log "Generating ImageBuilder .profiles.mk and registering Ruijie RG-EW3000GX / PRO..."
make -C "${IB_DIR}" .profiles.mk
[[ -f "${IB_DIR}/.profiles.mk" ]] || die "ImageBuilder failed to generate .profiles.mk"

python3 - "${IB_DIR}" <<'PYEOF'
import sys
from pathlib import Path

ib = Path(sys.argv[1])

# 1. target/linux/mediatek/image/filogic.mk
fmk = ib / "target/linux/mediatek/image/filogic.mk"
s = fmk.read_text(encoding="utf-8")
anchor = "define Device/ruijie_rg-x60-pro"
if anchor not in s:
    sys.exit(f"ERROR: Anchor '{anchor}' not found in {fmk}")

insert_blocks = ""
if "define Device/ruijie_rg-ew3000gx\n" not in s:
    insert_blocks += (
        "define Device/ruijie_rg-ew3000gx\n"
        "  DEVICE_VENDOR := Ruijie\n"
        "  DEVICE_MODEL := RG-EW3000GX\n"
        "  DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx\n"
        "  DEVICE_DTS_DIR := ../dts\n"
        "  DEVICE_DTS_CONFIG := config@ruijie_ew3000gxi_gsw\n"
        "  UBINIZE_OPTS := -E 5\n"
        "  BLOCKSIZE := 128k\n"
        "  PAGESIZE := 2048\n"
        "  IMAGE_SIZE := 116224k\n"
        "  KERNEL_IN_UBI := 1\n"
        "  DEVICE_PACKAGES := kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware\n"
        "  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata\n"
        "endef\n"
        "TARGET_DEVICES += ruijie_rg-ew3000gx\n\n"
    )
if "define Device/ruijie_rg-ew3000gx-pro\n" not in s:
    insert_blocks += (
        "define Device/ruijie_rg-ew3000gx-pro\n"
        "  DEVICE_VENDOR := Ruijie\n"
        "  DEVICE_MODEL := RG-EW3000GX PRO\n"
        "  DEVICE_DTS := mt7981b-ruijie-rg-ew3000gx-pro\n"
        "  DEVICE_DTS_DIR := ../dts\n"
        "  UBINIZE_OPTS := -E 5\n"
        "  BLOCKSIZE := 128k\n"
        "  PAGESIZE := 2048\n"
        "  IMAGE_SIZE := 35328k\n"
        "  KERNEL_IN_UBI := 1\n"
        "  DEVICE_PACKAGES := kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware\n"
        "  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata\n"
        "endef\n"
        "TARGET_DEVICES += ruijie_rg-ew3000gx-pro\n\n"
    )
if insert_blocks:
    fmk.write_text(s.replace(anchor, insert_blocks + anchor, 1), encoding="utf-8")

# 2. .profiles.mk
pmk = ib / ".profiles.mk"
ps = pmk.read_text(encoding="utf-8")
if " DEVICE_ruijie_rg-x60-pro " not in ps:
    sys.exit(f"ERROR: DEVICE_ruijie_rg-x60-pro not found in {pmk}")

if "DEVICE_ruijie_rg-ew3000gx " not in ps:
    ps = ps.replace(
        " DEVICE_ruijie_rg-x60-pro ",
        " DEVICE_ruijie_rg-ew3000gx DEVICE_ruijie_rg-ew3000gx-pro DEVICE_ruijie_rg-x60-pro ",
        1,
    )

prof_anchor = "DEVICE_ruijie_rg-x60-pro_NAME:="
if prof_anchor not in ps:
    sys.exit(f"ERROR: {prof_anchor} not found in {pmk}")

prof_blocks = ""
if "DEVICE_ruijie_rg-ew3000gx_NAME:=" not in ps:
    prof_blocks += (
        "DEVICE_ruijie_rg-ew3000gx_NAME:=Ruijie RG-EW3000GX\n"
        "DEVICE_ruijie_rg-ew3000gx_HAS_IMAGE_METADATA:=1\n"
        "DEVICE_ruijie_rg-ew3000gx_SUPPORTED_DEVICES:=ruijie,rg-ew3000gx\n"
        "DEVICE_ruijie_rg-ew3000gx_PACKAGES:=kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware\n"
    )
if "DEVICE_ruijie_rg-ew3000gx-pro_NAME:=" not in ps:
    prof_blocks += (
        "DEVICE_ruijie_rg-ew3000gx-pro_NAME:=Ruijie RG-EW3000GX PRO\n"
        "DEVICE_ruijie_rg-ew3000gx-pro_HAS_IMAGE_METADATA:=1\n"
        "DEVICE_ruijie_rg-ew3000gx-pro_SUPPORTED_DEVICES:=ruijie,rg-ew3000gx-pro\n"
        "DEVICE_ruijie_rg-ew3000gx-pro_PACKAGES:=kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware\n"
    )
if prof_blocks:
    pmk.write_text(ps.replace(prof_anchor, prof_blocks + prof_anchor, 1), encoding="utf-8")

print("OK: Registered ruijie_rg-ew3000gx and ruijie_rg-ew3000gx-pro in ImageBuilder.")
PYEOF

# ---------------------------------------------------------------------------
# 5. Per-board build & verification functions
# ---------------------------------------------------------------------------
build_board() {
  local board="$1"
  local device_id="ruijie_${board}"
  local dts_name="mt7981b-ruijie-${board}"
  local fit_config
  if [[ "${board}" == "rg-ew3000gx" ]]; then
    fit_config="config@ruijie_ew3000gxi_gsw"
  elif [[ "${board}" == "rg-ew3000gx-pro" ]]; then
    fit_config="config-1"
  else
    die "Unknown board: ${board}"
  fi

  local bwork="${WORK_DIR}/board-${board}"
  rm -rf "${bwork}"
  mkdir -p "${bwork}/ib-out"

  log "[${board}] Compiling ${dts_name}.dts -> image-${dts_name}.dtb..."
  cp -f "${REPO_ROOT}/dts/${dts_name}.dts" "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek/${dts_name}.dts"

  cpp -nostdinc -x assembler-with-cpp \
    -I "${DTS_BUILD_DIR}/include" \
    -I "${DTS_BUILD_DIR}/arch/arm64/boot/dts" \
    -I "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek" \
    -undef -D__DTS__ \
    "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek/${dts_name}.dts" \
    -o "${bwork}/${dts_name}.dts.pre"

  dtc -@ -O dtb -o "${bwork}/image-${dts_name}.dtb" \
    -b 0 -i "${DTS_BUILD_DIR}/arch/arm64/boot/dts/mediatek" \
    -Wno-unit_address_vs_reg -Wno-simple_bus_reg -Wno-unit_address_format \
    -Wno-pci_bridge -Wno-pci_device_bus_num -Wno-pci_device_reg \
    -Wno-avoid_unnecessary_addr_size -Wno-alias_paths \
    -Wno-graph_child_address -Wno-graph_port -Wno-unique_unit_address \
    "${bwork}/${dts_name}.dts.pre"

  cp -f "${bwork}/image-${dts_name}.dtb" "${KDIR}/image-${dts_name}.dtb"

  log "[${board}] Building sysupgrade kernel FIT (${device_id}-kernel.bin, config=${fit_config})..."
  cat > "${KDIR}/${device_id}-kernel.bin.its" <<EOF
/dts-v1/;

/ {
	description = "ARM64 OpenWrt FIT (Flattened Image Tree)";
	#address-cells = <1>;

	images {
		kernel-1 {
			description = "ARM64 OpenWrt Linux-${LINUX_VERSION}";
			data = /incbin/("${KDIR}/Image.lzma");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "lzma";
			load = <0x48000000>;
			entry = <0x48000000>;
			hash-1 {
				algo = "crc32";
			};
			hash-2 {
				algo = "sha1";
			};
		};

		fdt-1 {
			description = "ARM64 OpenWrt ${device_id} device tree blob";
			data = /incbin/("${KDIR}/image-${dts_name}.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash-1 {
				algo = "crc32";
			};
			hash-2 {
				algo = "sha1";
			};
		};
	};

	configurations {
		default = "${fit_config}";
		${fit_config} {
			description = "OpenWrt ${device_id}";
			kernel = "kernel-1";
			fdt = "fdt-1";
		};
	};
};
EOF

  mkimage -f "${KDIR}/${device_id}-kernel.bin.its" "${KDIR}/${device_id}-kernel.bin" >/dev/null

  log "[${board}] Running official OpenWrt ImageBuilder for PROFILE=${device_id}..."
  make -C "${IB_DIR}" image \
    PROFILE="${device_id}" \
    PACKAGES="${PACKAGES_LIST}" \
    FILES="${FILES_OVERLAY}" \
    BIN_DIR="${bwork}/ib-out"

  local sysup_src manifest_src
  sysup_src="${bwork}/ib-out/openwrt-${VER}-mediatek-filogic-${device_id}-squashfs-sysupgrade.bin"
  manifest_src="${bwork}/ib-out/openwrt-${VER}-mediatek-filogic-${device_id}.manifest"
  [[ -f "${sysup_src}" ]] || die "[${board}] Expected sysupgrade image not produced: ${sysup_src}"
  [[ -f "${manifest_src}" ]] || die "[${board}] Expected manifest not produced: ${manifest_src}"

  log "[${board}] Building XZ-compressed (CRC32, 8 MiB dict) initramfs-kernel.bin..."
  mkdir -p "${bwork}/initrd-stage"
  tar -xf "${sysup_src}" -C "${bwork}/initrd-stage"
  unsquashfs -d "${bwork}/initrd-root" "${bwork}/initrd-stage/sysupgrade-${device_id}/root" >/dev/null 2>&1 || true
  [[ -x "${bwork}/initrd-root/sbin/init" ]] || die "[${board}] Extracted rootfs is missing /sbin/init"

  cp -f "${INITRAMFS_ASSETS_DIR}/init" "${bwork}/initrd-root/init"
  chmod 0755 "${bwork}/initrd-root/init"

  (
    cd "${bwork}/initrd-root"
    find . | LC_ALL=C sort | cpio -H newc -o -R 0:0 2>/dev/null | xz --check=crc32 -T1 > "${bwork}/initrd.cpio.xz"
  )

  cat > "${bwork}/${device_id}-initramfs.its" <<EOF
/dts-v1/;

/ {
	description = "ARM64 OpenWrt FIT (Flattened Image Tree)";
	#address-cells = <1>;

	images {
		kernel-1 {
			description = "ARM64 OpenWrt Linux-${LINUX_VERSION}";
			data = /incbin/("${INITRAMFS_ASSETS_DIR}/Image-initramfs.lzma");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "lzma";
			load = <0x48000000>;
			entry = <0x48000000>;
			hash-1 {
				algo = "crc32";
			};
			hash-2 {
				algo = "sha1";
			};
		};

		initrd-1 {
			description = "ARM64 OpenWrt ${device_id} initrd";
			data = /incbin/("${bwork}/initrd.cpio.xz");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			hash-1 {
				algo = "crc32";
			};
			hash-2 {
				algo = "sha1";
			};
		};

		fdt-1 {
			description = "ARM64 OpenWrt ${device_id} device tree blob";
			data = /incbin/("${bwork}/image-${dts_name}.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash-1 {
				algo = "crc32";
			};
			hash-2 {
				algo = "sha1";
			};
		};
	};

	configurations {
		default = "${fit_config}";
		${fit_config} {
			description = "OpenWrt ${device_id}";
			kernel = "kernel-1";
			fdt = "fdt-1";
			ramdisk = "initrd-1";
		};
	};
};
EOF

  local initramfs_out="${OUT_DIR}/openwrt-${VER}-mediatek-filogic-${device_id}-initramfs-kernel.bin"
  local sysup_out="${OUT_DIR}/openwrt-${VER}-mediatek-filogic-${device_id}-squashfs-sysupgrade.bin"
  local manifest_out="${OUT_DIR}/openwrt-${VER}-mediatek-filogic-${device_id}.manifest"

  mkimage -f "${bwork}/${device_id}-initramfs.its" "${initramfs_out}" >/dev/null
  cp -f "${sysup_src}" "${sysup_out}"
  cp -f "${manifest_src}" "${manifest_out}"

  if [[ "${SKIP_VERIFY}" != "true" ]]; then
    verify_board "${board}" "${initramfs_out}" "${sysup_out}" "${manifest_out}" "${bwork}/verify"
  fi

  (
    cd "${OUT_DIR}"
    LC_ALL=C sha256sum \
      "$(basename "${initramfs_out}")" \
      "$(basename "${sysup_out}")" \
      "$(basename "${manifest_out}")" \
      > "SHA256SUMS-${board}"
  )

  log "[${board}] Done:"
  ls -lh "${initramfs_out}" "${sysup_out}" "${manifest_out}" "${OUT_DIR}/SHA256SUMS-${board}"
}

verify_board() {
  local board="$1"
  local initramfs="$2"
  local sysup="$3"
  local manifest="$4"
  local vdir="$5"
  local device_id="ruijie_${board}"
  local fwtool="${IB_DIR}/staging_dir/host/bin/fwtool"

  log "[${board}] Running strict post-build verification checks..."
  rm -rf "${vdir}"
  mkdir -p "${vdir}/sysup" "${vdir}/sqfs" "${vdir}/initrd"

  dumpimage -l "${initramfs}" > "${vdir}/fit-initramfs.txt"
  dumpimage -T flat_dt -p 0 -o "${vdir}/initramfs-kernel.lzma" "${initramfs}" >/dev/null
  dumpimage -T flat_dt -p 1 -o "${vdir}/initramfs-initrd.xz" "${initramfs}" >/dev/null
  dumpimage -T flat_dt -p 2 -o "${vdir}/initramfs.dtb" "${initramfs}" >/dev/null

  tar -xf "${sysup}" -C "${vdir}/sysup"
  dumpimage -l "${vdir}/sysup/sysupgrade-${device_id}/kernel" > "${vdir}/fit-sysup-kernel.txt"
  dumpimage -T flat_dt -p 0 -o "${vdir}/sysup-kernel.lzma" "${vdir}/sysup/sysupgrade-${device_id}/kernel" >/dev/null
  dumpimage -T flat_dt -p 1 -o "${vdir}/sysup.dtb" "${vdir}/sysup/sysupgrade-${device_id}/kernel" >/dev/null

  xz -dc --format=lzma "${vdir}/initramfs-kernel.lzma" > "${vdir}/initramfs-Image"
  dtc -I dtb -O dts -o "${vdir}/decompiled.dts" "${vdir}/initramfs.dtb" 2>/dev/null

  unsquashfs -d "${vdir}/sqfs/root" "${vdir}/sysup/sysupgrade-${device_id}/root" >/dev/null 2>&1 || true
  (
    cd "${vdir}/initrd"
    xzcat "${vdir}/initramfs-initrd.xz" | cpio -idmu --no-absolute-filenames >/dev/null 2>&1 || true
  )

  local fwtool_meta=""
  if [[ -x "${fwtool}" ]]; then
    fwtool_meta="$("${fwtool}" -q -i /dev/stdout "${sysup}" | tr -d '\0')"
  fi

  python3 - "${board}" "${vdir}" "${manifest}" "${KERNEL_VERMAGIC}" "${fwtool_meta}" "${EXTRA_PACKAGES_NORMALIZED}" <<'PYEOF'
import json
import re
import subprocess
import sys
from pathlib import Path

board = sys.argv[1]
vdir = Path(sys.argv[2])
manifest_path = Path(sys.argv[3])
expected_vermagic = sys.argv[4]
fwtool_meta_raw = sys.argv[5]
extra_packages_raw = sys.argv[6]

device_id = f"ruijie_{board}"
compat = f"ruijie,{board}"

if board == "rg-ew3000gx":
    expected_model = "Ruijie RG-EW3000GX"
    expected_fit_cfg = "config@ruijie_ew3000gxi_gsw"
    expected_parts = [
        ("partition@0",      "BL2",          0x000000, 0x100000,  True),
        ("partition@100000", "u-boot-env",   0x100000, 0x80000,   False),
        ("partition@180000", "Factory",      0x180000, 0x200000,  True),
        ("partition@380000", "FIP",          0x380000, 0x200000,  True),
        ("partition@580000", "product_info", 0x580000, 0x80000,   True),
        ("partition@600000", "kdump",        0x600000, 0x80000,   True),
        ("partition@680000", "ubi",          0x680000, 0x7180000, False),
    ]
elif board == "rg-ew3000gx-pro":
    expected_model = "Ruijie RG-EW3000GX PRO"
    expected_fit_cfg = "config-1"
    expected_parts = [
        ("partition@0",       "BL2",          0x000000,  0x100000,  True),
        ("partition@100000",  "u-boot-env",   0x100000,  0x80000,   True),
        ("partition@180000",  "Factory",      0x180000,  0x200000,  True),
        ("partition@380000",  "FIP",          0x380000,  0x200000,  True),
        ("partition@580000",  "FIP2",         0x580000,  0x200000,  True),
        ("partition@780000",  "product_info", 0x780000,  0x80000,   True),
        ("partition@800000",  "kdump",        0x800000,  0x80000,   True),
        ("partition@880000",  "ubi",          0x880000,  0x2280000, False),
        ("partition@2b00000", "firmware2",    0x2b00000, 0x2280000, True),
        ("partition@4d80000", "backup",       0x4d80000, 0x2a80000, True),
    ]
else:
    sys.exit(f"ERROR: Unknown board {board}")

# 1. FIT configuration checks (both initramfs and sysupgrade embedded kernel)
fit_initramfs = (vdir / "fit-initramfs.txt").read_text(encoding="utf-8")
fit_sysup = (vdir / "fit-sysup-kernel.txt").read_text(encoding="utf-8")
assert f"Default Configuration: '{expected_fit_cfg}'" in fit_initramfs, f"Bad initramfs FIT config:\n{fit_initramfs}"
assert "Image 1 (initrd-1)" in fit_initramfs, "initramfs FIT missing Image 1 (initrd-1)"
assert f"Default Configuration: '{expected_fit_cfg}'" in fit_sysup, f"Bad sysupgrade FIT config:\n{fit_sysup}"

# 2. Initramfs kernel CONFIG_RD_XZ=y + NMBM OOB override + XZ CRC32 initrd
kbytes = (vdir / "initramfs-Image").read_bytes()
assert b"XZ-compressed data is corrupt" in kbytes, "initramfs kernel-1 missing CONFIG_RD_XZ=y"
assert b"mediatek,bmt-mtd-overridden-oobsize" in kbytes, "initramfs kernel-1 missing NMBM OOB override support"

xz_hdr = (vdir / "initramfs-initrd.xz").read_bytes()[:12]
assert xz_hdr == bytes.fromhex("fd377a585a0000016922de36"), f"Unexpected XZ CRC32 header: {xz_hdr.hex()}"
xz_info = subprocess.check_output(["xz", "-lvv", str(vdir / "initramfs-initrd.xz")], text=True)
assert re.search(r'Check:\s+CRC32\b', xz_info), f"XZ check is not CRC32:\n{xz_info}"
assert re.search(r'--lzma2=dict=8MiB\b', xz_info), f"Unexpected XZ dictionary size:\n{xz_info}"

# 3. Byte-identical DTB between initramfs and sysupgrade
assert (vdir / "initramfs.dtb").read_bytes() == (vdir / "sysup.dtb").read_bytes(), "DTB mismatch between initramfs and sysupgrade!"

# 4. Sysupgrade CONTROL + fwtool metadata
control_txt = (vdir / f"sysup/sysupgrade-{device_id}/CONTROL").read_text(encoding="utf-8")
assert f"BOARD={device_id}\n" in control_txt, f"Unexpected CONTROL:\n{control_txt}"
if fwtool_meta_raw.strip():
    meta = json.loads(fwtool_meta_raw)
    assert compat in meta.get("supported_devices", []), f"fwtool metadata missing {compat}: {meta}"

# 5. Decompiled DTB hardware assertions (balanced-brace parser, indentation-independent)
def extract_dts_node(text: str, node_name: str) -> str:
    m = re.search(rf'(?:^|[ \t]){re.escape(node_name)}\s*\{{', text, flags=re.M)
    assert m, f"DTB node '{node_name}' not found"
    start = m.end()
    depth = 1
    i = start
    while i < len(text) and depth > 0:
        ch = text[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        i += 1
    assert depth == 0, f"Unbalanced braces in DTB node '{node_name}'"
    return text[start : i - 1]

dts = (vdir / "decompiled.dts").read_text(encoding="utf-8")
assert (
    f'compatible = "{compat}\\0mediatek,mt7981";' in dts
    or f'compatible = "{compat}", "mediatek,mt7981";' in dts
), "Bad compatible string in DTB"
assert f'model = "{expected_model}";' in dts, "Bad model string in DTB"

sw_block = extract_dts_node(dts, "switch@1f")
assert re.search(r'reset-gpios = <0x[0-9a-f]+ 0x0*27 0x0+>;', sw_block), f"Missing GPIO 39 (0x27) reset-gpios in switch@1f:\n{sw_block}"
assert not re.search(r'reset-gpios = <0x[0-9a-f]+ 0x0*36\b', sw_block), "GPIO 54 (0x36) conflict found in switch@1f!"
assert 'mediatek,pnswap;' in dts, "Missing mediatek,pnswap; in sgmiisys0"

fl = extract_dts_node(dts, "flash@0")
assert 'mediatek,nmbm;' in fl, "Missing mediatek,nmbm;"
assert re.search(r'mediatek,bmt-max-ratio = <0x0*1>;', fl), "Missing mediatek,bmt-max-ratio = <1>"
assert re.search(r'mediatek,bmt-max-reserved-blocks = <0x0*40>;', fl), "Missing mediatek,bmt-max-reserved-blocks = <64>"
assert re.search(r'mediatek,bmt-mtd-overridden-oobsize = <0x0*40>;', fl), "Missing mediatek,bmt-mtd-overridden-oobsize = <64>"

parts_found = re.findall(r'(partition@[0-9a-f]+)\s*\{', fl)
assert len(parts_found) == len(expected_parts), f"Expected {len(expected_parts)} partitions, found {len(parts_found)}: {parts_found}"
for node, label, off, size, ro in expected_parts:
    body = extract_dts_node(fl, node)
    assert f'label = "{label}";' in body, f"{node} missing label {label}"
    m_reg = re.search(r'reg = <(0x[0-9a-f]+)\s+(0x[0-9a-f]+)>;', body)
    assert m_reg, f"{node} missing reg"
    got_off, got_size = int(m_reg.group(1), 16), int(m_reg.group(2), 16)
    assert (got_off, got_size) == (off, size), f"{node} ({label}) reg mismatch: got ({hex(got_off)}, {hex(got_size)}), want ({hex(off)}, {hex(size)})"
    if ro:
        assert 'read-only;' in body, f"{node} ({label}) must be read-only"
    else:
        assert 'read-only;' not in body, f"{node} ({label}) must be writable"
    if label == "Factory":
        assert 'eeprom@0' in body and re.search(r'reg = <0x0+\s+0x0*1000>;', body), "Missing Factory eeprom@0 <0x0 0x1000>"

# 6. Board support scripts present in BOTH squashfs and initrd rootfs
def has_case_entry(text: str, entry: str) -> bool:
    return bool(re.search(rf'^[ \t]*{re.escape(entry)}(?:\)|\|\\)$', text, flags=re.M))

for root_label, root_dir in [("squashfs", vdir / "sqfs/root"), ("initrd", vdir / "initrd")]:
    leds = (root_dir / "etc/board.d/01_leds").read_text(encoding="utf-8")
    assert has_case_entry(leds, compat), f"{root_label} 01_leds missing {compat}"

    net = (root_dir / "etc/board.d/02_network").read_text(encoding="utf-8")
    assert len(re.findall(rf'^[ \t]*{re.escape(compat)}(?:\)|\|\\)$', net, flags=re.M)) >= 2, f"{root_label} 02_network missing interface or MAC entry for {compat}"

    wifi = (root_dir / "etc/hotplug.d/ieee80211/11_fix_wifi_mac").read_text(encoding="utf-8")
    assert has_case_entry(wifi, compat), f"{root_label} 11_fix_wifi_mac missing {compat}"

    plat = (root_dir / "lib/upgrade/platform.sh").read_text(encoding="utf-8")
    m_fn = re.search(r'^platform_do_upgrade\(\)\s*\n?\{.*?\n\}', plat, flags=re.M | re.S)
    assert m_fn, f"{root_label} platform.sh missing platform_do_upgrade()"
    matching_arms = [arm for arm in m_fn.group(0).split(";;") if has_case_entry(arm, compat)]
    assert len(matching_arms) == 1, f"{root_label} platform.sh expected 1 case arm for {compat}, found {len(matching_arms)}"
    arm = matching_arms[0]
    assert 'CI_UBIPART="ubi"' in arm and 'nand_do_upgrade "$1"' in arm, f"{root_label} platform.sh arm for {compat} missing CI_UBIPART=ubi:\n{arm}"

assert (vdir / "initrd/init").is_file(), "initrd rootfs missing /init"

# 7. Verify official kernel vermagic and expected packages in manifest
manifest_lines = manifest_path.read_text(encoding="utf-8").splitlines()
pkgs = {}
for line in manifest_lines:
    parts = line.split(" - ", 1)
    if len(parts) == 2:
        pkgs[parts[0].strip()] = parts[1].strip()

extra_tokens = extra_packages_raw.split()
explicitly_removed = set()
explicitly_added = set()
for tok in extra_tokens:
    if tok.startswith("-"):
        name = tok[1:]
        explicitly_removed.add(name)
        explicitly_added.discard(name)
    else:
        name = tok.lstrip("+")
        explicitly_added.add(name)
        explicitly_removed.discard(name)

assert "kernel" in pkgs, "manifest missing kernel package"
assert expected_vermagic in pkgs["kernel"], f"kernel vermagic mismatch: got {pkgs['kernel']}, expected {expected_vermagic}"
for required_pkg in (
    "luci",
    "luci-ssl",
    "wpad-mbedtls",
    "openssh-sftp-server",
    "kmod-mt7915e",
    "kmod-mt7981-firmware",
    "mt7981-wo-firmware",
):
    if required_pkg not in explicitly_removed:
        assert required_pkg in pkgs, f"manifest missing required package: {required_pkg}"
if "wpad-basic-mbedtls" not in explicitly_added:
    assert "wpad-basic-mbedtls" not in pkgs, "wpad-basic-mbedtls should be replaced by wpad-mbedtls"

extra_summary = ""
if extra_tokens:
    present_extra = [p for p in sorted(explicitly_added) if p in pkgs]
    extra_summary = f", extra_packages=({len(present_extra)}/{len(explicitly_added)} direct manifest matches)"

print(
    f"ALL VERIFICATION ASSERTS PASSED for {board}: "
    f"FIT={expected_fit_cfg}, CONFIG_RD_XZ=y, XZ CRC32 8MiB, DTB byte-identical, "
    f"GPIO 39 GBE_RESET, NMBM OOB=64, {len(expected_parts)} MTD partitions exact, "
    f"board scripts in squashfs+initrd, vermagic={expected_vermagic}{extra_summary}."
)
PYEOF
}

for board in "${BOARDS[@]}"; do
  build_board "${board}"
done

# Write unified metadata and combined checksums
cat > "${OUT_DIR}/build-metadata.env" <<EOF
OPENWRT_VERSION=${VER}
OPENWRT_TAG=${TAG}
OPENWRT_REV=${OPENWRT_REV}
LINUX_VERSION=${LINUX_VERSION}
KERNEL_VERMAGIC=${KERNEL_VERMAGIC}
EXTRA_PACKAGES='${EXTRA_PACKAGES_NORMALIZED}'
EOF

if [[ "${TARGET_BOARD}" == "all" ]]; then
  (
    cd "${OUT_DIR}"
    LC_ALL=C sha256sum openwrt-"${VER}"-*.bin openwrt-"${VER}"-*.manifest > SHA256SUMS
  )
fi

log "Build complete! Output directory: ${OUT_DIR}"
ls -lh "${OUT_DIR}"
