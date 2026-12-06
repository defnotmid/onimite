# Third-party notices

onimite is proprietary software ([LICENSE](LICENSE)). Every third-party license it carries is a separate file in [LICENSES/](LICENSES); binary releases ship `LICENSE`, `LICENSES/` and this file.

## In the onimite binary

| Component | What it does | License file |
| --- | --- | --- |
| femtovg | vector renderer ported into onimite (used under its MIT option) | `LICENSES/femtovg-MIT.txt` |
| nanovg | femtovg's origin: the canvas API, paint and shader design inherited through it | `LICENSES/nanovg-Zlib.txt` |
| libwebp | WebP decoder is a restructured port of libwebp's decoder and copies its tables | `LICENSES/libwebp-BSD-3-Clause.txt` |
| libopus 1.6.1 | Opus decoder is a restructured port of it | `LICENSES/libopus-BSD-3-Clause.txt` |
| gen2brain/h265 | H.265 decoder began as a port of it | `LICENSES/gen2brain-h265-MIT.txt` |
| oxideav-h265 | cross-reference for the H.265 decoder and transforms | `LICENSES/oxideav-h265-MIT.txt` |
| Kvazaar | H.265 encoder follows it (CABAC, SAO decisions, context tables) | `LICENSES/Kvazaar-BSD-3-Clause.txt` |
| OpenH264 | CABAC tables in the H.264 decoder | `LICENSES/OpenH264-BSD-2-Clause.txt` |
| Apple ALAC | Apple Lossless decoder is a restructured port of Apple's reference decoder | `LICENSES/ALAC-Apache-2.0.txt` |
| Lua 5.4 | script runtime | `LICENSES/Lua-MIT.txt` |
| HarfBuzz 14.6 | text shaper follows its shapers, lookup application and fallbacks, and is generated in part from its tables | `LICENSES/HarfBuzz-MIT.txt` |
| Unicode Character Database 17.0.0 | character properties the text shaper reads, generated from its data files | `LICENSES/Unicode-3.0.txt` |
| Box2D 3.2 | rigid-body physics (`physics{}`) | `LICENSES/Box2D-MIT.txt` |
| Box3D | 3D rigid-body physics (`physics3d{}`) | `LICENSES/Box3D-MIT.txt` |
| three.js | 3D conventions and models: MeshStandardMaterial's shading, PCF shadows, equirectangular environment lighting, GLTFLoader's material and scene rules | `LICENSES/three.js-MIT.txt` |
| Pocket TTS (Kyutai, github.com/kyutai-labs/pocket-tts) | speech synthesis (`say()`) ports its text preparation and chunking, the generation loop's end-of-speech rule and the decoder fade-in | `LICENSES/pocket-tts-MIT.txt` |
| Odin core and vendor packages (Copyright 2016-2025 Ginger Bill) | the runtime and core library every Odin program links, and the vendor bindings above; `onimite update` unpacks a release with `core:archive`'s tar and zip readers, which bring ports of zlib-ng's deflate (zlib licence), libbzip2 (bzip2 licence) and the LZMA SDK's LZMA and PPMd (public domain), none of which asks for a notice in a binary | `LICENSES/Odin-Zlib.txt` |
| Noto Color Emoji (COLRv1 build, Copyright 2022 Google Inc.) | the embedded emoji fallback font | `LICENSES/OFL-1.1.txt` |
| Bitstream Vera Sans (Copyright 2003 Bitstream, Inc.) | the preview window's embedded interface font | `LICENSES/Bitstream-Vera.txt` |
| DM Sans (Copyright 2014 The DM Sans Project Authors), Instrument Serif (Copyright 2022 The Instrument Serif Project Authors), Bebas Neue (Copyright 2019 The Bebas Neue Project Authors), JetBrains Mono (Copyright 2020 The JetBrains Mono Project Authors) | the built-in fonts (DM Sans and JetBrains Mono are static instances of the Google Fonts variable fonts) | `LICENSES/OFL-1.1.txt` |

## Downloaded at run time (`say()`)

The first `say()` that needs synthesis downloads these into ottis's data
directory (`$OTTIS_DATA`, else `ottis/` in the user data folder; about 981 MB), each
pinned by SHA-256. None of it is in this repository or the binary.

| What | From | License |
| --- | --- | --- |
| ONNX Runtime 1.30.0 (CPU), loaded with dlopen | Microsoft's NuGet package Microsoft.ML.OnnxRuntime 1.30.0 (nuget.org) | MIT; its `LICENSE` and `ThirdPartyNotices.txt` are extracted next to the library |
| Pocket TTS `english_2026-04` weights | Kyutai, huggingface.co/kyutai/pocket-tts | CC-BY-4.0 |
| ONNX export of those weights | huggingface.co/KevinAHM/pocket-tts-onnx | CC-BY-4.0 |
| Precomputed voices | huggingface.co/kyutai/pocket-tts-without-voice-cloning | CC-BY-4.0; each voice's source recording carries its own license (huggingface.co/kyutai/tts-voices): `cosette` (Expresso) and `jean` (EARS) are non-commercial, and onimite warns about them (`tts_noncommercial`) |
| wav2vec2-base-960h (the word aligner) | Facebook AI, ONNX export by huggingface.co/onnx-community | Apache-2.0 |

Audio made with `say()` must be credited: *Pocket TTS by Kyutai
(CC-BY-4.0)*. Kyutai's acceptable-use terms for Pocket TTS prohibit, among
other things, voice impersonation or cloning without explicit and lawful
consent, and presenting generated audio as genuine recordings of real people
or events.

## Downloaded at run time (`song{}` Samplers)

A song whose parts play a `Sampler` downloads the zones its notes reach,
the first time, into `$ODAWG_DATA`, else `odawg/` in the user data folder, each
file pinned by commit and SHA-256. None of it is in this repository or the
binary. Every source is CC0 1.0:

| Sample set | From |
| --- | --- |
| Versilian Community Sample Library (VCSL), Versilian Studios LLC | github.com/sgossner/VCSL |
| VS Chamber Orchestra 2: Community Edition, Versilian Studios LLC | github.com/sgossner/VSCO-2-CE |
| Osiris Piano, Versilian Studios and Karoryfer Samples | github.com/sfzinstruments/Osiris_Piano |
| Growlybass, Karoryfer Samples | github.com/sfzinstruments/karoryfer.growlybass |
| Virtuosity Drums, Versilian Studios and Karoryfer Samples | github.com/sfzinstruments/virtuosity_drums |

## Ported from

- fframes (https://github.com/dmtrKovalenko/fframes): onimite ports its
  design, command line and its Shadertoy-to-SkSL rewrite.
  `LICENSES/fframes-MIT.txt`.
- Reimplemented, not copied: torchaudio's CTC forced alignment
  (BSD-2-Clause), the formulation of the word aligner's Viterbi pass, and
  SentencePiece's Unigram Viterbi encoding (Apache-2.0).
