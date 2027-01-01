# 音效来源

所有音效都来自 [Freesound](https://freesound.org)，许可证均为 **CC0**（公有领域，不需要署名，也可以商用）。原始文件在 `assets-src/sfx/`，文件名里的数字就是 Freesound 的 ID。

| 文件 | Freesound 原名 | ID | 下载量 / 评分 | 起点 / 时长（秒） | 增益（dB） |
|---|---|---|---|---|---|
| `scan_start.wav` | Blip Wave | [452998](https://freesound.org/s/452998/) | 2,094 / ★4.8（29 票） | 0.005 / 0.545 | −3.5 |
| `found.wav` | Mouth pop | [258269](https://freesound.org/s/258269/) | 4,459 / ★4.7（38 票） | 0 / 0.24 | +1.4 |
| `scan_done.wav` | Positive Blip Effect | [531512](https://freesound.org/s/531512/) | 5,493 / ★4.8（109 票） | 0 / 1.6 | +2.8 |
| `clean_start.wav` | Woosh | [683096](https://freesound.org/s/683096/) | 31,416 / ★4.6（514 票） | 0.17 / 1.33 | +7.4 |
| `fly.wav` | swoosh-1.mp3 | [585257](https://freesound.org/s/585257/) | 17,768 / ★4.7（231 票） | 0.13 / 0.23 | +1.2 |
| `absorb.wav` | Plop! | [447910](https://freesound.org/s/447910/) | 11,944 / ★4.3（106 票） | 0 / 0.16 | −7.0 |
| `clean_done.wav` | success_bell | [511484](https://freesound.org/s/511484/) | 12,173 / ★4.9（155 票） | 0 / 1.9 | +16.6 |
| `sparkle.wav` | Gem Sparkle | [878614](https://freesound.org/s/878614/) | 1,087 / ★4.9（14 票） | 0 / 1.6 | +4.3 |
| `click.wav` | Soft UI Button Click | [528561](https://freesound.org/s/528561/) | 5,127 / ★4.8（84 票） | 0 / 0.09 | +3.0 |

下载量和评分是 2026-12-22 选用时的数据。

上表的每个 WAV 都是用下面这条命令从原始文件做出来的：截取一段、调音量、末尾 0.06 秒淡出，转成 44.1 kHz 16 位。`click` 的原始文件是单声道，做完再用 `-ac 2` 转成双声道。

```bash
ffmpeg -i 原始文件.mp3 -ss 起点 -t 时长 \
  -af "volume=增益dB,afade=t=out:st=<时长减 0.06>:d=0.06" -ar 44100 -c:a pcm_s16le 输出.wav
```

工具页（空间星图、大件旧物等）的五个音效处理得多一些：截取、变调、滤波，`sink` 是两个素材叠起来的。步骤和参数都在 `scripts/make-tool-sounds.sh` 里，运行它能从原始文件重新做出一模一样的 WAV。

| 文件 | Freesound 原名 | ID | 下载量 / 评分 |
|---|---|---|---|
| `glide_in.wav` | SWOSH-01 44.1kHz | [59988](https://freesound.org/s/59988/) | 12,834 / ★4.5（147 票） |
| `glide_out.wav` | SWOSH-01 44.1kHz（降调、变暗） | [59988](https://freesound.org/s/59988/) | 12,834 / ★4.5（147 票） |
| `sink.wav` | water drop 1.aif（降调） | [273870](https://freesound.org/s/273870/) | 8,281 / ★4.5（67 票） |
| └ 余韵 | Glass Tap.wav | [262958](https://freesound.org/s/262958/) | 2,867 / ★4.8（26 票） |
| `tick.wav` | Click Tick.wav | [384187](https://freesound.org/s/384187/) | 3,642 / ★4.6（45 票） |
| `deny.wav` | Knocking on Wood Door (1) | [629987](https://freesound.org/s/629987/) | 9,968 / ★4.7（145 票） |

`assets-src/sfx/` 里还有两个试过但没有用上的候选，同样是 CC0，不会打包进应用：

| Freesound 原名 | ID | 下载量 / 评分 |
|---|---|---|
| Powerup/success.wav | [242501](https://freesound.org/s/242501/) | 24,381 / ★4.8（199 票） |
| Soft Short App Melody | [619837](https://freesound.org/s/619837/) | 1,086 / ★4.9（22 票） |

# Rust 依赖

引擎静态链接了下面这些库。双许可证的都按 MIT 使用。

| 库 | 许可证 | 用途 |
|---|---|---|
| rayon、rayon-core | MIT OR Apache-2.0 | 并行扫描和删除 |
| crossbeam-deque、crossbeam-epoch、crossbeam-utils、either | MIT OR Apache-2.0 | rayon 的依赖 |
| serde、serde_core、serde_json | MIT OR Apache-2.0 | 和界面之间的 JSON |
| itoa、zmij、memchr | MIT OR Apache-2.0、MIT、Unlicense OR MIT | serde_json 的依赖 |
| libc | MIT OR Apache-2.0 | 系统调用 |

Rust 标准库（MIT OR Apache-2.0）也静态链接在内。

打包时 `scripts/third-party-notices.sh` 会按实际用到的版本收集这些库的许可证全文，放进 `Gleam.app/Contents/Resources/THIRD_PARTY_NOTICES.txt`。Rust 标准库和它的依赖的完整版权清单（工具链自带的 `COPYRIGHT-library.html`）放在同一个文件夹里。

# 思路参考

下面这些 MIT 许可证的项目只参考了做法，代码是 Gleam 自己写的：

- dua-cli（Sebastian Thiel 等）：`getattrlistbulk` 的解析，和读不了时的回退顺序。
- fclones、czkawka_core：重复文件按「大小 → 身份 → 头尾 → 全文」分步比对。
