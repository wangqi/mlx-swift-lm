# mlx-swift-lm Upgrade — `tag-20261208` → `tag-20270101`

**Merged:** 2027-01-01
**Upstream base:** `ml-explore/mlx-swift-lm` main `e186200`, 54 upstream commits (`880ad78..e186200`)
**Old fork tip:** `2c31262` · **New:** `0c2c734` (merge of upstream/main)
**Dependencies:** both axes moved. mlx-swift `0.33.0` → `0.33.1` (`4838dd679`), mlx core `v0.32.4` → `v0.32.5` (`cfc675e9e`), PrismML patch re-applied on both.
**Local integration doc:** `helper/docs/mlx-swift.md`
**Primary consumer:** `ai/AIChatModelMLX.swift` (also `libs/search/MLXTextEmbedder.swift`, `libs/imagegen/`, `libs/audio/mlxaudio/` through `mlx-audio-swift`)

Qwen4 MoE (PR #870) is now merged upstream, so the fork no longer carries it. Gemma, LFM2 MoE, Llama, Granite and
Mistral 3 get faster or lighter prefill and decode, and the new core brings faster attention and low-bit kernels. No app
source change is forced, by source reading. Most of the new session, decision-model and speculative-decoding API is not
used by the app.

Speed figures below are upstream's own, unless they say otherwise. We have not measured them.

---

## Highlights

### On-device / iOS memory & stability
- **A model load can be cancelled (#883).** Cancelling the task during a load now throws `CancellationError`. The app
  already treats that as a normal stop (R3).
- **No quadratic mask for a single image in Pixtral and Mistral 3 (#970).** Less memory in the vision tower of Ministral 3.
- **Caller-owned buffers are no longer wired (core #4883).** Wiring a file-backed mapping read the whole file and kept it
  in memory.
- **Allocator statistics race fixed (core #4885)**; `asMTLBuffer` no longer crashes on a zero-size array (mlx-swift #522).
- **Errors inside compiled functions (mlx-swift #518, #535)** surface through `withError` instead of an index crash.
- **KV cache accounting (#904)** counts indexer and convolution state, and a rotating cache keeps its deferred checkpoint on
  single-token writes. The app uses its own estimate (`mlxKVCacheBytes`) and no rotating chat cache.
- **Tables updated in place (#887)** are checked at load through `MLXArray.updateCount`. This forced mlx-swift 0.33.1.
- **Inkling 2 audio and prefill memory (#895)**, **Qwen3-VL embedding vision-tower eviction (#905)**: no app row.

### New models
- **Qwen4 MoE (#870, `3e07958`)** is upstream's own code now. Its four source files match upstream; we carry no delta.
  #906 adds checks that refuse sizes that used to trap.
- **Granite Docling V2 (#912):** document page to DocLang XML.
- **ModernBERT embeddings (#929)** in `MLXEmbedders`.
- **Decision models** in the new `MLXDecisions` product: d1-3B (#804), d1-omni-600M (#805, #806), GLiDE-0.4B (#947),
  OneJev1.6-0.8B (#945), GLiNER2.5-multi-Decide (#946). The app does not link this product.

### Performance
- **Gemma 3 / Gemma 4:** the GELU gate runs as one kernel (#926; 158.8 → 163.1 tok/s on an M3 Ultra), with shared fused
  fragments (#726). Gemma 4 MoE: #865.
- **LFM2 MoE:** fused router kernel on decode steps (#925; 257.8 → 275.8 tok/s, same numbers).
- **Llama, Qwen2, Phi3, Granite (#917)** and **Gemma 3n, PaliGemma, Qwen3-VL-MoE (#918):** prefill skips vocabulary rows
  nobody reads. Shorter time to the first token, most visible on short prompts.
- **Qwen3-VL decode RoPE (#924):** no catalogue row uses this code; Qwen3.5 has its own.
- **mlx core v0.32.5:** few-row affine `qmv_mma` routes (#4787, #4827, #4860, #4890), fused attention for more shapes
  (#4723, #4893) and new M5 (NAX) routes (#4682, #4712, #4781). Some kernels compile on first use.
- **bfloat16 scalars** are created without an extra cast (mlx-swift #534).

### New capabilities / API
- **Text turns after an image turn reuse the KV cache (#873)**, through `PreparedInputSplitting`. `ChatSession` only.
- **ChatSession:** checkpoints inside a long user turn (#928), detach and restore the cache (#801), preamble cache fixes
  (#951, #960).
- **Prompt lookup decoding (#643):** `GenerateParameters.promptLookup`, off by default. Our `generateRecordingTokens`
  ignores it.
- **MTP:** block size chosen from measured cost (#899), verification stays batched with logit penalties (#937).
- **Pipeline parallelism (#856)**, **guided generation** options (#749, #826, #916, #936), **MLXScripted tools** (#888).
- **mlx-swift:** `checkpoint()` (#529), optional `rmsNorm` weight (#524), attention `windowSize`.

### Correctness fixes
- **Tool arguments (#930):** local `$defs` references are followed when typing the arguments of a call.
- **Sampling (#963):** float16 logits are normalized in float32 before top-p filtering. Changes sampled text of a few rows (R2).
- **Log probabilities (#903)** are the model's own, before a processor edits them. Not read by the app.
- **Images whose extent does not start at the origin (#920)** are resampled from the right place. The app always passes origin 0.
- **Nested `image_processor` keys (#900)** in Qwen3-VL processor configs.
- **Configuration errors (#921)** are `ModelFactoryError.invalidConfiguration`.
- **`rope_scaling` in Qwen2 and Qwen3 MoE (#958)**; **Nomic BERT positions and NTK scaling (#966)**: no app row.
- **Rerankers (#964)**, **ChunkedKVCache (#908)**, **LoRA loss (#973)**: not used by the app.
- **mlx core:** out-of-bounds fixes in conv2d (#4653, #4750); affine quantization of all-negative groups (#4775).

### Build / toolchain
- mlx-swift is required from `0.33.1`. The fork keeps `.package(path: "../mlx-swift")`.
- **JACCL is a package trait.** It is opt-in in mlx-swift-lm (#891) and on by default in mlx-swift (#517). The Mac app is
  expected to keep compiling it, as before; iOS gets the stub.
- New product `MLXDecisions`.

### Tests
- Fork patch markers: 96 before, 96 after. One marked Qwen4 test was dropped (upstream's suite covers the types) and one
  comment was added in `ChatSession.swift`.
- The upstream test `testCustomMessageGeneratorsPreserveToolMetadata` is back; the fork's tool envelope passes it.

---

## Conflicts and fork patches (P3, P4)

- **Upstream taken whole:** both model factories, `MLXVLM/README.md`, `Qwen4ExpMTP.swift`, `Models/Qwen4Exp.swift`,
  `Qwen4MoEMTP.swift`, and the Qwen4 tests.
- **`Load.swift`:** upstream's cancellation check, then our supported-bits guard (1-bit stays allowed).
- **`Package.swift`:** our path dependency and swift-syntax floor, upstream's JACCL trait and `MLXDecisions`.
- **Kept:** cache reuse with an all-ones mask in `ChatSession`. #873 drops that mask from GLM-OCR, LFM2-VL, Inkling 2 and
  others; FastVLM, PaliGemma and DiffusionGemma still attach one.
- **PrismML patch:** the bias-free route moved into the new `dispatch_qmm_t`. Upstream #4741 reordered a kernel template list
  without a git conflict, which would have broken our bias-free kernels silently; fixed in core `7481cabe6`, with a new test case.

---

## iOS / On-Device Impact Summary

| Catalogue row | What changes | Same greedy text expected? |
|---|---|---|
| `gemma-4-e2b` | faster decode (#926, #726) | yes (upstream) |
| `LFM2.5-8B-A1B` | faster decode (#925) | yes, bit-exact (upstream) |
| `granite-4.2-3b`, `MiniCPM5-1B`, `MiniCPM5-2B` | faster prefill (#917) | yes |
| `Ministral-3-3B` | less memory per image, fused attention (#970) | small numeric change on image turns |
| `Bonsai-4B-mlx-1bit`, `Ternary-Bonsai-2-2B` / `-4B`; Mac `Ternary-Bonsai-2-9B`, `2.5-27B` | float32 top-p (#963) | greedy yes; sampled text may differ |
| `Qwen4-35B-A3B-MLX-4bit` | upstream code instead of the carried PR; `$defs` tool arguments (#930) | yes |
| LFM2-VL, GLM-OCR rows | no all-ones mask attached (#873) | yes |
| `embeddinggemma-300m-mlx` | fused GeGLU | rounding only |
| FLUX.2 images, MLX audio | core and mlx-swift move only | parity and audio runs decide |
| All rows | new core kernels | small numeric differences possible |

---

## Risk Assessment — 6 identified risks (2 medium, 4 low)

### R1 — New low-bit dispatch and attention routes in the core (MEDIUM)
Every quantized row runs through changed kernel selection, and our bias-free patch sits inside it.
*Verify:* `QuantizationTests` (12 of 12 passed on the new base); the Bonsai rows; FLUX.2 parity; the audio runner.

### R2 — Sampled text changes for float16 rows (MEDIUM)
The five Bonsai rows above have float16 head scales, so top-p now filters on more exact numbers.
*Verify:* generate and tool-call regression of those rows. Judge the answers, not text equality.

### R3 — Stop during a model load (LOW)
Before, the load finished and the model stayed loaded. Now it stops, and the next message loads again.
*Verify:* send, press Stop while the model loads, send again: no error, and an answer.

### R4 — Qwen4 on upstream's code (LOW)
The new size checks accept the catalogue snapshot by reading its `config.json`; it was not loaded here.
*Verify:* the Mac-only regression row, text and image.

### R5 — First-use kernel compilation (LOW)
More kernels compile on first use, so the first answer after an update can start later.
*Verify:* time to the first token on a cold and a warm run.

### R6 — Stricter configuration errors (LOW)
The `config.json` of all 26 local snapshots was read and none trips a new check. Models a user adds were not checked.
*Verify:* every catalogue row loads in the regression.

---

## Opportunities (not built)

| Item | What it would give |
|---|---|
| `splitPreparedInput` (#873) | cache reuse after an image turn in `predictVLM`, which rebuilds today |
| `promptLookup` (#643) | faster answers that repeat the prompt; `generateRecordingTokens` must honour it first |
| ModernBERT (#929) | a small multilingual embedding row, once its thresholds are measured |
| Granite Docling V2 (#912) | document pages with tables and layout; needs a DocLang renderer |
| JACCL trait off | less unused code in the Mac app |

---

## Verification

- `mlx-swift`: `swift build` OK; `QuantizationTests` 12 of 12.
- `mlx-swift-lm`: `swift build` OK; `ToolTests` and `MiniCPM5ToolCallParserTests` 133 passed with 2 known issues; fork-patch
  suites 105 passed.
- iOS and macOS apps build. Regression equals the 2027-01-01 baselines (passed/failed/skipped): generate 27/0/0, tool-call 17/0/2,
  reasoning 19/0/0, the 3 Mac-only rows pass every mode, audio 29/0/0 and Ming 1/0/0, FLUX.2 parity and VLM long prompt 40/0/12.

## Follow-ups
None open: the results are filled in here and in `UPGRADING.md`, and `helper/docs/mlx-swift.md` names this version.
