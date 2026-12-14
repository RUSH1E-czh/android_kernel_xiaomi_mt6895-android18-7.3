#!/usr/bin/env bash
set -euo pipefail

# ================== 可调参数 ==================
DEVICE="xaga"
ARCH="arm64"
JOBS="${JOBS:-$(nproc)}"
OUT_DIR="${OUT_DIR:-$PWD/out}"
AK3_DIR="${AK3_DIR:-$PWD/AnyKernel3}"
# 留空则自动探测；如果仓库有指定配置，直接填，例如 xaga_defconfig / gki_defconfig
DEFCONFIG="${DEFCONFIG:-}"
# 7.3 ACK 很多默认开 LTO，Actions 上建议关掉防 OOM
DISABLE_LTO="${DISABLE_LTO:-1}"
# 模块部署路径：GKI/vendor_dlkm 用 vendor_dlkm，旧布局用 vendor
MODULE_TARGET="${MODULE_TARGET:-vendor_dlkm}"
# ==============================================

echo "[*] Device: $DEVICE | Arch: $ARCH | Jobs: $JOBS"

# 1. 配置工具链：优先用环境变量 CLANG_PATH，否则找 clang
if [ -n "${CLANG_PATH:-}" ] && [ -x "$CLANG_PATH/bin/clang" ]; then
  export PATH="$CLANG_PATH/bin:$PATH"
fi
command -v clang >/dev/null || { echo "[-] clang not found, set CLANG_PATH"; exit 1; }
echo "[*] Clang: $(clang --version | head -n1)"

# 2. 自动探测 defconfig
if [ -z "$DEFCONFIG" ]; then
  DEFCONFIG=$(find arch/arm64/configs -maxdepth 1 -type f \
    \( -iname "*${DEVICE}*defconfig" -o -iname "*mt6895*defconfig" -o -iname "gki_defconfig" \) \
    2>/dev/null | head -n1 | xargs -r basename)
fi
[ -n "$DEFCONFIG" ] || { echo "[-] 找不到 defconfig，请手动指定 DEFCONFIG=xxx_defconfig"; exit 1; }
echo "[*] DEFCONFIG: $DEFCONFIG"

# 3. 构建命令通用参数
MAKE_ARGS=(
  -C "$PWD"
  O="$OUT_DIR"
  ARCH="$ARCH"
  LLVM=1
  LLVM_IAS=1
  CROSS_COMPILE=aarch64-linux-gnu-
  -j"$JOBS"
)

# 如果仓库自带 build.sh，可选择走它；否则走 make
if [ "${USE_REPO_BUILD_SH:-0}" = "1" ] && [ -x ./build.sh ]; then
  echo "[*] Using repo build.sh"
  ./build.sh
else
  rm -rf "$OUT_DIR"
  mkdir -p "$OUT_DIR"

  echo "[*] defconfig..."
  make "${MAKE_ARGS[@]}" "$DEFCONFIG"

  if [ "$DISABLE_LTO" = "1" ]; then
    echo "[*] Disabling LTO to avoid runner OOM..."
    ./scripts/config --file "$OUT_DIR/.config" \
      -d LTO_CLANG -d LTO_CLANG_THIN -d LTO_CLANG_FULL \
      -e LTO_NONE || true
  fi

  echo "[*] Building kernel Image..."
  make "${MAKE_ARGS[@]}" Image

  echo "[*] Building dtbs..."
  make "${MAKE_ARGS[@]}" dtbs || true

  echo "[*] Building modules..."
  make "${MAKE_ARGS[@]}" modules || true

  echo "[*] Installing modules..."
  make "${MAKE_ARGS[@]}" INSTALL_MOD_PATH="$OUT_DIR/modules" modules_install || true
fi

# 4. 找 Image
KERNEL_IMG=""
for f in \
  "$OUT_DIR/arch/arm64/boot/Image.gz" \
  "$OUT_DIR/arch/arm64/boot/Image" \
  "$OUT_DIR/arch/arm64/boot/Image.lz4"; do
  [ -f "$f" ] && KERNEL_IMG="$f" && break
done
[ -n "$KERNEL_IMG" ] || { echo "[-] 没找到 Image/Image.gz"; exit 1; }
echo "[+] Kernel image: $KERNEL_IMG"

# 5. 准备 AnyKernel3
if [ ! -d "$AK3_DIR/.git" ]; then
  git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git "$AK3_DIR"
fi

# 清掉模板里无关机型的 Image/dtb
rm -f "$AK3_DIR"/Image* "$AK3_DIR"/dtb "$AK3_DIR"/dtbo.img 2>/dev/null || true
rm -rf "$AK3_DIR/modules" "$AK3_DIR/dtb" 2>/dev/null || true

# 放内核
if [[ "$KERNEL_IMG" == *.gz ]]; then
  cp "$KERNEL_IMG" "$AK3_DIR/Image.gz"
else
  cp "$KERNEL_IMG" "$AK3_DIR/Image"
fi

# 收 dtb
mkdir -p "$AK3_DIR/dtb"
find "$OUT_DIR/arch/arm64/boot/dts" -type f -name "*.dtb" \
  -exec cp {} "$AK3_DIR/dtb/" \; 2>/dev/null || true

# 如果有 dtbo.img，也收进去（没有就跳过，沿用底包）
if [ -f "$OUT_DIR/arch/arm64/boot/dtbo.img" ]; then
  cp "$OUT_DIR/arch/arm64/boot/dtbo.img" "$AK3_DIR/dtbo.img"
  echo "[*] dtbo.img included"
else
  echo "[!] 未生成 dtbo.img，AK3 将沿用底包 dtbo"
fi

# 收模块
if [ -d "$OUT_DIR/modules/lib/modules" ]; then
  mkdir -p "$AK3_DIR/modules/$MODULE_TARGET"
  find "$OUT_DIR/modules/lib/modules" -type f \( -name "*.ko" -o -name "modules.*" \) \
    -exec cp {} "$AK3_DIR/modules/$MODULE_TARGET/" \;
  echo "[*] Modules packed into modules/$MODULE_TARGET"
fi

# 6. 写 anykernel.sh
cat > "$AK3_DIR/anykernel.sh" <<'EOF'
properties() { '
kernel.string=Android 18 / Linux 7.3 test kernel for xaga
do.devicecheck=1
do.modules=1
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=xaga
device.name2=22041216C
device.name3=22041216UC
device.name4=Redmi Note 11T Pro
device.name5=Redmi Note 11T Pro+
device.name6=POCO X4 GT
supported.versions=
supported.patchlevels=
'; }

BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

split_boot;
flash_boot;
flash_dtbo;
EOF

# 7. 打包
STAMP=$(date +%Y%m%d-%H%M)
ZIP_NAME="${DEVICE}-android18-7.3-AK3-${STAMP}.zip"
( cd "$AK3_DIR" && zip -r9 "$PWD/$ZIP_NAME" . -x ".git/*" "*.zip" >/dev/null )
echo "[+] Done: $PWD/$ZIP_NAME"
