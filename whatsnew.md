# mlx-swift-lm Upgrade — `tag-20261127` → `tag-20261204`

**Merged:** 2026-12-04
**Upstream base:** `ml-explore/mlx-swift-lm` main, 31 upstream commits (PRs #676, #704, #717, #748, #781, #789, #810, #818, #821, #825, #827, #832, #834, #837, #838, #839, #840, #842, #844, #845, #846, #847, #848, #851, #852, #853, #854, #858, #863, #864, #867)
**Old fork tip:** `ffeff31` (tag-20261127) · **New:** `5044756` (merge of upstream/main) + the Qwen4 MoE registry patch below
**Dependencies:** no move. Upstream did not touch `Package.swift`; mlx-swift stays on `prism-1bit-0.33.0`, mlx core on `prism-1bit-0.32.4`.
**Local integration doc:** `helper/docs/mlx-swift.md`
**Primary consumer:** `ai/AIChatModelMLX.swift`

This merge brings in 31 upstream commits. For our integration the most important item is **Qwen4**: upstream #818
adds `Qwen4Exp.swift` (Qwen3.8-Flash-Next: qwen3_next with QSA sparse attention, hyper-connections and an n-gram
embedding), and the fork now also registers `qwen4_moe` to it, so the unsloth `Qwen4-35B-A3B-MLX-4bit` checkpoint
(`Qwen4MoeForConditionalGeneration`) loads as a text model. The second item is the KV-cache rework: an explicit
`KVCacheStart` on every model (#858), quantized caches from token 0 (#704), TurboQuant prefill over a compressed
cache (#717), and VLM prompt-cache reuse after an image turn (#827), which made upstream's `promptSuffix` absorb
the fork's `reducedInput` patch. Nothing here is a silent ship-blocker. No app source change was forced.

---

## Highlights

### Qwen4 (first)
- **Qwen4Exp (#818):** `model_type: qwen4_exp`, `Qwen4ExpConfiguration` (reads `text_config`) / `Qwen4ExpModel`.
  Hybrid deltanet + QSA sparse attention (`CacheList(KVCacheSimple, Qwen4ExpIndexerKeyCache)` per attention layer),
  4 hyper-connection streams, a PLE n-gram embedding (16 per-head tables of ~10 M rows), 256-expert MoE with a shared
  expert. Loads HF, mlx-vlm, TensorFold and mlx-lm layouts; MTP head and vision tower are dropped. Refuses a bounded
  KV capacity (`incompatibleCapacity`; the indexer needs every past key). `toolCallFormat = .xmlFunction`
  (Qwen3-Coder XML), `reasoningConfig = QwenReasoningProtocol.tagged`, `kvCacheStart = .deferred`.
- **Fork patch: `qwen4_moe` → Qwen4Exp** (`LLMModelFactory.swift`, one registry line). The Qwen4-35B-A3B checkpoint
  is the same architecture under another name, as mlx-lm draft PR #2140 maps it. Checked against
  `/Volumes/ssd2t/mlxmodels/Qwen4-35B-A3B-MLX-4bit` (no code change beyond the line was needed):
  - config: `text_config` nested (Qwen4ExpConfiguration already requires it); `layer_types` already
    `full_attention` / `linear_attention`; no `seed` (default 1234, as in HF `configuration_qwen4_exp.py`);
    `ple_layer_ids [2]` is a linear layer; `validateModelConfiguration` passes.
  - weights (every key pattern, 40 layers): mlx-lm layout — `switch_mlp` already split, `ngram_embedding.{0..15}` per
    head (rows 10000019 … 10000339, the primes the port computes), the block inject already merged
    (`input_mix_weight_down` 260 rows = 256 + 4), no n-gram constants stored, conv1d already `(C, K, 1)`. No
    `language_model.` prefix, so `prepareCheckpoint` does not fold `1 + w`; the stored norms are centred on 1
    (q_norm mean 1.30, ple norm_key 1.06), i.e. already folded, where HF stores zero-init `w` — correct.
  - quantization: per-tensor in `config.json` (8-bit embeds / attention / deltanet / hyper-connection / shared
    expert, 4-bit `switch_mlp` gate/up and n-gram tables, **5-bit** `switch_mlp.down_proj`); `mlp.gate` is bf16 and
    is skipped because the loader quantizes only layers with `.scales`. All already supported by `Load.swift`.
  - Not registered: `qwen4_moe_text` (a flat config would not decode; no checkpoint ships one). The VLM factory does
    not register any `qwen4*` type.
  - Pinned by `Qwen4ExpTests.testRegistryCreatesModelForQwen4MoECheckpoint`.

### On-device / iOS memory & stability
- **`KVCacheStart` (#858, #704):** every model declares how its attention cache starts. `.compressed(headDim:)`
  (Llama, Qwen2, Qwen3, Qwen3MoE, Qwen3.5, GLM4, FalconH1) starts an **affine / variance-normalized** quantized cache
  at token 0 when `kvBits` is set with `quantizedKVStart == 0`. TurboQuant and full precision still start as
  `KVCacheSimple`. The app sets no `kvBits` and clamps `quantizedKVStart` to 64 for turbo, so its caches are unchanged
  (R2). `LanguageModel.kvCacheStart` has a deprecated `.deferred` default (warnings in conformers that do not declare it).
- **TurboQuant prefill over a compressed cache (#717):** after the first decode step, a multi-token prompt on a
  TurboQuant cache (next chat turn, tool result) runs through the fused SDPA kernel instead of decompressing. The
  app's `turbo_quant` rows (`turbo0v4`) take this path on every warm turn (R3).
- **VLM prompt-cache reuse after an image turn (#827), system-segment checkpoint (#845), capacity trimmed back to a
  checkpoint (#834):** `ChatSession` reuses the cache on text turns after an image turn via `promptSuffix(from:)`,
  which keeps the processor's rank. The app does not use `ChatSession` (own `MLXPromptCacheReuse`).
- **KV state settles every 256 decode steps instead of every step (#851).**
- **Compiled SwiGLU** across LLM / VLM MLPs (#854, #863): one kernel per layer, bit-equal in the upstream tests.
- Qwen2-VL / Qwen2.5-VL fused RoPE for M-RoPE decode (#839); Qwen3.5 MTP verification step compiled (#840).

### New models
- **Qwen4Exp / Qwen4 MoE** (#818 + fork patch), above.
- **Inkling 2 Mini and Small (#821):** `inkling2` / `inkling2_loop` VLM (Thinking Machines), `ToolCallFormat.inkling`,
  `InklingToolCallParser`, `InklingReasoningProtocol.inkling2`, DSpark speculator. Mini is ~26B (NVFP4).
- **LFM3-VL (#781):** `lfm3_vl` VLM with image and video input (`Lfm3VlProcessor`); the LFM3 text backbone moved to
  MLXLMCommon and is shared.
- **Ricursive / Ripple-65B (#789):** `ricursive` text model.
- **Qwen3-based rerankers (#676, #838):** `RerankerFamily` (`contextual`, `zerank2`, `jinaV35`), `isInstructionAware`.
- LFM2.5-24B-A2B marked as reasoning, LFM2.5 Base checkpoints no longer matched (#846); LFM3 accepts
  `rope_type: proportional` (#847).

### New capabilities / API
- `GenerationEstimator` (#748, #852): estimate cache / decode bytes from a loaded model (`ModelContainer.estimator`)
  or from a configuration before download.
- Log probabilities before the logit processors on request: `LogProbabilitySource` (`.processed` default),
  `LogitDistributionSampler` (TopP / Categorical conform) (#864).
- Speculative decoding: probability-ratio acceptance for sampled drafts; Qwen 3.5 MTP and DSpark drafters at any
  temperature (#825); drafters register themselves (`MTPDrafterArchitecture`, `ModelTypeRegistry.register`) (#837).
- `MaterializedArray` for `Sendable` inputs (#810): `UserInput`, `Chat`, `Chat.Message` are `Sendable`;
  `UserInput.Image.array` takes a `MaterializedArray` (the `MLXArray` overloads are deprecated);
  `UserInput.Video.Source.avAsset` takes an `AVURLAsset`; `UserInputProcessor.prepare(input:)` is no longer
  `consuming sending`.
- `CompositeLogitProcessor` is now a deprecated typealias of `ChainedLogitProcessor` (#844).
- `ModelStateRewinding`, `makeHybridAttentionKVCache`, `makeAttentionKVCache(parameters:start:)` (the old
  `makeAttentionKVCache(parameters:)` is deprecated).

### Correctness fixes
- `NaiveStreamingDetokenizer` holds U+FFFD by scalar, not grapheme, after a Prepend scalar (#832).
- Onyx: an unparsable tool frame is reported as a `RejectedToolCall` (#842).

### Build / toolchain
- No toolchain floor moved. #867 changes the test-only audio load path (no microphone / TCC).

### Tests
- Integration tests use greedy sampling (#853); `Qwen4ExpTests` / `Qwen4ExpReferenceValues` (Python reference
  logits, CPU FP32), LFM3-VL, Inkling 2, reranker, estimator, KVCacheStart and drafter suites; #848 fixes main.

---

## Fork-local work this cycle

### Conflicts and fork patches (P3)
| File | Resolution |
|---|---|
| `MLXLMCommon/ChatSession.swift` | Upstream's `promptSuffix(from:)` (f718469 / 3db6705 / f88d37e) keeps the processor's rank, which is what the fork's `reducedInput(from:)` (2026-08-24, Qwen3VL `getRopeIndex` abort) did. **Absorbed:** took upstream in every case (`.appendSuffix`, `.appendSuffixToMain`, `.trimToCommonPrefix` / `.restoreCheckpoint` with `mediaSuffixInput ?? promptSuffix`), deleted `reducedInput` + `preparedRank` and their tags, left a short absorbed note (`wangqi modified 2026-12-04`). Last run's R5 (`.trimToCommonPrefixMainOnly` building 1-D) is closed: upstream uses `promptSuffix` there too. The sparse-mask veto relaxation (`carriesSparseAttentionMask`) auto-merged intact. |
| `MLXLMCommon/Load.swift` | Upstream d06a727 made `topLevelSafetensorURLs` list through the new symlink-resolving `contentsOfModelDirectory` (raw Cocoa error); the fork maps an unlistable directory to `ModelLoadError.directoryNotAccessible`. **Merged both:** upstream's helper inside `do/catch`, rethrowing `directoryNotAccessible(modelDirectory)` (tagged 2026-12-04). |

New fork patch (P7): `MLXLLM/LLMModelFactory.swift` registers `"qwen4_moe"` to `Qwen4ExpConfiguration` /
`Qwen4ExpModel` (`// Qwen4 MoE checkpoint (qwen4_moe) support // wangqi modified 2026-12-04`), with
`Tests/MLXLMTests/Qwen4ExpTests.swift` `testRegistryCreatesModelForQwen4MoECheckpoint`.

- **Hot spots checked (P3):** KV cache files carry no fork markers (upstream-owned); fork VLM files (Gemma4, LFM2VL,
  Paligemma) auto-merged with `kvCacheStart: .deferred`; `fallbackParser` intact (19 references, as at OLD);
  `.inkling` added to every `ToolCallFormat` switch upstream; SwiGLU swap left LFM2 `intermediate_size` handling and
  LFM2VL's 6 markers intact; `chunkedVLMPrefill` still has no callers.
- `wangqi modified` inventory: 26 files at `ffeff31` → 28 files / 91 marks now (Load.swift +1; LLMModelFactory and
  Qwen4ExpTests new). No mark dropped except the two absorbed ChatSession blocks above.

### Dependency reconciliation (P4)
No move: upstream `Package.swift` unchanged. Packages resolve with no GitHub mlx-swift (P5).

### App consumers (P7)
- **Changed / removed public symbols and app usage:** `CompositeLogitProcessor`, `makeAttentionKVCache(parameters:)`,
  `requiresGreedySampling` (drafters), `logProbabilities(topCount:)`, `ModelTypeRegistry.shared/visionLanguage`
  (drafters), `RerankerMarkerTokenIds.init` (package-level, gained a defaulted `queryCount:`), `UserInput.*.array`,
  `.avAsset`, `asMLXArray`, `prepare(input:)`: no app, test or `mlx-audio-swift/Sources` reference
  (`grep -rn` over `ai/`, `libs/`, `views/`, `apps/`, `models/`, `agent/`, `testcases/`). The app calls
  `processor.prepare(input: userInput)` (compiles against the non-consuming signature) and builds images with
  `.ciImage`. `mlx-audio-swift` has its own `LogitSampler` / `TopPSampler` / `KVCache` types and calls
  `makeAttentionKVCache` only through its own module.
- **`InklingToolCallParser` name clash:** `MLXLMCommon.InklingToolCallParser` (struct) vs the app's
  `ai/tool/parser/InklingToolCallParser` (class). The app module's own declaration shadows the imported one (same
  precedent as `MiniCPM5ToolCallParser` and `ToolCallParser`); `AIChatModelMLX` already qualifies
  `MLXLMCommon.ToolCallParser`. Expected to compile; the app build confirms (R4).
- **Defaults that changed under us:** none the app relies on (R2). `libs/imagegen/` and `libs/audio/mlxaudio/`
  use mlx-swift only, which did not move.
- **Qwen4 import (app side, no change needed):** no `preprocessor_config.json` → `loadMLXContainer` tries
  `LLMModelFactory` first; `qwen4_moe` is now there. On the Mac the folder can be linked in place (Settings →
  external models, `ExternalModelLinker`; no `.hfmanifest.json` needed) or imported as a zip (writes the manifest).
  The row gets `model_type text2text`, no `toolcall_parser_id`; the tool-call path is the model's `.xmlFunction`
  with `AppToolCallParserBridge` auto-detect as fallback. `chat_template.jinja` renders with the app's swift-jinja
  (plain, `enable_thinking=false` → `<think></think>`, tool-call history with `<|im_start|>tool`). The iOS-only
  preflight (55 % of RAM) is not reached on the Mac; 31.7 GiB of weights on a 64 GB Mac fits.

---

## iOS / On-Device Impact Summary

| Area | Effect on iOS |
|------|---------------|
| App generation path | Unchanged API: `generateRecordingTokens` + app-owned prompt-cache reuse. |
| `turbo_quant` rows | Warm-turn prefill over the compressed cache now uses the fused SDPA kernel (#717). |
| Llama / Qwen2 / Qwen3 / Qwen3.5 / GLM4 rows | `kvCacheStart = .compressed`; no effect without `kvBits` (the app sets none). |
| All MLX rows | Compiled SwiGLU (#854, #863); KV state settles every 256 steps (#851). |
| Qwen 2 / 2.5 VL | Fused M-RoPE decode (#839). |
| Qwen4-35B-A3B | Mac only (31.7 GiB); now loads via `qwen4_moe` → Qwen4Exp. No catalogue row. |
| LFM3-VL 2B | Now loadable as a VLM (P8 candidate). |
| Background / ANE | Nothing. MLX still needs the GPU. |

---

## Risk Assessment — **6 identified risks** (2 medium, 4 low)

### R1 — Qwen4-35B-A3B through Qwen4Exp has no reference check on the real weights (MEDIUM)
The port is checked against Python reference logits on a toy config; the 35B checkpoint is matched by names, shapes,
quantization and norm folding only. Wrong hashing seed or norm folding would load fine and produce poor text.
*Verify:* the load-proof run below (generate + `--tool-call`) on this Mac; judge reply quality and that the XML tool
call parses into `get_date`. Then one app chat with thinking on and off.

### R2 — Quantized KV from token 0 (#704 / #858) (LOW)
`.compressed` models start an affine quantized cache at token 0 when `kvBits` is set. The app never sets `kvBits`
and sets `quantizedKVStart = 64` for turbo, and `makeEmptyCache` returns nil for TurboQuant, so layers stay
`KVCacheSimple`.
*Verify:* `MLXFinalStatsTests` (asserts turbo layers are `KVCacheSimple`) and `MLXPromptCacheReuseTests`.

### R3 — TurboQuant warm-turn prefill through fused SDPA (#717) (MEDIUM)
A changed numeric path on every second-and-later turn of a `turbo_quant` row.
*Verify:* one multi-turn chat (3 turns, one tool result) on a `turbo_quant` Qwen 3.5 row on the Mac; replies stay
coherent and `[MLX-KV] mode=turbo0v4` is logged. `MLXFinalStatsTests`.

### R4 — `InklingToolCallParser` name clash (LOW)
Upstream now ships `MLXLMCommon.InklingToolCallParser`. A file that imports MLXLMCommon and names the app class
unqualified resolves to the app's own type; an ambiguity error would show in the app build.
*Verify:* both scheme builds; `InklingToolCallParserTests`, `ToolCallParserChainTests`, `AppToolCallParserBridgeTests`.

### R5 — Warm-turn VLM input via upstream `promptSuffix` (LOW)
The fork's `reducedInput` patch was absorbed; upstream's helper must keep a VLM prompt `[1, N]`. Only `ChatSession`
users reach it.
*Verify:* one Qwen3-VL (or Qwen3.5 VLM) two-turn continuation: image on turn 1, text on turn 2 — no abort in
`getRopeIndex`, cached prompt tokens > 0 on turn 2 (P10 VLM run).

### R6 — Compiled SwiGLU / M-RoPE / KV settle interval (LOW)
Upstream tests show bit-equal output; a mistake would show as incoherent text on one family.
*Verify:* P10 generate sweep on every MLX row versus baseline p1, judged by reply quality.

---

## New models (≤ 4B)

| Model (HF repo) | Size | License | Note |
|---|---|---|---|
| `LiquidAI/LFM3-VL-2B-MLX-4bit` (`lfm3_vl`, image + video) | ~1.6–2.1 GB | LFM Open License 1.0 | Candidate: now registered upstream (#781); repo name as recorded last run, verify before use. |
| Qwen4-35B-A3B, Qwen3.8-Flash-Next, Inkling 2 Mini (~26B) / Small, Ripple-65B, LFM2.5-24B-A2B | > 4B | — | Out of target. Qwen4-35B: no catalogue row (above the Mac ceiling). |
| Qwen3 rerankers (#676) | — | — | Not chat models; see Opportunities. |

---

## Verification

- P3: `swift build` OK; `ToolTests|TokenStreamDecoder|ChatTests` 130 passed (2 known MiniCPM5 issues, as at OLD).
- P7: `swift build` exit 0; `swift test --filter "ToolTests|TokenStreamDecoder|ChatTests|Qwen4ExpTests"`: 130 Swift
  Testing passed (2 known issues), XCTest 17 executed / 0 failures, incl. the new registry test
  (`run-20261204/mlx/p7-swift-test.log`).
- Coordinator: both scheme builds, the unit suites below, P10 sweeps, and the Qwen4 load proof.

## Opportunities (not built)

| Upstream feature | Consumer that would use it | Value |
|---|---|---|
| `GenerationEstimator` from configuration (#852) | `SystemMemoryHelper.estimatedMLXMemory` / `mlxKVCacheBytes`, model picker | The model's own cache / decode estimate instead of the app's hand-written one, before download. |
| Pre-processor log probabilities (#864) | Laya / confidence displays | Confidence not distorted by the presence / repetition penalty. |
| DSpark / MTP drafters at any temperature (#825, #837) | `AIChatModelMLX` (speculative decoding) | Faster decode on Qwen 3.5 rows with sampling on. |
| Qwen3 rerankers (#676, #838) | `RelevanceScorerFactory` (`.knowledgeBase`) | A local reranker for knowledge retrieval. |
| VLM cache reuse after an image turn (#827) | `AIChatModelMLX.applyPromptCacheReuse` VLM path | Warm text turns after an image turn without a full re-prefill. |
| `mlx_max_context` reads only top-level `max_position_embeddings` | `libs/FileHelper.swift`, `ExternalModelLinker` | Nested `text_config` checkpoints (Qwen4, VLMs) get the 4096 default `max_context`. |

---

## Follow-ups
1. Build both schemes (`AIAssistant` iOS, `AIAssistantMac`).
2. Unit suites: `MLXFinalStatsTests`, `MLXKVCacheEstimateTests`, `MLXMemoryBudgetTests`, `MLXPromptCacheReuseTests`,
   `MLXAssistantReplayTests`, `AppToolCallParserBridgeTests`, `InklingToolCallParserTests`, `ToolCallParserChainTests` (R4).
3. Mac regression sweeps on all MLX rows (R3, R5, R6) and the Qwen4 load proof (R1).
4. P8: decide on `LFM3-VL-2B-MLX-4bit`. Update `helper/docs/mlx-swift.md` (current version, the absorbed
   `reducedInput`, the `qwen4_moe` patch) and `LocalModelEngineInfo.mlxSwiftInfo`.
