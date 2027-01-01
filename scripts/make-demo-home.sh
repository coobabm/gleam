#!/bin/zsh
# 造一个假家目录，用来演示和测试清理流程，不碰真实文件。
#   ./scripts/make-demo-home.sh /tmp/gleam-demo
#   GLEAM_BACKGROUND=0 GLEAM_HOME=/tmp/gleam-demo build/Gleam.app/Contents/MacOS/Gleam
#
# 选项：
#   --rows N       “应用缓存”里至少 N 行，量长列表用。先用这台 Mac 上装着的应用的 ID（名字和图标查得到），
#                  不够再用编的。装了哪些应用会显示在列表里，截图要公开时别用。
#   --temp-cache   附一份只能看的清单（.gleam-demo-items.json）：临时缓存、拖放副本，和几种界面不认识的分组、标记。
#                  引擎只在真实的家目录里扫临时缓存，拖放副本要放够一天，在这里都造不出真的；
#                  清理时引擎会拒绝它们，正好用来看“没能删除”的样子。
#   --tricky       再加几样最容易说错、删错的：互相克隆的两个缓存、~/Library/Caches 里的 AI 模型、混着模型的缓存、
#                  同名的模型和数据集、LM Studio 里克隆出来的一份。
#   --only-ollama  只有 Ollama 的模型（只能看），没有别的模型。
#
# 每次都会先清空目标目录，所以只认两种目录：空的（或还不存在的），和这个脚本以前造的（里面有标记文件）。
# 目录还必须在临时目录下面。别的目录一律不动，报错退出。
set -euo pipefail
USAGE="用法：make-demo-home.sh 目录 [--rows N] [--temp-cache] [--tricky] [--only-ollama]"
usage() { echo "$USAGE" >&2; exit 1; }
[[ -n "${1:-}" && "$1" != -* ]] || usage
TARGET="$1"; shift
ROWS=0 TEMP_CACHE=0 TRICKY=0 ONLY_OLLAMA=0
while (( $# )); do
  case "$1" in
    --rows) [[ "${2:-}" == <1-5000> ]] || usage; ROWS=$2; shift 2 ;;
    --temp-cache) TEMP_CACHE=1; shift ;;
    --tricky) TRICKY=1; shift ;;
    --only-ollama) ONLY_OLLAMA=1; shift ;;
    *) usage ;;
  esac
done

# 标记文件：说明这个目录是假家目录。应用也靠它认（见 app/Sources/Gleam/FakeHome.swift），改名要一起改。
MARKER=.gleam-fake-home

refuse() { echo "拒绝：$1" >&2; exit 1; }

# 解析掉符号链接和 ..，下面的检查和删除都用这个真实路径。
H="${TARGET:A}"

in_temp=0
for t in /private/tmp "${${TMPDIR:-/tmp}:A}"; do
  [[ "$H" == "$t"/?* ]] && in_temp=1
done
(( in_temp )) || refuse "$H 不在临时目录下面（/tmp 或 \$TMPDIR）。"

# 按 inode 比，不比路径：同一个目录可以有几种写法（大小写、/System/Volumes/Data 前缀）。
if [[ -e "$H" ]]; then
  [[ -d "$H" ]] || refuse "$H 不是文件夹。"
  id="$(stat -f %d:%i "$H")"
  p="${HOME:A}"
  while true; do
    [[ "$id" != "$(stat -f %d:%i "$p")" ]] || refuse "$H 是你的家目录或它的上级目录。"
    [[ "$p" != / ]] || break
    p="${p:h}"
  done
  if [[ ! -f "$H/$MARKER" && -n "$(ls -A "$H")" ]]; then
    refuse "$H 里已经有东西，而且不是这个脚本造的（没有 $MARKER）。换个目录，或者自己确认后删掉它。"
  fi
fi

# 先放标记再清空、造文件：中途被打断的话，下次还认得这是假家目录，可以重来。
mkdir -p "$H"
touch "$H/$MARKER"
find "$H" -mindepth 1 -maxdepth 1 ! -name "$MARKER" -exec rm -rf {} +

blob() { mkdir -p "${1:h}"; dd if=/dev/urandom of="$1" bs=1m count="$2" status=none; }
blob "$H/Library/Caches/com.google.Chrome/Default/Cache/data_0" 64
blob "$H/Library/Caches/com.google.Chrome/Default/Code Cache/js" 24
blob "$H/Library/Caches/com.spotify.client/Data/storage" 48
blob "$H/Library/Caches/com.tinyspeck.slackmacgap/Cache.db" 18
blob "$H/Library/Caches/org.mozilla.firefox/cache2/entries" 22
blob "$H/Library/Logs/DiagnosticReports/crash.ips" 3
blob "$H/Library/Logs/Homebrew/install.log" 2
blob "$H/Library/Developer/Xcode/DerivedData/Weather-bxkcmquzgvnafr/Build/obj" 72
blob "$H/Library/Developer/Xcode/DerivedData/Notes-dhqxmzvaoqewpc/Index.noindex/db" 36
blob "$H/Library/Developer/Xcode/iOS DeviceSupport/18.2 (22C152)/Symbols/dyld" 40
blob "$H/.npm/_cacache/content-v2/sha512/blob" 30
blob "$H/Library/Caches/Homebrew/downloads/node.bottle.tar.gz" 26
blob "$H/Library/Caches/pip/http/cache" 12
blob "$H/.cargo/registry/cache/index.crates.io/serde.crate" 16
blob "$H/.Trash/旧的安装包.dmg" 20
blob "$H/.Trash/截屏 2026-12-01.png" 4
for i in {1..40}; do blob "$H/Library/Caches/com.google.Chrome/Default/Cache/f_$i" 1; done

# 和别的文件共用空间的内容（APFS 克隆）：占用照算，删掉腾不出那么多。
# 不是 APFS 时 cp -c 会失败，退回普通拷贝，只是看不到“实际约腾出”。
clone() { mkdir -p "${2:h}"; cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"; }
blob "$H/Projects/weather/.venv/lib/torch.dylib" 34
clone "$H/Projects/weather/.venv/lib/torch.dylib" "$H/.cache/uv/archive-v0/torch/torch.dylib"
blob "$H/.cache/uv/wheels-v5/numpy.whl" 6
blob "$H/Movies/婚礼粗剪.mov" 28
clone "$H/Movies/婚礼粗剪.mov" "$H/Library/Caches/com.blackmagic-design.DaVinciResolve/proxy.mov"

# AI 模型。布局照 Hugging Face 的缓存：snapshots 链到模型自己的 blobs，几个模型共用的内容在 hub/blobs。
HUB="$H/.cache/huggingface/hub"
sha() { print -n -- "$1" | shasum -a 256 | cut -c1-64; }
hf_link() {  # 仓库 文件名 ../../blobs 里的名字
  mkdir -p "$HUB/$1/snapshots/rev1" "$HUB/$1/refs"
  print -n rev1 > "$HUB/$1/refs/main"
  ln -s "../../blobs/$3" "$HUB/$1/snapshots/rev1/$2"
}
hf_own() {  # 仓库 文件名 MB：内容放在模型自己的 blobs 里
  local h="$(sha "$1$2")"
  blob "$HUB/$1/blobs/$h" $3
  hf_link "$1" "$2" "$h"
}
hf_shared() {  # 仓库 文件名 内容 MB：内容放在 hub/blobs，模型里只有链接
  local h="$(sha "$3")" e="$(sha "$1$2")"
  local store="$HUB/blobs/${h[1,2]}/$h"
  [[ -f "$store" ]] || blob "$store" $4
  mkdir -p "$HUB/$1/blobs"
  ln -s "../../blobs/${h[1,2]}/$h" "$HUB/$1/blobs/$e"
  hf_link "$1" "$2" "$e"
}
hf_own models--Qwen--Qwen3-8B model.safetensors 60
hf_own models--openai--whisper-large-v3 model.safetensors 24
hf_own models--black-forest-labs--FLUX.1-dev transformer.safetensors 42
hf_shared models--black-forest-labs--FLUX.1-dev text_encoder.safetensors t5-xxl 18
hf_shared models--stabilityai--stable-diffusion-3.5-large text_encoder.safetensors t5-xxl 18
hf_own models--stabilityai--stable-diffusion-3.5-large transformer.safetensors 36
hf_own datasets--mozilla-foundation--common_voice_17_0 zh-CN.tar 10
blob "$H/.lmstudio/models/lmstudio-community/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf" 26
blob "$H/.cache/torch/hub/checkpoints/resnet50-0676ba61.pth" 8
OLLAMA="$H/.ollama/models"
layer="$(sha llama3.2-3b)"
blob "$OLLAMA/blobs/sha256-$layer" 20
mkdir -p "$OLLAMA/manifests/registry.ollama.ai/library/llama3.2"
print -- "{\"layers\":[{\"digest\":\"sha256:$layer\"}]}" > "$OLLAMA/manifests/registry.ollama.ai/library/llama3.2/3b"
# 改动时间各不相同，列表里才看得出哪个很久没用了。
touch -t 202605101200 "$HUB"/models--Qwen--Qwen3-8B/{,blobs,snapshots,refs}
touch -t 202609031200 "$HUB"/models--openai--whisper-large-v3/{,blobs,snapshots,refs}
touch -t 202511201200 "$HUB"/models--stabilityai--stable-diffusion-3.5-large/{,blobs,snapshots,refs}

if (( TRICKY )); then
  C="$H/Library/Caches"
  # 两份缓存只和对方共用：单删哪个都腾不出，一起删腾得出 40 MB。
  blob "$C/com.clone.one/data" 40
  clone "$C/com.clone.one/data" "$C/com.clone.two/data"
  # 放在系统缓存目录里的模型。
  blob "$C/llama.cpp/ggml-org_gemma-3-4b-it-GGUF_gemma-3-4b-it-Q4_K_M.gguf" 45
  blob "$C/datalab/models/text_recognition/2025_09_23/model.safetensors" 31
  blob "$C/huggingface/hub/models--Qwen--Qwen3-4B/blobs/$(sha q4)" 12
  print -n hf_demo > "$C/huggingface/token"
  # 不认识的应用，缓存里混着一个模型。
  blob "$C/com.example.localchat/models/phi-4-mini-Q4.gguf" 9
  blob "$C/com.example.localchat/http.db" 3
  # 名字都叫 Qwen/Qwen3-8B 的三样东西，LM Studio 那份是克隆。
  hf_own datasets--Qwen--Qwen3-8B zh.parquet 5
  clone "$HUB/models--Qwen--Qwen3-8B/snapshots/rev1/model.safetensors" "$H/.lmstudio/models/Qwen/Qwen3-8B/model.safetensors"
fi
if (( ONLY_OLLAMA )); then
  rm -rf "$H/.cache/huggingface" "$H/.cache/torch" "$H/.lmstudio"
  layer="$(sha qwen3-latest)"
  blob "$OLLAMA/blobs/sha256-$layer" 31
  mkdir -p "$OLLAMA/manifests/registry.ollama.ai/library/qwen3"
  print -- "{\"layers\":[{\"digest\":\"sha256:$layer\"}]}" > "$OLLAMA/manifests/registry.ollama.ai/library/qwen3/latest"
fi

if (( ROWS )); then
  ids=()
  for plist in /Applications/*.app/Contents/Info.plist(N) /Applications/*/*.app/Contents/Info.plist(N); do
    id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist" 2>/dev/null)" || continue
    [[ "$id" == com.apple.* || "$id" == */* || "$id" != *.* ]] || ids+=("$id")
  done
  ids=(${(u)ids})
  have=("$H/Library/Caches"/*(N/))
  n=${#have}
  for id in $ids; do
    (( n < ROWS )) || break
    [[ ! -e "$H/Library/Caches/$id" ]] || continue
    mkdir -p "$H/Library/Caches/$id"
    head -c $(( (RANDOM % 90 + 1) * 4096 )) /dev/urandom > "$H/Library/Caches/$id/Cache.db"
    (( n += 1 ))
  done
  for (( i = 1; n < ROWS; i++, n++ )); do
    d="$H/Library/Caches/com.example.app-${(l:4::0:)i}"
    mkdir -p "$d"
    head -c $(( (RANDOM % 90 + 1) * 4096 )) /dev/urandom > "$d/Cache.db"
  done
fi

if (( TEMP_CACHE )); then
  # 放在规则管不到的文件夹里：引擎一定会拒绝删除。
  T="$H/临时缓存示例"
  mkdir -p "$T"
  row() {  # 分组 名字 字节 实际可释放 勾选 其余字段
    mkdir -p "$T/$2"
    print -- "{\"path\":\"$T/$2\",\"name\":\"$2\",\"group\":\"$1\",\"bytes\":$3,\"reclaimable\":$4,\"files\":1,\"selected\":$5${6:+,$6}}"
  }
  shader='"note":"shader_cache","reason":"删后应用第一次打开会重新编译着色器，短暂变慢"'
  week=$(( $(date +%s) - 9 * 86400 ))
  rows=(
    "$(row temp_cache com.apple.metal 2187517952 2187517952 false "$shader")"
    "$(row temp_cache clang 1266044928 1266044928 true)"
    "$(row drag_copy com.apple.SwiftUI.Drag-5923FA0F-155C-47C6-944B-F15CAE1215A7 822611968 0 true "\"modified\":$week")"
    "$(row temp_cache com.google.Chrome.helper 702226432 702226432 false '"note":"running","reason":"“Google Chrome Helper”正在使用"')"
    "$(row temp_cache com.unity3d.UnityEditor5.x 219058176 219058176 true)"
    "$(row temp_cache com.apple.metalfe 51535872 51535872 false "$shader")"
    "$(row temp_cache com.microsoft.VSCode.helper.GPU 21467136 21467136 true)"
    "$(row temp_cache org.jcef.jcef.helper.gpu 16965632 16965632 true)"
    "$(row future_group 以后新增的一类 48000000 48000000 false '"note":"brand_new","reason":"引擎以后可能会给出界面还不认识的分组和标记"')"
    "$(row temp_cache com.example.locked 9043968 9043968 false '"view_only":true,"reason":"这一项只能看，由别的程序管理"')"
  )
  print -- "{\"user_caches\":[${(j:,:)rows}]}" > "$H/.gleam-demo-items.json"
fi
echo "假家目录已就绪：$H"
du -sh "$H"
