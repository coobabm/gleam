#!/bin/zsh
# 编译 Rust 引擎和 SwiftUI 界面，组装成 build/Gleam.app 并做本机临时签名。
#   ./scripts/build-app.sh          # release
#   ./scripts/build-app.sh debug    # 调试版
set -euo pipefail

ROOT="${0:A:h:h}"
CONFIG="${1:-release}"
export MACOSX_DEPLOYMENT_TARGET=15.0
# 界面固定链接 core/target/release 里的静态库（见 Package.swift），所以这里也写死：
# 外面设了别的 CARGO_TARGET_DIR 时跟着走的话，新引擎编到别处，程序里链的还是旧的。
export CARGO_TARGET_DIR="$ROOT/core/target"

# 缺工具时一开始就说清楚，不要编到一半才失败。Rust 用哪个版本由 core/rust-toolchain.toml 决定。
for t in cargo swift afinfo sips iconutil strip codesign; do
  command -v $t >/dev/null || { echo "缺少 $t：需要 Xcode 和 Rust（https://rustup.rs）。" >&2; exit 1; }
done

# 音效必须都是双声道 44.1 kHz（播放节点只用这一种格式）。换素材时最容易弄错，放在编译前查。
echo "==> 检查音效格式"
for f in "$ROOT/app/Resources/Sounds/"*.wav; do
  if ! afinfo "$f" 2>/dev/null | grep -Eq '2 ch, +44100 Hz'; then
    echo "音效格式不对：$f" >&2
    echo "  现在是：$(afinfo "$f" 2>/dev/null | grep 'Data format' || echo '读不出来')" >&2
    echo "  要转成双声道 44100 Hz，例如：afconvert -f WAVE -d LEI16@44100 -c 2 输入.wav 输出.wav" >&2
    exit 1
  fi
done

echo "==> Rust 引擎"
# 把编译机器上的目录换成短名字，否则 panic 信息里的源码路径会把用户名带进程序。
# 用 CARGO_ENCODED_RUSTFLAGS（以 0x1f 分隔），路径里有空格也没关系；已有的 RUSTFLAGS 保留。
rustflags=(
  ${=RUSTFLAGS:-}
  "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry/src=/cargo"
  "--remap-path-prefix=$ROOT=/gleam"
)
(cd "$ROOT/core" && CARGO_ENCODED_RUSTFLAGS="${(pj:\x1f:)rustflags}" cargo build --release)

echo "==> SwiftUI 界面 ($CONFIG)"
(cd "$ROOT/app" && swift build -c "$CONFIG")
BIN="$(cd "$ROOT/app" && swift build -c "$CONFIG" --show-bin-path)/Gleam"

APP="$ROOT/build/Gleam.app"
echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Sounds"
cp "$BIN" "$APP/Contents/MacOS/Gleam"
cp "$ROOT/app/Resources/Sounds/"*.wav "$APP/Contents/Resources/Sounds/"
cp "$ROOT/app/Resources/Info.plist" "$APP/Contents/Info.plist"
# 版本号只在 Cargo.toml 里改；构建号是 git 提交数（没有 git 记录时用 1）。
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/core/Cargo.toml" | head -1)"
BUILD="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"
# 随程序附上许可证：自己的、音效来源、静态链接的 Rust 库。
cp "$ROOT/LICENSE" "$ROOT/CREDITS.md" "$APP/Contents/Resources/"
"$ROOT/scripts/third-party-notices.sh" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.txt"

echo "==> 图标"
ICONSET="$ROOT/build/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
"$BIN" --export-icon "$ROOT/build/icon_1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ROOT/build/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d "$ROOT/build/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

if [[ "$CONFIG" == release ]]; then
  echo "==> 去掉符号表"
  # 崩溃日志要靠 dSYM 还原，留一份在 build/ 里（和这次的程序 UUID 一致）。
  rm -rf "$ROOT/build/Gleam.dSYM"
  [[ ! -d "$BIN.dSYM" ]] || cp -R "$BIN.dSYM" "$ROOT/build/Gleam.dSYM"
  # 先去掉链接器自带的签名，strip 就不会警告；后面会重新签。
  codesign --remove-signature "$APP/Contents/MacOS/Gleam"
  strip -Sx "$APP/Contents/MacOS/Gleam"
fi

# runtime 打开强化运行时：别的程序不能用 DYLD_INSERT_LIBRARIES 把自己的代码塞进来，借走“完全磁盘访问权限”。
echo "==> 签名（ad-hoc）"
codesign --force --sign - --options runtime --timestamp=none "$APP"
codesign --verify --strict "$APP"

echo "完成：$APP"
du -sh "$APP"
