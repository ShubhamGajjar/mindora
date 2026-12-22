# Third-party notices

Mindora is licensed under the GNU General Public License, version 3 or (at your option) any later version. See [LICENSE](LICENSE).

It is built with the third-party components below. Each keeps its own licence. The licence of every bundled or linked component is compatible with GPL-3.0-or-later (see [Licence compatibility](#licence-compatibility)). AI models are not part of Mindora (see [AI models](#ai-models-not-in-this-repository)).

## Built into Mindora.app

| Component | Version | Copyright | Licence |
|---|---|---|---|
| [FluidAudio](https://github.com/FluidInference/FluidAudio), with its `Diarizer` trait only (no TTS, no NeMo text normalisation) | 0.18.7 | FluidInference | Apache-2.0 |
| fastcluster, inside FluidAudio (speaker clustering) | as bundled | © 2011 Daniel Müllner; changes from 1.1.24 © Google Inc. | BSD-2-Clause |
| VBx clustering, inside FluidAudio (speaker diarization) | as bundled | its authors | Apache-2.0 |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | 7.x (7.12.1 resolved) | Copyright (C) 2015-2025 Gwendal Roué | MIT |
| [swift-log](https://github.com/apple/swift-log) | 1.x (1.18.0 resolved) | Copyright 2018, 2019 The SwiftLog Project | Apache-2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle), the app's updater; linked by the app only | 2.x (2.11.0 resolved) | Copyright (c) 2006-2013 Andy Matuschak and others (see below) | MIT, plus BSD-2-Clause, MIT and Zlib parts |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) with ggml, the official release `llama.xcframework`; inside the engine helper only (`MindoraEngineService.xpc/Contents/Frameworks/llama.framework`), for autocomplete | b13368 (tag v1.2.0) | Copyright (c) 2023-2026 The ggml authors | MIT |
| [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter), built from `Vendor/mediaremote-adapter` and bundled as `Contents/Resources/MediaRemoteAdapter/` (the framework, its script and LICENSE), for now playing in the notch | v0.9.1 | Copyright (c) 2025, Jonas van den Berg and contributors | BSD-3-Clause (full text below) |
| [Bricolage Grotesque](https://github.com/ateliertriay/bricolage) Bold, the About window's wordmark only (`Sources/MindoraUI/Resources/Fonts/`, with its licence as `BricolageGrotesque-OFL.txt`) | static TTF from the designer's repository | Copyright 2022 The Bricolage Grotesque Project Authors | SIL Open Font License 1.1 |

Apple's system frameworks are not listed: they come with macOS.

### Sparkle

Sparkle's licence names these copyright holders: Andy Matuschak (2006-2013), Elgato Systems GmbH (2009-2013), Kornel Lesiński (2011-2014), Mayur Pawashe (2015-2017), C.W. Betts (2014), Petroules Corporation (2014) and Big Nerd Ranch (2014). It is MIT. Sparkle also includes:

- bsdiff and bspatch from bsdiff 4.3, Copyright 2003-2005 Colin Percival (BSD-2-Clause);
- sais-lite, Copyright (c) 2008-2010 Yuta Mori (MIT);
- a portable Ed25519 implementation, Copyright (c) 2015 Orson Peters (Zlib);
- `SUSignatureVerifier.m`, Copyright (c) 2011 Mark Hamlin (BSD-2-Clause).

Sparkle's full `LICENSE` file, with all of these texts, must ship with any build that includes Sparkle.

### swift-log NOTICE

swift-log is Apache-2.0 and has a NOTICE file. Builds that include it must carry that NOTICE. Its first line is: "Copyright 2018, 2019 The SwiftLog Project".

## The `mindora` terminal UI (tui/)

The terminal UI is a separate program, built from `tui/` with Cargo and installed by `make install-tui`. It is not inside Mindora.app. Its direct dependencies:

| Crate | Version | Copyright | Licence |
|---|---|---|---|
| [ratatui](https://github.com/ratatui/ratatui) (with ratatui-core, ratatui-widgets, ratatui-crossterm, ratatui-termwiz, ratatui-termina, ratatui-macros) | 0.30.2 | Copyright (c) 2016-2022 Florian Dehau; Copyright (c) 2023-2025 The Ratatui Developers | MIT |
| [crossterm](https://github.com/crossterm-rs/crossterm), through ratatui | 0.29.0 | Copyright (c) 2019 Timon | MIT |
| [ratatui-image](https://github.com/ratatui/ratatui-image) | 12.0.0 | Copyright (c) 2023 Benjamin Große; parts (c) 2022 Atanas Yankov and (c) 2022 wooster0 | MIT |
| [pulldown-cmark](https://github.com/raphlinus/pulldown-cmark) | 0.13.6 | Copyright 2015 Google Inc. | MIT |
| [image](https://github.com/image-rs/image) | 0.25.10 | The image-rs Developers | MIT OR Apache-2.0 |
| [serde_json](https://github.com/serde-rs/json) | 1.0.157 | Erick Tryzelaar and David Tolnay | MIT OR Apache-2.0 |
| [unicode-width](https://github.com/unicode-rs/unicode-width) | 0.2.3 | Copyright (c) 2015 The Rust Project Developers | MIT OR Apache-2.0 |
| [termwiz](https://github.com/wezterm/wezterm), through ratatui | 0.23.3 | Copyright (c) 2018 Wez Furlong | MIT |

All crates the terminal UI uses on macOS, from `cargo metadata` over `tui/Cargo.lock` (normal dependencies, including build-time macros), grouped by licence. Where a crate offers a choice ("OR"), Mindora uses it under a GPL-compatible option.

| Licence | Crates |
|---|---|
| Apache-2.0 OR MIT | aligned, allocator-api2, anyhow, arrayvec, as-slice, base64, bit-set, bit-vec, bit_field, bitflags, bitstream-io, block-buffer, bumpalo, by_address, cfg-if, cpufeatures, crc32fast, critical-section, crossbeam-deque, crossbeam-epoch, crossbeam-utils, crypto-common, csscolorparser, deranged, digest, document-features, either, equivalent, errno, euclid, fdeflate, fixedbitset, flate2, fnv, getopts, getrandom, gif, half, hashbrown, heck, hex, icy_sixel, ident_case, image, image-webp, indoc, itertools, itoa, kasuari, lazy_static, libc, line-clipping, litrs, lock_api, log, mac_address, memmem, minimal-lexical, no_std_io2, num-bigint, num-conv, num-derive, num-integer, num-rational, num-traits, num_threads, palette, palette_derive, palette_math, parking_lot, parking_lot_core, paste, pastey, pest, pest_derive, pest_generator, pest_meta, pest_stack_guard, png, portable-atomic, powerfmt, ppv-lite86, proc-macro2, profiling, profiling-procmacros, psm, qoi, quantette, quick-error, quote, rand, rand_chacha, rand_core, rand_xoshiro, rayon, rayon-core, ref-cast, ref-cast-impl, regex, regex-automata, regex-syntax, rustversion, scopeguard, serde, serde_core, serde_derive, serde_json, sha2, signal-hook, signal-hook-mio, signal-hook-registry, siphasher, smallvec, stable_deref_trait, stacker, static_assertions, syn, thiserror, thiserror-impl, time, time-core, typenum, ucd-trie, unicase, unicode-segmentation, unicode-truncate, unicode-width, utf8parse, uuid, wasm-bindgen, wasm-bindgen-macro, wasm-bindgen-macro-support, wasm-bindgen-shared, weezl |
| MIT | aligned-vec, arg_enum_proc_macro, av-scenechange, base64-simd, bitvec, castaway, color_quant, compact_str, convert_case, crossterm, darling, darling_core, darling_macro, deltae, derive_more, derive_more-impl, equator, equator-macro, fancy-regex, fax, filedescriptor, funty, generic-array, instability, lab, libm, loop9, lru, maybe-rayon, memoffset, mio, new_debug_unreachable, nix, nom, noop_proc_macro, ordered-float, outref, phf, phf_generator, phf_macros, phf_shared, pulldown-cmark, pulldown-cmark-escape, radium, ratatui, ratatui-core, ratatui-crossterm, ratatui-image, ratatui-macros, ratatui-termina, ratatui-termwiz, ratatui-widgets, rgb, simd-adler32, simd_helpers, strsim, strum, strum_macros, tap, termios, termwiz, tiff, vsimd, vtparse, wezterm-blob-leases, wezterm-color-types, wezterm-dynamic, wezterm-dynamic-derive, wezterm-input-types, wyz, y4m, zmij |
| Apache-2.0 OR MIT OR Zlib | bytemuck, bytemuck_derive, miniz_oxide, wide, zune-core, zune-inflate, zune-jpeg |
| BSD-3-Clause | avif-serialize, exr, lebe, ravif |
| BSD-2-Clause | av1-grain, rav1e, v_frame |
| MIT OR Unlicense | aho-corasick, byteorder-lite, memchr |
| Apache-2.0 OR BSD-2-Clause OR MIT | zerocopy, zerocopy-derive |
| Apache-2.0 OR BSD-3-Clause | moxcms, pxfm |
| Zlib | foldhash, zlib-rs |
| (MIT OR Apache-2.0) AND Unicode-3.0 | unicode-ident |
| (MIT OR Apache-2.0) AND Unicode-DFS-2016 | finl_unicode |
| 0BSD OR Apache-2.0 OR MIT | adler2 |
| Apache-2.0 | approx |
| Apache-2.0 OR Apache-2.0 WITH LLVM-exception OR MIT | rustix |
| Apache-2.0 OR BSL-1.0 | ryu |
| Apache-2.0 OR CC0-1.0 | imgref |
| Apache-2.0 OR GPL-2.0-only | self_cell |
| MIT AND Unicode-DFS-2016 | wezterm-bidi |
| MIT OR MPL-2.0 | termina |
| WTFPL | terminfo |

To list them again after a dependency change, run `cargo metadata --format-version 1 --filter-platform aarch64-apple-darwin` in `tui/`. A binary release of the terminal UI must include the licence texts of these crates (a tool such as `cargo about` or `cargo license` can collect them).

## Adapted code

| Source | What | Licence |
|---|---|---|
| [Yogurt](https://github.com/FrigadeHQ/yogurt), Copyright (c) Frigade Inc. | Reading Teams' accessibility tree for participants and who's speaking (`Sources/MindoraCore/Meetings/TeamsReader.swift`, `Sources/MindoraPlatform/Calls/TeamsCallReader.swift`) | MIT |

The MIT licence (Yogurt, and the MIT components above):

> Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## mediaremote-adapter licence

The vendored copy in `Vendor/mediaremote-adapter` keeps this licence in its `LICENSE` file, and the app bundles that file with the framework.

```
BSD 3-Clause License

Copyright (c) 2025, Jonas van den Berg and contributors

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## AI models: not in this repository

No AI model is in this repository or inside Mindora.app. Models are downloaded at runtime, when a feature first needs them, or used where another app already keeps them (for example Ollama or LM Studio). Each model is under its own licence and terms, which you accept with its provider. That includes Gemma, Qwen, Llama, NVIDIA Nemotron and Parakeet, Silero VAD, pyannote and WeSpeaker, LocalVQE and others. Some of these terms restrict how a model may be used. They apply to the model, not to Mindora's code.

The models Mindora downloads on first use go to `~/Library/Application Support/Mindora/models/`:

| Model | Source | Licence |
|---|---|---|
| NVIDIA Parakeet TDT 0.6B v2 (English), converted to Core ML by FluidInference | huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml | CC-BY-4.0 |
| Silero VAD v6.2.1, converted to Core ML by FluidInference | huggingface.co/FluidInference/silero-vad-coreml | MIT |
| NVIDIA Parakeet Unified 0.6B (English, streaming), Core ML | huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml | CC-BY-4.0 |
| NVIDIA Parakeet CTC 110M (custom-word boosting), Core ML | huggingface.co/FluidInference/parakeet-ctc-110m-coreml | CC-BY-4.0 |
| NVIDIA Nemotron 3.5 ASR Streaming Multilingual 0.6B (Hindi, Gujarati, Automatic), Core ML; only when chosen | huggingface.co/FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML | OpenMDW-1.1 (see the model card) |
| Speaker diarization (pyannote community-1 segmentation, WeSpeaker embeddings, PLDA), Core ML | huggingface.co/FluidInference/speaker-diarization-coreml | scoped CC-BY-4.0 (see the model card) |
| LocalVQE v1.3 (echo cancellation, noise suppression), Core ML by FluidInference; weights from LocalAI-io/LocalVQE, derived from DeepVQE | huggingface.co/FluidInference/localvqe-coreml | Apache-2.0 |

Autocomplete and chat models (for example Qwen, Gemma or Llama in GGUF form, or a model served by Ollama) are picked or downloaded on your Mac. Check each model card for its licence before you use or share it.

## Licence compatibility

Mindora is GPL-3.0-or-later. Every component above is under a licence the GPL-3.0 accepts:

- MIT, BSD-2-Clause, BSD-3-Clause, Zlib, 0BSD, Unicode-3.0, Unicode-DFS-2016, CC0-1.0, Unlicense and WTFPL are permissive and compatible.
- Apache-2.0 is compatible with GPL-3.0 (not with GPL-2.0-only, which Mindora does not use).
- Crates with a choice (MIT OR MPL-2.0, Apache-2.0 OR GPL-2.0-only, Apache-2.0 OR BSL-1.0 and so on) are used under their MIT or Apache-2.0 option.
- The SIL Open Font License 1.1 is not GPL-compatible for merged code, but the font is a separate file loaded at runtime with its own licence file beside it. That is aggregation, which both licences allow. Keep the font as its own file; do not convert it into source code.
- rav1e (through the `image` crate) is BSD-2-Clause and also ships the Alliance for Open Media patent licence. That patent licence does not restrict copying the code.
- FluidAudio's optional TTS resources (some under GPL-3.0-or-later and CC-BY-SA-4.0) and its NeMo text-normalisation library are left out by the `Diarizer`-only trait. A Release build was checked: neither is in Mindora.app.
- The AI models are not distributed with Mindora, so their licences do not combine with Mindora's code.

Nothing here is GPL-incompatible.

## When you distribute a build

A DMG or any other binary must include, alongside Mindora's own LICENSE:

- the MIT, BSD and Zlib notices above, Sparkle's full LICENSE, swift-log's NOTICE, the Apache-2.0 text (FluidAudio, swift-log), llama.cpp's MIT notice, the mediaremote-adapter LICENSE (already bundled) and the font's OFL (already bundled);
- a way to get the exact source that built it, as the GPL requires: the tag in this repository, plus the pinned versions of the dependencies above (llama.cpp b13368, FluidAudio 0.18.7 and so on).
