#!/bin/zsh
# 造一个「空间」演示用的假家目录：空间星图、大件旧物、重影文件、应用与残留、开机自启都能拿它跑，不碰真实文件。
#   ./scripts/make-demo-space.sh /tmp/gleam-space
#   GLEAM_BACKGROUND=0 GLEAM_HOME=/tmp/gleam-space build/Gleam.app/Contents/MacOS/Gleam
#
# 看上去约 10 GB、20 万个文件，实际占用不到 600 MB：大文件都是几份随机数据的 APFS 克隆（cp -c），
# 小文件绝大多数是 0 字节。所以这里的「实际可释放」会比显示的大小小得多，这是对的。
# 目录必须是空的，或者是这个脚本以前造的（里面有标记文件 .gleam-fake-home，应用也靠它认假家目录，见 FakeHome.swift）；别的目录一律不动。
set -euo pipefail
setopt null_glob
H="${1:?用法：make-demo-space.sh 目录}"
[[ "$H" == /* ]] || H="$PWD/$H"
H="${H:A}"
REAL="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[[ "$H" != "/" && "$H" != "${REAL:A}" && "${REAL:A}" != "$H"/* ]] || { echo "不能用这个目录：$H"; exit 1; }
if [[ -e "$H" ]]; then
  if [[ -f "$H/.gleam-fake-home" ]]; then
    # chmod 000 的那个文件夹要先放开，不然删不掉
    [[ -d "$H/Documents/上锁的文件夹" ]] && chmod 755 "$H/Documents/上锁的文件夹"
    rm -rf "$H"
  elif [[ -n "$(ls -A "$H")" ]]; then
    echo "目录不是空的，也不是这个脚本造的，没有动它：$H"; exit 1
  fi
fi
mkdir -p "$H"
: > "$H/.gleam-fake-home"

# ---------------------------------------------------------------- 大文件
# 种子：每种大小一份随机数据，其余都从它克隆，不另占空间。
SEED="$H/.gleam-seed"
mkdir -p "$SEED"
for mb in 1 2 4 7 12 20 33 54 88; do
  dd if=/dev/urandom of="$SEED/$mb" bs=1048576 count=$mb status=none
done
# big <MB> <相对路径>：克隆一份
big() { mkdir -p "$H/${2:h}"; cp -c "$SEED/$1" "$H/$2"; }
# uniq_blob <MB> <相对路径>：独立的一份，移走它真的能腾出这么多
uniq_blob() { mkdir -p "$H/${2:h}"; dd if=/dev/urandom of="$H/$2" bs=1048576 count="$1" status=none; }

# 影片
for i in {01..14}; do big 88 "Movies/2025 冰岛旅行/原片/DJI_00$i.mov"; done
for i in {1..6}; do big 54 "Movies/2025 冰岛旅行/原片/C00$i.mp4"; done
for i in {1..9}; do big 20 "Movies/2025 冰岛旅行/代理/DJI_00$i proxy.mov"; done
big 54 "Movies/2025 冰岛旅行/冰岛 终版 4K.mov"
big 33 "Movies/2025 冰岛旅行/冰岛 1080p.mp4"
for i in {1..7}; do big 54 "Movies/婚礼.fcpbundle/Original Media/clip$i.mov"; done
for i in {1..5}; do big 33 "Movies/婚礼.fcpbundle/Render Files/r$i.mov"; done
for i in {1..8}; do big 20 "Movies/录屏/录屏 2026-0$i-12.mov"; done
uniq_blob 48 "Movies/毕业短片.mov"

# 资源库
for i in {1..9}; do big 33 "Library/Caches/com.google.Chrome/Default/Cache/data_$i"; done
for i in {1..5}; do big 20 "Library/Caches/com.spotify.client/Data/s$i"; done
for a in com.tinyspeck.slackmacgap org.mozilla.firefox Homebrew JetBrains pip; do
  for i in {1..3}; do big 12 "Library/Caches/$a/blob$i"; done
done
for i in {1..6}; do big 54 "Library/Application Support/MobileSync/Backup/0000$i/image.db"; done
for i in {1..5}; do big 20 "Library/Application Support/Slack/Cache/f$i"; done
for i in {1..4}; do big 33 "Library/Application Support/Code/User/w$i.vscdb"; done
for i in {1..4}; do big 7 "Library/Application Support/obs-studio/plugin$i.bin"; done
for p in Weather Notes Gleam Player; do
  for i in {1..3}; do big 33 "Library/Developer/Xcode/DerivedData/$p-bxkcmquz/Build/obj$i"; done
done
for i in {1..5}; do big 88 "Library/Developer/CoreSimulator/Devices/A$i/data.img"; done
for i in {1..3}; do big 54 "Library/Developer/Xcode/iOS DeviceSupport/27.$i/dyld_cache"; done
for c in com.apple.mail com.tencent.xinWeChat com.example.Gone notion.id; do
  for i in {1..3}; do big 20 "Library/Containers/$c/Data/Library/store$i.db"; done
done
for i in {1..4}; do big 12 "Library/Group Containers/group.chat/m$i.sqlite"; done
for i in {1..5}; do big 7 "Library/Logs/DiagnosticReports/r$i.ips"; done
for i in {1..4}; do big 20 "Library/Mobile Documents/com~apple~CloudDocs/旅行计划/附件$i.pdf"; done
for i in {1..3}; do big 12 "Library/Mobile Documents/com~apple~CloudDocs/手写笔记/n$i.pages"; done

# 项目
for i in {1..6}; do big 33 "Projects/render-farm/out/v0$i.mp4"; done
for i in {1..24}; do big 7 "Projects/render-farm/frames/f_$i.png"; done
for i in {1..9}; do big 20 "Projects/gleam-demo/target/release/deps/lib$i.rlib"; done
for i in {1..7}; do big 12 "Projects/gleam-demo/target/debug/incremental/q$i.bin"; done
for i in {1..4}; do big 33 "Projects/ml-notes/checkpoints/epoch$i.safetensors"; done
for i in {1..3}; do big 20 "Projects/web-shop/.git/objects/pack/pack-$i.pack"; done
big 12 "Projects/web-shop/public/hero.mp4"

# 图片
for i in {1..14}; do big 20 "Pictures/照片图库.photoslibrary/originals/$i/IMG_$i.heic"; done
for i in {1..6}; do big 33 "Pictures/照片图库.photoslibrary/resources/derivatives/v$i.mov"; done
for i in {0401..0418}; do big 12 "Pictures/RAW/2025 东京/DSC_$i.NEF"; done
for i in {0501..0510}; do big 12 "Pictures/RAW/2024 济州/DSC_$i.NEF"; done
for i in {1..5}; do big 4 "Pictures/截屏/截屏 $i.png"; done

# 虚拟机、模型、下载、文稿、音乐、桌面
for i in {1..7}; do big 88 "VMs/Ubuntu 24.04.utm/Data/disk$i.qcow2"; done
for i in {1..4}; do big 88 "VMs/windows11-$i.qcow2"; done
for i in {1..5}; do big 88 ".cache/huggingface/hub/models--qwen--demo/blobs/b$i"; done
for i in {1..4}; do big 54 ".cache/huggingface/hub/models--whisper--large/blobs/w$i"; done
for i in {1..5}; do big 12 ".npm/_cacache/content-v2/c$i"; done
for i in {1..4}; do big 20 ".cargo/registry/cache/idx/k$i.crate"; done
uniq_blob 40 "Downloads/Xcode_27.xip"
big 88 "Downloads/ubuntu-24.04.iso"
big 54 "Downloads/Figma.dmg"
big 20 "Downloads/driver-setup.pkg"
for i in {1..3}; do big 12 "Downloads/dataset/part$i.csv"; done
ditto -c -k --keepParent "$H/Downloads/dataset" "$H/Downloads/dataset.zip"   # 真的压缩包：Gleam 会和旁边的文件夹逐个文件对
big 20 "Downloads/movie.mkv.crdownload"
big 7 "Downloads/说明书.pdf"
touch -t "$(date -v-200d +%Y%m%d%H%M)" "$H/Downloads/说明书.pdf"
for i in {1..4}; do big 20 "Documents/设计稿/海报 v$i.psd"; done
for i in {1..6}; do big 7 "Documents/课程录音/第 $i 讲.m4a"; done
for i in {1..3}; do big 33 "Documents/论文/数据集$i.tar.gz"; done
big 4 "Documents/年度报告.pdf"
for i in {01..16}; do big 12 "Music/无损/曲目 $i.flac"; done
for i in {1..6}; do big 20 "Music/采样包/loops$i.wav"; done
big 33 "Desktop/待整理/旧硬盘镜像.dmg"
for i in {1..5}; do big 7 "Desktop/待整理/扫描件 $i.pdf"; done

# ---------------------------------------------------------------- 重影文件：3 组，其中一组是克隆
uniq_blob 6 "Documents/发布会.mp4"
cp "$H/Documents/发布会.mp4" "$H/Downloads/发布会.mp4"
uniq_blob 5 "Pictures/合影.tiff"
cp "$H/Pictures/合影.tiff" "$H/Desktop/合影 副本.tiff"
cp "$H/Pictures/合影.tiff" "$H/Downloads/合影 (1).tiff"
uniq_blob 5 "Documents/访谈.wav"
cp -c "$H/Documents/访谈.wav" "$H/Desktop/访谈 副本.wav"

# 硬链接
uniq_blob 8 "Music/现场.flac"
ln "$H/Music/现场.flac" "$H/Music/现场（链接）.flac"

# ---------------------------------------------------------------- 应用、残留、启动项
APP="$H/Applications/Demo.app/Contents"
mkdir -p "$APP/MacOS"
cat > "$APP/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.Demo</string>
<key>CFBundleName</key><string>Demo</string>
<key>CFBundleExecutable</key><string>Demo</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.1</string>
</dict></plist>
PL
print '#!/bin/sh\nexit 0' > "$APP/MacOS/Demo"; chmod 755 "$APP/MacOS/Demo"
big 20 "Applications/Demo.app/Contents/Resources/assets.car"
big 7 "Library/Caches/com.example.Demo/cache.db"
big 12 "Library/Application Support/com.example.Demo/data.sqlite"
mkdir -p "$H/Library/Preferences" "$H/Library/LaunchAgents" "$H/Library/Saved Application State/com.example.Demo.savedState"
print '<plist version="1.0"><dict/></plist>' > "$H/Library/Preferences/com.example.Demo.plist"
print '<plist version="1.0"><dict/></plist>' > "$H/Library/Preferences/com.example.Gone.plist"
big 4 "Library/Application Support/com.example.Gone/old.sqlite"

# 几个编出来的应用，图标是下面现画的（圆角方块、渐变、一个简单的形状），不用任何真的应用的图标：截图可以放心公开。
# demo_app <名字> <id 末段> <版本> <本体 MB> <缓存 MB> <数据 MB> <上面的颜色> <下面的颜色> <形状：ring|bars|dot|wave>
demo_app() {
  local a="$H/Applications/$1.app/Contents" id="com.example.$2" png="$SEED/$2.png"
  mkdir -p "$a/MacOS" "$a/Resources"
  cat > "$a/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>$1</string>
<key>CFBundleExecutable</key><string>$2</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$3</string>
</dict></plist>
PL
  print '#!/bin/sh\nexit 0' > "$a/MacOS/$2"; chmod 755 "$a/MacOS/$2"
  perl -MCompress::Zlib -e '
    my ($out, $top, $end, $shape) = @ARGV; my $n = 256; my $raw = "";
    my @t = map { hex } $top =~ /../g; my @e = map { hex } $end =~ /../g;
    sub cover { my $d = shift; $d < -0.5 ? 1 : $d > 0.5 ? 0 : 0.5 - $d }   # 离边缘的距离 → 这个像素盖住多少
    for my $y (0 .. $n - 1) { $raw .= "\0"; for my $x (0 .. $n - 1) {
      my ($u, $v) = ($x - $n / 2 + 0.5, $y - $n / 2 + 0.5);
      my ($qx, $qy) = (abs($u) - 56, abs($v) - 56); $_ = $_ > 0 ? $_ : 0 for $qx, $qy;
      my $in = cover(sqrt($qx * $qx + $qy * $qy) - 48);
      my $r = sqrt($u * $u + $v * $v); my $s = 0;
      if ($shape eq "ring") { $s = cover(abs($r - 42) - 11) }
      elsif ($shape eq "dot") { $s = cover($r - 26); my $o = cover(abs($r - 56) - 4); $s = $o if $o > $s }
      elsif ($shape eq "bars") { for ([-44, 26], [-15, 50], [14, 36], [43, 58]) { my ($bx, $h) = @$_; my ($dx, $dy) = (abs($u - $bx) - 4, abs($v) - $h + 5);
        $_ = $_ > 0 ? $_ : 0 for $dx, $dy; my $c = cover(sqrt($dx * $dx + $dy * $dy) - 5); $s = $c if $c > $s } }
      else { for my $k (-26, 0, 26) { my $c = abs($u) < 58 ? cover((abs($v - $k - 9 * sin($u / 13)) - 5) * 0.85) : 0; $s = $c if $c > $s } }
      my $m = $y / $n; $raw .= pack("C4", (map { my $b = $t[$_] + ($e[$_] - $t[$_]) * $m; $b + (255 - $b) * $s * 0.94 } 0 .. 2), 255 * $in);
    } }
    sub chunk { my ($k, $d) = @_; pack("N", length $d) . $k . $d . pack("N", crc32($k . $d)) }
    open my $f, ">", $out or die; binmode $f;
    print $f "\x89PNG\r\n\x1a\n", chunk("IHDR", pack("NNC5", $n, $n, 8, 6, 0, 0, 0)), chunk("IDAT", compress($raw)), chunk("IEND", "");
  ' "$png" "$7" "$8" "$9"
  sips -s format icns "$png" --out "$a/Resources/AppIcon.icns" >/dev/null
  big "$4" "Applications/$1.app/Contents/Resources/assets.car"
  big "$5" "Library/Caches/$id/cache.db"
  big "$6" "Library/Application Support/$id/data.sqlite"
}
demo_app 小岛地图 Island 3.2 54 20 33 5EEAD4 0E7490 dot
demo_app 声波 Sonar 1.8.1 33 12 7 F9A8D4 9D174D bars
demo_app 慢日记 SlowDiary 5.0 20 4 12 FDE68A B45309 wave
demo_app 拾光 Glimmer 2.4 12 33 20 C4B5FD 5B21B6 ring

agent() {
  cat > "$H/Library/LaunchAgents/$1.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$1</string>
<key>ProgramArguments</key><array><string>$2</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
PL
}
agent com.example.Demo.helper "$APP/MacOS/Demo"
agent com.example.Missing "$H/Applications/Missing.app/Contents/MacOS/Missing"

# ---------------------------------------------------------------- 不能动的、看不到的
mkdir -p "$H/.ssh" "$H/Library/Keychains"
print key > "$H/.ssh/id_ed25519"
print kc > "$H/Library/Keychains/login.keychain-db"
big 7 "Documents/上锁的文件夹/看不到.bin"

# ---------------------------------------------------------------- 小文件：约 18 万个 0 字节，2 万个 4 KiB
/usr/bin/perl -e '
  use strict; use warnings; use File::Path qw(make_path);
  my ($h) = @ARGV; my $k = "x" x 4096;
  sub fill { my ($dir, $n, $full, $ext) = @_; make_path($dir);
    for my $i (1..$n) { open(my $f, ">", "$dir/f$i.$ext") or die "$dir: $!"; print $f $k if $i <= $full; close $f; } }
  for my $p (1..1050) { my $d = "$h/Projects/web-shop/node_modules/pkg-$p";
    fill("$d/dist", 90, 14, "js"); fill("$d/types", 40, 2, "ts"); }
  for my $p (1..120) { fill("$h/Projects/ml-notes/.venv/lib/python3.13/site-packages/mod_$p", 150, 20, "py"); }
  for my $p (1..60) { fill("$h/Library/Caches/com.google.Chrome/Default/Code Cache/js/$p", 200, 40, "bin"); }
  for my $p (1..40) { fill("$h/Library/Application Support/Code/CachedData/$p", 260, 30, "json"); }
  for my $p (1..50) { fill("$h/Documents/邮件归档/$p", 220, 20, "eml"); }
  for my $p (1..30) { fill("$h/Library/Containers/com.apple.mail/Data/Library/Messages/$p", 300, 10, "emlx"); }
' "$H"

# 几样很久没动过的东西（「新旧」着色和大件旧物用）
touch -t 202301010000 "$H/Movies/婚礼.fcpbundle/Original Media/"*.mov "$H/VMs/windows11-1.qcow2" "$H/Pictures/RAW/2024 济州/"*.NEF
touch -t "$(date -v-14m +%Y%m%d%H%M)" "$H/Documents/论文/"* "$H/Downloads/Figma.dmg" "$H/Music/采样包/"*
touch -t "$(date -v-40d +%Y%m%d%H%M)" "$H/Movies/录屏/"* "$H/Projects/render-farm/out/"*
touch -t "$(date -v-10d +%Y%m%d%H%M)" "$H/Projects/render-farm/frames/"* "$H/Pictures/截屏/"*

# 种子用完就放手：克隆出来的文件还留着数据
rm -rf "$SEED"
chmod 000 "$H/Documents/上锁的文件夹"
echo "演示目录已就绪：$H"
echo "看上去：$(du -sh "$H" 2>/dev/null | awk '{print $1}')（克隆按各自的大小重复计算）"
