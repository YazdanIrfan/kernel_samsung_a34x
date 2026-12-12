#!/bin/bash
set -euo pipefail

REPO_ROOT="$(pwd)"
mkdir -p "${REPO_ROOT}/bin"
export PATH="${REPO_ROOT}/bin:$PATH"

sudo apt-get update -y
sudo apt-get install -y curl wget git patch python3 lz4

curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo > bin/repo
chmod a+x bin/repo

# Sync AOSP common-android15-6.6 prebuilts/build tools
mkdir -p aosp-kernel && cd aosp-kernel
repo init -u https://android.googlesource.com/kernel/manifest -b common-android15-6.6 --depth=1
repo sync -j"$(nproc --all)"

cd prebuilts/clang/host/linux-x86
curl -fSL --retry 6 --retry-all-errors --retry-delay 15 \
  -o clang-r536225.tar.gz \
  "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main-kernel-2025/clang-r536225.tar.gz"
mkdir -p clang-r536225
tar -xzf clang-r536225.tar.gz -C clang-r536225
rm -f clang-r536225.tar.gz
cd kleaf
sed -i '/# keep sorted/a\    "r536225",' versions.bzl
cd "${REPO_ROOT}"
ln -sfn "${REPO_ROOT}/aosp-kernel/prebuilts" "${REPO_ROOT}/kernel/prebuilts"

# ---------------------------------------------------------------------------
# Integrate KernelSU-Next (pershoot/dev-susfs) + SUSFS v2.4.0 (android15-6.6)
# ---------------------------------------------------------------------------
KERNEL_DIR="${REPO_ROOT}/kernel-6.6"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "[+] Cloning pershoot/KernelSU-Next (dev-susfs)..."
git clone --filter=blob:none -b dev-susfs https://github.com/pershoot/KernelSU-Next.git "${TMP_DIR}/KernelSU-Next"

KSU_GIT_COUNT="$(git -C "${TMP_DIR}/KernelSU-Next" rev-list --count HEAD)"
KSU_REAL_VERSION="$((30000 + KSU_GIT_COUNT))"
KSU_REAL_TAG="$(git -C "${TMP_DIR}/KernelSU-Next" describe --tags --abbrev=0 2>/dev/null || echo 'v3.4.2')"
echo "[+] KernelSU-Next real version: ${KSU_REAL_VERSION} (${KSU_REAL_TAG})"

# Copy directly inside kernel-6.6/drivers/kernelsu so Bazel/Kleaf stays inside its package boundary
rm -rf "${KERNEL_DIR}/drivers/kernelsu"
cp -a "${TMP_DIR}/KernelSU-Next/kernel" "${KERNEL_DIR}/drivers/kernelsu"

# Replace broken symlink kernel/include/uapi -> ../../uapi with the real uapi/ directory
rm -rf "${KERNEL_DIR}/drivers/kernelsu/include/uapi"
cp -a "${TMP_DIR}/KernelSU-Next/uapi" "${KERNEL_DIR}/drivers/kernelsu/include/uapi"

# Bake real KSU version & tag into Kbuild (since .git is not copied into the kernel tree)
sed -i "s/KSU_VERSION_FALLBACK := 1/KSU_VERSION_FALLBACK := ${KSU_REAL_VERSION}/" "${KERNEL_DIR}/drivers/kernelsu/Kbuild"
sed -i "s/KSU_VERSION_TAG_FALLBACK := v0.0.1/KSU_VERSION_TAG_FALLBACK := ${KSU_REAL_TAG}/" "${KERNEL_DIR}/drivers/kernelsu/Kbuild"

echo "[+] Patching KernelSU-Next to block unprivileged [ksu_driver] reboot-magic supercalls..."
python3 - "${KERNEL_DIR}/drivers/kernelsu" << 'PYEOF'
import pathlib, sys

ksu_dir = pathlib.Path(sys.argv[1])

# 1. Restrict reboot-magic fd installation in supercall/supercall.c to root or manager only
sc_path = ksu_dir / "supercall" / "supercall.c"
sc = sc_path.read_text(encoding="utf-8")

old_susfs = """int ksu_supercall_reboot_handler(void __user **arg)
{
    struct ksu_install_fd_tw *tw;"""
new_susfs = """int ksu_supercall_reboot_handler(void __user **arg)
{
    struct ksu_install_fd_tw *tw;

    /* Block unprivileged apps from probing/installing [ksu_driver] */
    if (!manager_or_root())
        return 0;"""
assert sc.count(old_susfs) == 1, f"Expected 1 ksu_supercall_reboot_handler match, got {sc.count(old_susfs)}"
sc = sc.replace(old_susfs, new_susfs, 1)

old_kp = """    /* Check if this is a request to install KSU fd */
    if (magic1 == KSU_INSTALL_MAGIC1 && magic2 == KSU_INSTALL_MAGIC2) {
        struct ksu_install_fd_tw *tw;"""
new_kp = """    /* Check if this is a request to install KSU fd */
    if (magic1 == KSU_INSTALL_MAGIC1 && magic2 == KSU_INSTALL_MAGIC2) {
        struct ksu_install_fd_tw *tw;

        /* Block unprivileged apps from probing/installing [ksu_driver] */
        if (!manager_or_root())
            return 0;"""
assert sc.count(old_kp) == 1, f"Expected 1 reboot_handler_pre match, got {sc.count(old_kp)}"
sc = sc.replace(old_kp, new_kp, 1)
sc_path.write_text(sc, encoding="utf-8")

# 2. Defense-in-depth: restrict GET_INFO / GET_INFO_LEGACY / CHECK_SAFEMODE in supercall/dispatch.c
disp_path = ksu_dir / "supercall" / "dispatch.c"
disp = disp_path.read_text(encoding="utf-8")
for name in ("GET_INFO", "GET_INFO_LEGACY", "CHECK_SAFEMODE"):
    marker = f'.name = "{name}",'
    idx = disp.find(marker)
    assert idx != -1, f"Could not find {marker} in dispatch.c"
    next_perm = disp.find(".perm_check = always_allow", idx)
    assert next_perm != -1 and next_perm - idx < 200, f"Unexpected perm_check layout for {name}"
    disp = disp[:next_perm] + ".perm_check = manager_or_root" + disp[next_perm + len(".perm_check = always_allow"):]
disp_path.write_text(disp, encoding="utf-8")

print("[+] Successfully patched supercall/supercall.c and supercall/dispatch.c")
PYEOF

# Wire KernelSU-Next into drivers/Makefile and drivers/Kconfig
grep -q 'kernelsu' "${KERNEL_DIR}/drivers/Makefile" || \
  printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "${KERNEL_DIR}/drivers/Makefile"
grep -q 'source "drivers/kernelsu/Kconfig"' "${KERNEL_DIR}/drivers/Kconfig" || \
  python3 -c '
p = "'"${KERNEL_DIR}/drivers/Kconfig"'"
with open(p, "r") as f:
    s = f.read()
idx = s.rfind("endmenu")
assert idx != -1, "endmenu not found in drivers/Kconfig"
s = s[:idx] + "source \"drivers/kernelsu/Kconfig\"\n\n" + s[idx:]
with open(p, "w") as f:
    f.write(s)
'

echo "[+] Cloning simonpunk/susfs4ksu (gki-android15-6.6)..."
git clone --depth=1 -b gki-android15-6.6 https://gitlab.com/simonpunk/susfs4ksu.git "${TMP_DIR}/susfs4ksu"

echo "[+] Copying SUSFS source files into kernel-6.6..."
cp -f "${TMP_DIR}/susfs4ksu/kernel_patches/fs/"* "${KERNEL_DIR}/fs/"
cp -f "${TMP_DIR}/susfs4ksu/kernel_patches/include/linux/"* "${KERNEL_DIR}/include/linux/"

echo "[+] Applying 50_add_susfs_in_gki-android15-6.6.patch..."
(
  cd "${KERNEL_DIR}"
  git apply --whitespace=nowarn "${TMP_DIR}/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android15-6.6.patch"
  chmod +x scripts/link-vmlinux.sh
)

echo "[+] Enabling KernelSU-Next + SUSFS v2.4.0 configs in gki_defconfig..."
cat >> "${KERNEL_DIR}/arch/arm64/configs/gki_defconfig" << 'EOF'

# KernelSU-Next + SUSFS v2.4.0 (One UI / UN1CA A34x android15-6.6)
CONFIG_KSU=y
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
EOF

# Keep CONFIG_MODVERSIONS=y for One UI / UN1CA DLKM module ABI compatibility
grep -q '^CONFIG_KPROBES=y' "${KERNEL_DIR}/arch/arm64/configs/gki_defconfig" || \
  echo 'CONFIG_KPROBES=y' >> "${KERNEL_DIR}/arch/arm64/configs/gki_defconfig"
grep -q '^CONFIG_KALLSYMS_ALL=y' "${KERNEL_DIR}/arch/arm64/configs/gki_defconfig" || \
  echo 'CONFIG_KALLSYMS_ALL=y' >> "${KERNEL_DIR}/arch/arm64/configs/gki_defconfig"

# ---------------------------------------------------------------------------
# Standard UN1CA A34x One UI Kleaf build setup (A346BXXUHGZJ8)
# ---------------------------------------------------------------------------
cd "${REPO_ROOT}/kernel"

FTP="
build/kernel/_setup_env.sh
build/kernel/kleaf/impl/stamp.bzl
build/kernel/kleaf/impl/kernel_env.bzl
"

for f in $FTP; do
  sed -i "s/SOURCE_DATE_EPOCH=0/SOURCE_DATE_EPOCH\=\\\"\$\(date \+\%s\)\\\"/g" "$f"
done

sed -i "s/-maybe-dirty//g" "build/kernel/kleaf/impl/stamp.bzl"
sed -i "s/stable_scmversion_cmd = _get_status_at_path.*/stable_scmversion_cmd = \"echo \'\'\"/g" "build/kernel/kleaf/impl/stamp.bzl"
sed -i 's|SOURCE_DATE_EPOCH=0|SOURCE_DATE_EPOCH=\\"$(date +%s)\\"|' "kernel_device_modules-6.6/scripts/gen_build_config.py"
sed -i "s/r510928/r536225/" "kernel-6.6/build.config.constants"

mkdir -p ../out/target/product/a34x/obj/KERNEL_OBJ
python3 kernel_device_modules-6.6/scripts/gen_build_config.py \
  --kernel-defconfig mediatek-bazel_defconfig \
  --kernel-defconfig-overlays "sec_ogki_fragment.config mt6877_overlay.config mt6877_teegris_5_overlay.config" \
  --kernel-build-config-overlays "" \
  -m user \
  -o ../out/target/product/a34x/obj/KERNEL_OBJ/build.config

export DEVICE_MODULES_DIR="kernel_device_modules-6.6"
export BUILD_CONFIG="../out/target/product/a34x/obj/KERNEL_OBJ/build.config"
export OUT_DIR="../out/target/product/a34x/obj/KLEAF_OBJ"
export DIST_DIR="../out/target/product/a34x/obj/KLEAF_OBJ/dist"
export DEFCONFIG_OVERLAYS="sec_ogki_fragment.config mt6877_overlay.config mt6877_teegris_5_overlay.config"
export PROJECT="mgk_64_k66"
export MODE="user"
export SOURCE_DATE_EPOCH="$(date +%s)"
export SEC_BUILDNUMBER="ogkiA346BXXUHGZJ8"

chmod +x ./kernel_device_modules-6.6/build.sh
./kernel_device_modules-6.6/build.sh
