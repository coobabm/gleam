#!/bin/zsh
# 从 assets-src/sfx/ 的原始文件重新做出工具页的五个音效：glide_in、glide_out、sink、tick、deny。需要 ffmpeg。
#   ./scripts/make-tool-sounds.sh 输出目录
# 换素材或改参数后，再跑 swift scripts/measure-sfx-hits.swift 量打点，写回 Tools/Shared/SfxTiming.swift。
set -euo pipefail
ROOT="${0:A:h:h}"; D="$ROOT/assets-src/sfx"; OUT="${1:?用法：make-tool-sounds.sh 输出目录}"
command -v ffmpeg >/dev/null || { echo "缺少 ffmpeg：可以用 brew install ffmpeg 装上。" >&2; exit 1; }
mkdir -p "$OUT"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
F=(ffmpeg -v error -y); FMT=(-ar 44100 -ac 2 -c:a pcm_s16le)

# 调到指定的峰值（dBFS）
norm() {
  local mx="$(ffmpeg -v info -i "$TMP/$1.wav" -af volumedetect -f null - 2>&1 | awk '/max_volume/{print $5}')"
  $F -i "$TMP/$1.wav" -af "volume=$(printf '%.2f' $(( $2 - mx )))dB" $FMT "$OUT/$1.wav"
}

# glide_in：从第 39 毫秒开始截，最响处落在 30 毫秒以内；去掉低频，听起来更轻
$F -i "$D/fs_59988_SWOSH-01-44-1kHz.mp3" -af \
  "atrim=0.039:0.34,asetpts=N/SR/TB,highpass=f=260,afade=t=in:d=0.006,afade=t=out:st=0.17:d=0.13" $FMT "$TMP/glide_in.wav"
norm glide_in -5

# glide_out：同一个素材降约四个半音、去掉高频，听起来是“回去”
$F -i "$D/fs_59988_SWOSH-01-44-1kHz.mp3" -af \
  "atrim=0.037:0.34,asetpts=N/SR/TB,asetrate=44100*0.79,aresample=44100,lowpass=f=2200,afade=t=in:d=0.006,afade=t=out:st=0.2:d=0.17" \
  $FMT "$TMP/glide_out.wav"
norm glide_out -6

# sink：降调的水滴，叠一点降调的玻璃余韵
$F -i "$D/fs_273870_water-drop-1-aif.mp3" -i "$D/fs_262958_Glass-Tap-wav.mp3" -filter_complex \
  "[0:a]asetrate=44100*0.62,aresample=44100,lowpass=f=3500,atrim=0:0.62,asetpts=N/SR/TB[a];\
   [1:a]asetrate=44100*0.8,aresample=44100,highpass=f=900,volume=-15dB,adelay=18|18,atrim=0:0.62,asetpts=N/SR/TB[b];\
   [a][b]amix=inputs=2:normalize=0,afade=t=in:d=0.003,afade=t=out:st=0.42:d=0.2" $FMT "$TMP/sink.wav"
norm sink -4

# tick：只留“嗒”那一下前后 36 毫秒
$F -i "$D/fs_384187_Click-Tick-wav.mp3" -af \
  "atrim=0.066:0.102,asetpts=N/SR/TB,lowpass=f=7000,afade=t=in:d=0.001,afade=t=out:st=0.012:d=0.024" $FMT "$TMP/tick.wav"
norm tick -10

# deny：头两下敲门声挪近到相隔 75 毫秒，声音闷一点
$F -i "$D/fs_629987_Knocking-on-Wood-Door-1.mp3" -filter_complex \
  "[0:a]atrim=0.118:0.218,asetpts=N/SR/TB,afade=t=out:st=0.04:d=0.06[k1];\
   [0:a]atrim=0.328:0.428,asetpts=N/SR/TB,afade=t=out:st=0.04:d=0.06,volume=-3dB,adelay=75|75[k2];\
   [k1][k2]amix=inputs=2:normalize=0:duration=longest,lowpass=f=1100,afade=t=in:d=0.002" $FMT "$TMP/deny.wav"
norm deny -6
