#!/bin/zsh
# 收集静态链接进程序的 Rust 依赖的许可证全文，写成一个文件。build-app.sh 用它给 .app 附上许可证声明。
#   ./scripts/third-party-notices.sh 输出文件
# Rust 标准库的完整版权清单（工具链自带的 COPYRIGHT-library.html）也复制到输出文件旁边。
# 依赖和版本都现查（cargo tree），换了依赖不用手动改。双许可证的库按 MIT 使用。
set -euo pipefail
ROOT="${0:A:h:h}"
[[ -n "${1:-}" ]] || { echo "用法：third-party-notices.sh 输出文件" >&2; exit 1; }
OUT="${1:a}"
cd "$ROOT/core"

manifests=("${(@f)$(cargo metadata --format-version 1 --locked | grep -o '"manifest_path":"[^"]*"' | cut -d'"' -f4)}")
# no-proc-macro：过程宏只在编译时运行，不会进到程序里。
crates=("${(@f)$(cargo tree --locked -e normal,no-proc-macro --prefix none --no-dedupe -f '{p}|{l}' | sort -u)}")

# 好几个库的许可证文字一模一样，按内容归在一起，全文只写一遍。
typeset -A names files
for line in $crates; do
  pkg="${line%%|*}" license="${line##*|}"
  name="${pkg%% *}" version="${${pkg#* v}%% *}"
  [[ "$name" != gleam-core ]] || continue
  found=(${(M)manifests:#*/$name-$version/Cargo.toml})
  file="${found[1]:h}/LICENSE-MIT"
  if (( ! ${#found} )) || [[ ! -f "$file" ]]; then
    echo "找不到 $name $version 的 MIT 许可证文件（$license），要在 third-party-notices.sh 里单独处理。" >&2
    exit 1
  fi
  key="$(md5 -q "$file")"
  names[$key]+="$name $version（$license）"$'\n'
  files[$key]="$file"
done
(( ${#names} )) || { echo "没有查到任何依赖，cargo tree 的输出格式可能变了。" >&2; exit 1; }

# 标准库也链接在程序里，它的依赖的许可证同样要跟着程序走，不能只说“工具链里有”。
stdlib="$(rustc --print sysroot)/share/doc/rust/COPYRIGHT-library.html"
if [[ ! -s "$stdlib" ]]; then
  echo "找不到 Rust 标准库的版权清单：$stdlib" >&2
  echo "  rustup 装的工具链里都有；没有的话用 rustup 重装 core/rust-toolchain.toml 里写的版本。" >&2
  exit 1
fi
cp "$stdlib" "${OUT:h}/COPYRIGHT-library.html"

{
  echo "Gleam 静态链接了下面这些开源库，它们都按 MIT 许可证使用。"
  echo
  echo "Rust 标准库（The Rust Project Developers，MIT OR Apache-2.0）也静态链接在内。"
  echo "它和它的依赖的完整版权清单见同一个文件夹里的 COPYRIGHT-library.html。"
  for key in ${(ko)names}; do
    print -r -- $'\n'"================================================================"
    print -rn -- "$names[$key]"
    print -r -- "----------------------------------------------------------------"
    cat "$files[$key]"
  done
} > "$OUT"
