#!/bin/zsh
# 造一个假家目录，里面有几个虚构的视频工程，用来演示和测试「视频工程」页。不碰真实文件。
#   scripts/make-demo-video.sh /tmp/gleam-demo-video [--big 260] [--denied]
#   GLEAM_HOME=/tmp/gleam-demo-video build/Gleam.app/Contents/MacOS/Gleam
#
#   --big N    另加一个有 N 段逐帧画面、N 组版本的大工程，测长列表的滚动（用 APFS 克隆，几乎不占空间）
#   --denied   让「文稿」读不了，看没有权限时的样子
#
# 有 ffmpeg 就画几支真的小短片（引擎会取画面来比），没有就写随机数据（引擎会说读不出画面）。
# 只写在给定的文件夹里；真实的家目录、它里面和它上面的文件夹一律拒绝；不是这个脚本造的文件夹也不清空。
[ -n "$ZSH_VERSION" ] || exec /bin/zsh "$0" "$@"  # 用 bash 或 sh 来跑也行
set -euo pipefail
export LC_ALL=en_US.UTF-8

die() { print -u2 -- "$*"; exit 2; }
[[ $# -ge 1 && $1 != -* ]] || die "用法：make-demo-video.sh 目录 [--big N] [--denied]"
ASKED=$1; shift
BIG=0; DENIED=0
while (( $# )); do
  case $1 in
    --big) [[ ${2:-} == <-> ]] || die "--big 后面要跟一个数"; BIG=$2; shift 2 ;;
    --denied) DENIED=1; shift ;;
    *) die "不认识的参数：$1" ;;
  esac
done

REAL=$(/usr/bin/id -P | /usr/bin/awk -F: '{print $9}'); REAL=${REAL:A}
H=${ASKED:A}                                  # 解析掉符号链接，下面都按真实位置判断
[[ -n $REAL && $H == /* && $H != / ]] || die "拒绝：$ASKED"
[[ $H != $REAL && $H != $REAL/* && $REAL != $H/* ]] || die "拒绝：不能用真实的家目录，也不能在它里面或上面（$H）"
MARK="$H/.gleam-demo-video"
if [[ -e $H ]]; then
  [[ -d $H && -f $MARK ]] || [[ -d $H && -z "$(/bin/ls -A "$H")" ]] || die "拒绝：$H 已经存在，而且不是这个脚本造的"
  /bin/chmod -R u+rwX "$H" 2>/dev/null || true
  /bin/rm -rf -- "$H"
fi
/bin/mkdir -p "$H"; : > "$MARK"
: > "$H/.gleam-fake-home"                    # 应用靠它认假家目录（见 FakeHome.swift）
umask 022

FF=$(whence -p ffmpeg || true)
W="$H/.make"; mkdir -p "$W"
ago() { date -v-"$1"d +%Y%m%d%H%M; }           # 几天以前；0 天算两小时前
stamp() {                                     # stamp <天> <路径>…：整棵改日期
  local t; if [[ $1 == 0 ]]; then t=$(date -v-2H +%Y%m%d%H%M); else t=$(ago $1); fi
  shift; find "$@" -exec touch -h -t $t {} +
}
text() { mkdir -p "${2:h}"; print -r -- "$3" > "$2"; stamp $1 "$2"; }          # text <天> <文件> <内容>
blob() { mkdir -p "${2:h}"; dd if=/dev/urandom of="$2" bs=256k count=$3 status=none; stamp $1 "$2"; }  # 每份 256 KB

# scene <名字> <秒> <上> <中> <下> <山> <形状>：640×360、每秒 30 张的一段画面，存成无损母片，后面都从它缩放
scene() {
  [[ -n $FF ]] || return 0
  local out="$W/$1.mkv" secs=$2 c0=$3 c1=$4 c2=$5 hill=$6 kind=$7 shape
  case $kind in
    sun)   shape="if(lt(hypot(X-(60+T*22),(Y-(66-T*6))),20),255,p(X,Y))" ;;
    beam)  shape="if(lt(abs((Y-60)-(X-70)*tan(sin(T*0.9)*0.5)),(X-70)*0.09)*gt(X,70),min(255,p(X,Y)+70),if(lt(abs(X-70),5)*gt(Y,60),230,p(X,Y)))" ;;
    rain)  shape="if(lt(mod(X*3+Y+T*420+floor(X/7)*53,61),5)*lt(mod(X,7),1),min(255,p(X,Y)+90),p(X,Y))" ;;
    stars) shape="if(lt(mod(X*37+Y*91+floor(X*Y/19),397),1.2+sin(T*3+X)),245,if(lt(hypot(X-230,Y-52),26),235,p(X,Y)))" ;;
    box)   shape="if(lt(abs(X-(110+40*sin(T*1.6))),26)*lt(abs(Y-(96+10*sin(T*4))),22),240,p(X,Y))" ;;
  esac
  local r=$(( 16#${hill:0:2} )) g=$(( 16#${hill:2:2} )) b=$(( 16#${hill:4:2} ))
  local land="gt(Y,132+9*sin(X/27+T*0.5)+5*sin(X/11))"
  "$FF" -v error -y -f lavfi -i "gradients=s=320x180:r=30:d=${secs}:nb_colors=3:c0=0x${c0}:c1=0x${c1}:c2=0x${c2}:x0=160:y0=0:x1=160:y1=180:speed=0.00001" \
    -vf "format=gbrp,geq=r='if($land,$r,${shape//p(X,Y)/r(X,Y)})':g='if($land,$g,${shape//p(X,Y)/g(X,Y)})':b='if($land,$b,${shape//p(X,Y)/b(X,Y)})',scale=640:360:flags=bicubic,noise=alls=5:allf=t" \
    -c:v libx264rgb -qp 0 -preset ultrafast "$out"
}
# film <天> <文件> <画面> <宽x高> <质量> [从第几秒 截多长]；高比宽大就从中间裁一条竖的
film() {
  mkdir -p "${2:h}"
  if [[ -n $FF ]]; then
    local cut=(); [[ $# -ge 7 ]] && cut=(-ss $6 -t $7)
    local w=${4%x*} h=${4#*x} crop=""
    (( h > w )) && crop="crop=ih*$w/$h:ih,"
    "$FF" -v error -y $cut -i "$W/$3.mkv" -vf "${crop}scale=${4/x/:}:flags=bicubic,setsar=1" -c:v libx264 -crf $5 -preset veryfast -pix_fmt yuv420p -movflags +faststart "$2"
  else
    dd if=/dev/urandom of="$2" bs=256k count=8 status=none
  fi
  stamp $1 "$2"
}
# frames <天> <文件夹> <画面> <前缀> [从第几秒 截多长]
frames() {
  mkdir -p "$2"
  if [[ -n $FF ]]; then
    local cut=(); [[ $# -ge 6 ]] && cut=(-ss $5 -t $6)
    "$FF" -v error -y $cut -i "$W/$3.mkv" -start_number 0 "$2/$4%05d.png"
  else
    local i; for i in {0..119}; do dd if=/dev/urandom of="$2/$4${(l:5::0:)i}.png" bs=64k count=1 status=none; done
  fi
  stamp $1 "$2"
}
wav() {                                       # wav <天> <文件> <秒>
  mkdir -p "${2:h}"
  if [[ -n $FF ]]; then "$FF" -v error -y -f lavfi -i "anoisesrc=c=pink:a=0.2:d=${3}:r=48000" -ac 2 -c:a pcm_s24le "$2"
  else dd if=/dev/urandom of="$2" bs=256k count=6 status=none; fi
  stamp $1 "$2"
}
remotion() {                                  # 一个装好依赖的 Remotion 工程
  text 60 "$1/package.json" '{"name":"demo","private":true,"dependencies":{"remotion":"4.0.200","react":"19.0.0"}}'
  text 60 "$1/package-lock.json" '{"lockfileVersion":3}'
  text 60 "$1/remotion.config.ts" 'export {};'
  text 45 "$1/src/Root.tsx" 'export const Root = () => null;'
}

print "画面…"
scene boat 4 "10264a" "3f7ea6" "f6b26b" "0b1a2c" sun
scene storm 4 "0c1420" "2b3c52" "7a8a99" "070c14" rain
scene island 4 "08122e" "1f4a6b" "6fd0c0" "04101c" beam
scene moon 10 "05060f" "1c1c3e" "57407e" "0a0a18" stars
scene moonlong 11.6 "05060f" "1c1c3e" "57407e" "0a0a18" stars
scene clock 4 "2c1a10" "a85b2f" "ffd89a" "1d0f08" box
scene radio 4 "14060f" "5a1d3c" "e0705a" "0f040a" sun
scene kitchen 4 "0e1a12" "2f6b4a" "e8d98a" "08120c" box
scene library 4 "121826" "36506e" "b9c4c9" "0a0e18" rain
scene valley 4 "19324a" "6aa6a0" "f3d6a2" "12301f" sun

P="$H/Projects"
print "工程…"
# 一、纸船出海：最大的一个，分四期，输出集中在 out/<期>/
A="$P/纸船出海"
remotion "$A"
blob 40 "$A/public/bgm.mp3" 12
blob 40 "$A/node_modules/three/build/three.module.js" 40
blob 40 "$A/node_modules/@remotion/renderer/dist/index.js" 24
blob 21 "$A/node_modules/.cache/webpack/default-production/0.pack" 60
blob 21 "$A/node_modules/.cache/webpack/default-production/1.pack" 36
text 30 "$A/v1-启航/立项单.md" "第一期：纸船下水。"
film 18 "$A/v1-启航/成片/启航-终版-2K.mp4" boat 2560x1440 21
film 19 "$A/v1-启航/成片/启航-终版-手机版720p.mp4" boat 1280x720 18
film 24 "$A/v1-启航/成片/启航-小样-540p.mp4" boat 960x540 12
film 23 "$A/v1-启航/成片/启航-小样2-540p.mp4" boat 960x540 13
frames 20 "$A/out/v1/frames/S01" boat f_ 0 2
frames 20 "$A/out/v1/frames/S02" boat f_ 2 2
film 20 "$A/out/v1/raw-2k.mp4" boat 2560x1440 23
wav 20 "$A/out/v1/mix.wav" 4
text 20 "$A/out/v1/bundle/index.html" '<!doctype html><script>window.remotion_staticBase="/public"</script><script src="bundle.js"></script>'
blob 20 "$A/out/v1/bundle/bundle.js" 30
mkdir -p "$A/out/v1/bundle/public"; cp "$A/public/bgm.mp3" "$A/out/v1/bundle/public/bgm.mp3"; stamp 20 "$A/out/v1/bundle"
text 25 "$A/v2-台风眼/立项单.md" "第二期：风停了一会儿。"
film 16 "$A/v2-台风眼/成片/台风眼-终版.mp4" storm 1920x1080 20
film 17 "$A/v2-台风眼/成片/台风眼-v2.mp4" storm 1920x1080 22
film 21 "$A/v2-台风眼/成片/台风眼-预览.mp4" storm 960x540 16
film 22 "$A/v2-台风眼/成片/台风眼-v1.mp4" valley 1920x1080 21      # 一样长，画面是另一套设计：不能当旧版移走
cp "$A/v1-启航/成片/启航-终版-手机版720p.mp4" "$A/v2-台风眼/成片/上期回顾.mp4"; stamp 16 "$A/v2-台风眼/成片/上期回顾.mp4"  # 一模一样：一组版本分在两期里
text 26 "$A/进度.md" "- v1-启航 是母带，发过了也留着别删"   # 移走整一期、整个工程时要把这句话拿出来问
frames 17 "$A/out/v2/frames/S01" storm f_ 0 2
frames 17 "$A/out/v2/frames/S02" storm f_ 2 2
film 17 "$A/out/v2/raw.mp4" storm 1920x1080 23
text 20 "$A/v3-孤岛信号/立项单.md" "第三期：有人在打灯语。"
text 12 "$A/v3-孤岛信号/进度.md" "- out/v3/draft_v1 这一版的光先留着，别删"
frames 13 "$A/out/v3/draft/S01" island f_ 0 2
frames 14 "$A/out/v3/draft_v1/S01" island f_ 0 2.2
film 13 "$A/out/v3/draft-540.mp4" island 960x540 12
text 15 "$A/v4-回港/立项单.md" "第四期：还没开始。"

# 二、月球邮局：有没提交的改动；版本组里藏着一个长短不同的剪辑
B="$P/月球邮局"
remotion "$B"
text 30 "$B/立项单.md" "寄往月球的信。"
film 15 "$B/成片/月球邮局-终版.mp4" moon 1920x1080 19
film 22 "$B/成片/月球邮局-小样1.mp4" moon 960x540 12
film 21 "$B/成片/月球邮局-小样2.mp4" moon 960x540 14
film 20 "$B/成片/月球邮局-v2.mp4" moonlong 1920x1080 21          # 名字像旧版，其实长 1.6 秒，是另一个剪辑
film 27 "$B/成片/旧版/月球邮局-v1.mp4" moon 1280x720 16
frames 16 "$B/out/frames" moon frame- 0 4
blob 33 "$B/node_modules/react/index.js" 40
# 只搭出一个空仓库的骨架：不用运行 git，git status 也会说这些文件都没提交
mkdir -p "$B/.git/objects/info" "$B/.git/objects/pack" "$B/.git/refs/heads" "$B/.git/refs/tags"
print 'ref: refs/heads/main' > "$B/.git/HEAD"
print '[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false' > "$B/.git/config"
text 30 "$B/.gitignore" $'node_modules\nout\n成片\n原声'
wav 30 "$B/原声/采访-现场.wav" 2                  # 被忽略的素材：git 里没有它

# 三、会发芽的闹钟：今天还在做，全部先不勾
C="$P/会发芽的闹钟"
remotion "$C"
text 0 "$C/src/Scene.tsx" 'export const Scene = () => null;'
frames 9 "$C/out/frames" clock f_
film 8 "$C/out/闹钟-v1.mp4" clock 1920x1080 20
film 3 "$C/out/闹钟-v2.mp4" clock 1920x1080 21
blob 3 "$C/node_modules/.cache/webpack/0.pack" 30

# 四、字幕工具箱：别的工程按路径用到它，整个移走会被拦下
D="$P/字幕工具箱"
remotion "$D"
text 50 "$D/src/subtitle.ts" 'export const layout = 1;'
film 40 "$D/out/字幕演示.mp4" valley 1280x720 18

# 五、深夜电台：混音、分段、无声母版
E="$P/深夜电台"
remotion "$E"
text 40 "$E/立项单.md" "凌晨两点还亮着灯的频道。"
text 40 "$E/src/Episode.tsx" "import { layout } from '../../字幕工具箱/src/subtitle';"
film 30 "$E/成片/深夜电台-终版.mp4" radio 1920x1080 19
film 33 "$E/成片/深夜电台-v1.mp4" radio 1920x1080 21
film 31 "$E/out/raw.mp4" radio 1920x1080 22
film 31 "$E/out/parts/part0.mp4" radio 1920x1080 18 0 2
film 31 "$E/out/parts/part1.mp4" radio 1920x1080 18 2 2
wav 31 "$E/out/mix.wav" 4
wav 31 "$E/out/stem-music.wav" 4
text 35 "$E/audio_mix.py" 'pass'
text 32 "$E/进度.md" "- 片头那段雨声的画面直接用 纸船出海/out/v2/raw.mp4"

# 六、厨房星系：只有逐帧画面，还没有成品
F="$P/厨房星系"
text 28 "$F/render.mjs" '// render'
frames 25 "$F/out/frames" kitchen frame_

# 七、雨天图书馆：里面有剪辑软件的工程文件
G="$P/雨天图书馆"
remotion "$G"
blob 50 "$G/blend/书架.blend" 8
film 28 "$G/成片/雨天图书馆-终版.mp4" library 1920x1080 19
film 26 "$G/out/雨天图书馆-v3.mp4" library 1920x1080 20              # 比终版还新
frames 29 "$G/out/frames" library f_

# 八、九：放在「影片」里的两个
M="$H/Movies"
text 70 "$M/山谷来信/分镜表.md" "1. 山谷，清晨。"
film 60 "$M/山谷来信/成片/山谷来信-最终.mp4" valley 1920x1080 19
film 62 "$M/山谷来信/成片/山谷来信-草稿.mp4" valley 960x540 12
mkdir -p "$M/山谷来信/out"; cp "$M/山谷来信/成片/山谷来信-最终.mp4" "$M/山谷来信/out/山谷来信.mp4"; stamp 59 "$M/山谷来信/out"
mkdir -p "$H/Desktop"; cp -c "$M/山谷来信/成片/山谷来信-最终.mp4" "$H/Desktop/发给朋友的.mp4"   # 和工程里的共用磁盘空间：整个移走也腾不出这一份
text 90 "$M/会走路的灯塔/分镜表.md" "灯塔站起来。"
text 90 "$M/会走路的灯塔/render.mjs" '// render'
film 80 "$M/会走路的灯塔/out/会走路的灯塔.mp4" island 1920x1080 20
frames 81 "$M/会走路的灯塔/out/frames" island f_

# 十：竖屏的片子
V="$M/竖着的云"
text 50 "$V/分镜表.md" "云从楼缝里过。"
film 44 "$V/成片/竖着的云-终版.mp4" valley 1080x1920 19
film 48 "$V/成片/竖着的云-小样.mp4" valley 540x960 12
film 47 "$V/成片/竖着的云-v1.mp4" storm 1080x1920 21

mkdir -p "$H/Documents" "$H/Desktop" "$H/Library"
if (( BIG )); then
  print "长列表（$BIG 段）…"
  Z="$P/一百个小实验"
  remotion "$Z"
  film 19 "$W/lab.mp4" kitchen 1280x720 14
  mkdir -p "$W/lab"; for i in {0..71}; do cp -c "$F/out/frames/frame_${(l:5::0:)i}.png" "$W/lab/f_${(l:5::0:)i}.png"; done
  stamp 20 "$W/lab" "$W/lab.mp4"
  mkdir -p "$Z/out" "$Z/成片"
  # 每段一个自己的名字：只差编号的话，引擎会当成同一支片子的几个版本
  how=(发光 倒着走 会唱歌 半透明 忘了关 只有一半 怕水 爱迟到 折起来 慢半拍 没睡醒 在打盹 迷了路 装了弹簧 刚出炉 住在云里 会转弯 不说话 被风吹 藏起来)
  what=(路灯 金鱼 电梯 茶壶 积木 雨伞 齿轮 影子 邮筒 风筝 面包 台阶 磁带 沙漏 气球 船票)
  for i in {1..$BIG}; do
    n="${how[$(( (i - 1) % $#how + 1 ))]}的${what[$(( (i - 1) / $#how % $#what + 1 ))]}"
    (( i > $#how * $#what )) && n+="·第$(( (i - 1) / ($#how * $#what) + 1 ))轮"
    cp -cR "$W/lab" "$Z/out/$n"
    cp -c "$W/lab.mp4" "$Z/成片/$n-终版.mp4"; cp -c "$W/lab.mp4" "$Z/成片/$n-小样.mp4"
  done
  for i in {1..40}; do cp -c "$W/lab.mp4" "$Z/成片/片头-v$i.mp4"; done # 一支片子渲了四十版
  stamp 20 "$Z/out" "$Z/成片"
fi
rm -rf -- "$W"
(( DENIED )) && chmod 000 "$H/Documents"
print "假家目录已就绪：$H"
du -sh "$H" 2>/dev/null || true
