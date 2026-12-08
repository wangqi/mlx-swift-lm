# mlx-swift-lm Upgrade — `tag-20261204` → `tag-20261208`

**Merged:** 2026-12-08
**Upstream base:** `ml-explore/mlx-swift-lm` main `880ad78`, 14 upstream commits (PRs #665, #707, #708, #709, #713, #794, #843, #861, #868, #874, #875, #878, #879, #884)
**Plus an open upstream PR:** #870 "Add Qwen4 MoE (Qwen4-35B-A3B)" by aleroot, head `27e2571` (18 commits). **The PR is OPEN upstream, not merged.** It is carried in the fork as merge `280d83b`.
**Old fork tip:** `97c7d44` (tag-20261204) · **New:** `259118c` (merge of upstream/main) → `280d83b` (merge of PR #870)
**Dependencies:** no move. `Package.swift` keeps mlx-swift `upToNextMinor(from: "0.33.0")` (PrismML fork). The only `Package.swift` change is upstream's `resources: [.copy("NOTICE_MLXVLM.md")]` on MLXVLM (#709).
**Local integration doc:** `helper/docs/mlx-swift.md`
**Primary consumer:** `ai/AIChatModelMLX.swift` (also `ai/LocalModelBenchmark.swift`, `ai/tool/FunctionCall.swift`, `testcases/engines/local/MLX*Tests.swift`)

The merge brings in 14 upstream commits and the open Qwen4 MoE PR #870. **The most important item for us is a routing
change.** PR #870 registers `qwen4_moe` (and `qwen4_exp`) in `VLMTypeRegistry` as `Qwen4MoE`: the Qwen4Exp text stack
plus the Qwen3-VL vision tower, which loads on demand and also takes video. The `Qwen4-35B-A3B-MLX-4bit` snapshot ships
`preprocessor_config.json`, so `AIChatModelMLX.loadMLXContainer` now builds a **VLM** container for it. At tag-20261204
the VLM registry had no `qwen4_moe`, so the load fell back to the LLM factory.
- A loaded VLM container sends every turn through `predictVLM`, not `predictLLM`. The catalogue row still says
  `text2text` / `mmodal: false`.
- Nothing crashes and nothing is a silent ship-blocker. Prompt assembly does change for this one row (R1); that call is
  an open question for the coordinator.
- The rest is mostly ChatSession-only API (async tool dispatch #843, cancel-safe prefill #875, eviction #713) and
  correctness fixes the app does not call.
- The fork's patches all survive: 91 markers before, 94 after.

---

## Highlights

### On-device / iOS memory & stability
- **File-backed frozen embeddings (#708).** `ModelConfiguration.embeddingStorage` (`EmbeddingStoragePolicy`: `.automatic`
  default, `.backed`, `.resident`).
  - `.automatic` file-backs input-only embedding tables when the checkpoint is bigger than Metal's
    `recommendedMaxWorkingSetSize`. Below that it keeps them resident.
  - The app loads with `loadContainer(from: directory, ...)`, so it gets `.automatic` with no code change.
  - Gemma 4 (VLM) and Qwen4 (its n-gram tables, PR commit `e6f025a`) implement `InputOnlyEmbeddingsProviding`.
  - Backed tables are read on the CPU each forward: one extra CPU-GPU sync. The checkpoint files must not change
    while the model is loaded.
- **Cancel-safe prefill (#875):** `PrefillParameters.checksCancellation` (package) and a KVCachePlan change. Only
  `ChatSession` uses them. The app drives `generateRecordingTokens` itself and settles its prompt cache only on a drained
  stream, so it is unaffected.
- **Component + session cache eviction (#713):** `ModelContainer.evict(_ components:)` and `ChatSession.evict()`. Not called
  by the app yet (opportunity below).
- **Rotating-cache window mask (#884):** a rotating cache with a pinned prefix (`keep > 0`) and a window narrower than the
  cache now masks by position. The app sends no KV capacity (`maxKVSize` is always nil), so it never builds a
  `RotatingKVCache` for chat. It only reaches models whose own config builds one (sliding-window layers).
- **GPT-OSS sinks with quantized KV (#794):** `quantizedScaledDotProductAttention(sinks:)`. No GPT-OSS MLX row.
- **MTP chunked prefill (#861):** an MTP target whose drafter aggregates features keeps its chunked prompt prefill.

### New models
- **Qwen4 MoE (PR #870, OPEN upstream).** The Qwen4Exp backbone moved to `MLXLMCommon/Models/Qwen4Exp.swift`, with
  `Qwen4ExpKernels.swift` and `Qwen4ExpSparseAttention.swift` beside it.
  - QSA decode gathers only the selected keys. Prefill uses a sparse Metal kernel; decode is fused and compiled.
  - The FP8, oQ and per-layer quantized checkpoints load (`53fa023`). Expert-count checks throw on a bad checkpoint
    (`73a1748`, `95d666d`, `cef7b05`).
  - Registrations:
    - LLM: `qwen4_exp`, `qwen4_moe`, and the new `qwen4_moe_text`.
    - VLM: `qwen4_exp`, `qwen4_moe` → `Qwen4MoE` (images and video). The processor resolver maps both types to
      `Qwen3VLProcessor`.
    - MTP drafters: `Qwen4ExpMTPDraftModel` (LLM) and `Qwen4MoEMTPDraftModel` (VLM).
  - `toolCallFormat = .xmlFunction`, `reasoningConfig = QwenReasoningProtocol.tagged`, `kvCacheStart = .deferred`.
    A bounded KV capacity is still refused (`incompatibleCapacity`).
- **Inkling 2 drafter self-registration (#868)** and **Qwen3-VL text/image embeddings (#665)**: `Qwen3VLEmbedding`, in
  `MultimodalEmbeddingFactory`.

### New capabilities / API
- **Async tool calling (#843):** `ToolCallPolicy.dispatch: ToolDispatchOptions` (`.whenWritten`, `.concurrent`,
  `.prefillResult`), plus `ToolCallBatch` replacing `ChatSession`'s `pendingToolCalls`. ChatSession only.
- **Reranker support query (#878):** `RerankerModelFactory` can say whether a checkpoint is supported.
- `ModelMemory` gains `backed` / `paged` byte counts (#708).

### Correctness fixes
- **LFM2-VL (#709):** the vision tower (Siglip2 NaFlex) and image processor (antialiased resize, `ImagePixels`) now match
  transformers. `prepare` chunks through `prefill.forEachChunk`.
- **Tool calls:**
  - #707: an unclosed reasoning span that opens on a tool call now dispatches the call.
  - #879: GLM4 string arguments keep their whitespace.
  - #874: a seeded continuation test.

### Build / toolchain
- `ChatSession` uses `nonisolated(nonsending)` (Swift 6.2+; the Xcode 27 toolchain has it).
- MLXVLM gains a resource bundle (`NOTICE_MLXVLM.md`).
- No toolchain floor moved.

### Tests
- New suites: `Qwen4MoETests`, `Qwen4MoECheckpointTests`, `Qwen4MoEReferenceValues`, `ToolCallBatchTests`,
  `CancelledPrefillTests`, `FileBackedEmbeddingTests`, `RotatingKVCacheWindowMaskTests`, `LFM2VLImageProcessingTests`,
  `LFM2VLProcessorTests`, `Siglip2NaFlexTests`, `Qwen3VLContinuationTests`.
- Python reference generators: `tools/qwen4-moe-reference.py`, `tools/qwen4-moe-checkpoint-reference.py` and
  `tools/lfm2_vl_test_vectors.py`.

---

## Conflicts and fork patches (P3, P5)

| File | Resolution |
|---|---|
| `MLXLMCommon/ChatSession.swift` | Took upstream. #843 replaced `pendingToolCalls` with `toolCalls.take()` / `ToolCallBatch`. The fork's comment-only "Merge note 2026-08-10" was dropped; all 5 fork markers kept. |
| `MLXVLM/Models/LFM2VL.swift` | Kept the 4 fork processor patches (2026-04-13): flat tool specs, JSON-string `arguments` turned into a dict, system content unwrapped to a string plus the tool-format instruction, decoded-prompt log. They now run before #709's `promptTokens(...)`, which gained a `tools:` parameter. +3 markers (2026-12-08). No `#if os(iOS)` chunking is needed: upstream `prepare` chunks. |
| `Tests/MLXLMTests/LFM2VLProcessorTests.swift` | Upstream's `imageTextInAToolSpecIsText` (#709) expects the nested OpenAI spec. Adapted to the fork's flat spec (+1 marker). The flatten stays, per the P4 decision. |
| `MLXLLM/LLMModelFactory.swift` | The fork's `qwen4_moe` → Qwen4Exp line (2026-12-04) is replaced by PR #870's identical registration plus `qwen4_moe_text` (-1 marker). |

Patch inventory (`git grep -c "wangqi modified" -- Libraries Tests Package.swift`): **91 in 28 files at `97c7d44` → 94 in 28 files at `280d83b`**.
- LLMModelFactory -1: absorbed by PR #870.
- LFM2VL +3 and LFM2VLProcessorTests +1: merge adaptation.
- Every other file has an identical count. Class 3 (silently vanished patches): none. Restored: none.
- `ChunkedPrefill.swift` is unchanged. `chunkedVLMPrefill` has no library caller left; its only caller is app test
  `MLXVLMLongPromptTests`.
- The fork's tool-call patches (fallbackParser chain, `generateRecordingTokens` + `fallbackToolCallParser`,
  `TokenLoopHandler`, Gemma4FunctionParser, MiniCPM5 override) are untouched by #707/#843/#879.

**PR carry:** #870 is merged from its open head `27e2571`. The next upgrade must reconcile the fork with whatever #870
becomes when it lands upstream: a rebased or squashed PR will conflict with `280d83b` across `Qwen4Exp*.swift`,
`Qwen4MoE*.swift`, both factories and `VLMProcessorLoadingRegistry.swift`. **Take upstream's merged version whole.**
The fork has no patches inside those files.

## Dependencies (P4)
No dependency move, decided in P4:
- Upstream and PR #870 leave `Package.swift`'s requirements alone.
- The app's swift-jinja 3.2.1 renders the Qwen4 `chat_template.jinja`, including tool-call history. #118 only matters
  for 2.4.2.
- mlx-swift #532 (an M5 crash) needs a prefill chunk of at least 1024. Every MLX catalogue row uses `n_batch` 256 or 64.

---

## iOS / On-Device Impact Summary

| Area | Effect on iOS |
|------|---------------|
| Qwen4 MoE (#870) | Mac only by size: 34.9 GB, the row is in `config/macos*` only. The fused/QSA Metal kernels are JIT and add nothing to the iOS build. |
| Embedding storage (#708) | `.automatic` on iPhone/iPad: Gemma 4 E2B/E4B file-back their tables only when the checkpoint exceeds the device's Metal working set. Most rows stay resident. A backed table costs one CPU-GPU sync per forward, so decode is a little slower and memory is lower. |
| LFM2-VL (#709) | LFM2.5-VL 1.6B/3B image preprocessing now matches transformers. Image token counts and outputs can differ from tag-20261204. |
| Prefill / cache (#875, #884, #861) | No app path reaches them (no ChatSession, no KV capacity, no MLX MTP). |
| Tool calls (#707, #879, #843) | #707 can recover a call that was previously lost inside an unclosed `<think>`. #843 is ChatSession-only. |
| Build | MLXVLM resource bundle. Build both schemes. |

---

## Risk Assessment — **6 identified risks** (2 medium, 4 low)

### R1 — Qwen4-35B-A3B-MLX-4bit now loads as a VLM and runs through `predictVLM` (MEDIUM)
**What changed:**
- `loadMLXContainer` sees `preprocessor_config.json` and asks `VLMModelFactory` first. It now succeeds (`qwen4_moe` →
  `Qwen4MoE`), so `vlmContainer` is set and `predict` routes on `useVLM = vlmContainer != nil`.
- The model is the same `Qwen4ExpModelInner`. The vision tower is an on-demand component and is not loaded for text.
- Tool format (`.xmlFunction`), reasoning protocol, the row's tool/think tags, `prefill.stepSize = 256` and the memory
  budget are the same on both paths.

**What differs is prompt assembly:**
- `predictVLM` builds `Chat.Message`s from `buildMessagesFromHistory`, which keeps only role + string content.
- It does not go through `PromptAssembler.assemble`, so earlier turns' native `tool_calls` / `tool_call_id` messages
  are flattened.
- It emits no `[CtxBudget]` trace, and pending tool responses go in as `.tool(content)` without ids. In-turn
  iterations are still replayed with ids.
- This is how every VLM row (Qwen3.5, Gemma 4, LFM2.5-VL) already behaves. For this row it is a change from
  tag-20261204.
- A lazy first predict without `load_model` now throws "Model auto-detected as VLM. Please resend your message." once.

**Verify:**
- `run_model_tests.py --mlx-only --tool-call --only Qwen4-35B-A3B-MLX-4bit` plus a 3-turn tool chat on the Mac.
- Check that the log shows `[MLX-VLM] toolCallFormat=xmlFunction`, and compare with the tag-20261204 rows.

**Status:** open question for the coordinator (handoff-P6).

### R2 — Qwen4 prompt-cache reuse never engages (LOW, pre-existing)
**Problem:**
- Qwen4 attention layers hold `CacheList(KVCacheSimple, Qwen4ExpIndexerKeyCache)`. `CacheList` never overrides
  `BaseKVCache.offset`, so its offset reads 0.
- Linear layers are `MambaCache` (now `MambaCache(size: 4)` on n-gram/PLE layers, still an `ArraysCache`, so they
  classify as recurrent).
- `MLXPromptCacheReuse.attentionOffset` is therefore 0, and `decide` returns `.rebuild(ledgerDrift)`. `settlePromptCache`
  then drops the cache with `ledgerCannotDescribeCache`. Every turn re-prefills the whole prompt.
- This is the safe direction, and it is the same as on tag-20261204's LLM path, which used the same cache topology.
  The PR's `rewindSpeculativePromptCache` now reads `maxTrimCount` for cache lists, but that does not reach the app.

**Verify:** `MLXPromptCacheReuseTests/testACompositeCacheEntryFallsToRebuildRatherThanGuessing` pins the behaviour. On the
Mac, a 2-turn Qwen4 chat logs `[MLX-KVREUSE] decision=rebuild reason=ledgerDrift` (or `noCache`), never a reuse.

### R3 — Qwen4 before/after performance comparability (MEDIUM)
**Problem:** the pre-upgrade numbers (Mac mini M4 Pro 64 GB, Qwen4-35B-A3B-MLX-4bit) were measured on the LLM path with
the fork's own Qwen4Exp:

| Context | Decode (tok/s) | Prefill (tok/s) |
|---|---|---|
| 1K | 46.9 | 570 |
| 32K | 19.2 | 483 |
| 125K | 7.5 | 257 |

After the upgrade the same benchmark runs through `Qwen4MoE`, because `LocalModelBenchmark` builds a 2-D input with an
all-ones mask for a VLM container and `prepareText` strips the batch axis. It also uses the PR's fused decode and sparse
prefill kernels. A difference is therefore kernel plus wrapper, not wrapper alone.

**Verify:** rerun the same 1K/32K/125K benchmark and record the after numbers next to these. If decode drops, rerun
once with the VLM registration bypassed (the routing fix from R1) to separate the two causes.

### R4 — `.automatic` embedding storage on iOS and near-limit Macs (LOW)
**Problem:**
- Where the checkpoint exceeds `recommendedMaxWorkingSetSize`, input tables become file-backed. That is mmap over the
  model files; the policy notes "Keep checkpoint contents unchanged while the model is in use".
- That costs one CPU-GPU sync per forward.
- A model folder that iCloud can evict while it is loaded would be a crash vector. Model folders are normally local.
- Qwen4 4-bit (34.9 GB) on a 48 GB Mac is close to the working set. On the 64 GB mini it stays resident.

**Verify:** on device, load Gemma 4 E2B and check the `embedding-storage` MLX log line, decode tok/s against
tag-20261204, and `ModelMemory.backed`. Also check that `models/mlx` resolves to a local directory.

### R5 — LFM2-VL image path rework (#709) under the kept flat-tool patch (LOW)
**Problem:** the vision tower and processor were rewritten, and the fork's 4 processor patches now run before the new
`promptTokens(tools:)`.

**Verify:**
- `run_model_tests.py --mlx-only --tool-call --only LFM2.5-VL-1.6B`, and the same for 3B.
- An image-description row for both models.
- The fork `swift test --filter LFM2VLProcessorTests` (green in P3b: 153 tests, 2 known issues).

### R6 — MLXVLM resource bundle / build (LOW)
**Problem:** `Package.swift` adds `resources: [.copy("NOTICE_MLXVLM.md")]`, so MLXVLM now ships a resource bundle into
every target that links it.

**Verify:** build both `AIAssistant` (iOS) and `AIAssistantMac` schemes, and the App Store export validation in the next
deploy.

---

## Opportunities (not built)

| Upstream feature | Consumer that would use it | Value |
|---|---|---|
| Qwen4 MTP drafter (`Qwen4ExpMTPDraftModel` / `Qwen4MoEMTPDraftModel`) | `AIChatModelMLX` generate path (no MLX MTP wiring today) | Speculative decode for the 35B row. Needs a checkpoint with `mtp.*` weights: the unsloth snapshot has 0 of 2604 tensors. |
| Qwen4 MoE image + video input | Qwen4 MLX catalogue row (`mmodal`, `model_type: image2text`) + `predictVLM` video frames | MLX parity with the GGUF row's image input, plus native video (the app sends sampled frames as images today). |
| `embeddingStorage: .backed` | `loadMLXContainer` passing a `ModelConfiguration` for Gemma 4 E2B/E4B on iPhone | Lower resident memory for the large per-layer embedding tables. Fewer jetsams on 6-8 GB devices, at some decode cost. |
| Component eviction (#713, `ModelContainer.evict`) | `handleMemoryWarning` / backgrounding in `AIChatModelMLX` | Drop the on-demand vision tower (or the session cache) under memory pressure instead of unloading the whole model. |
| Async tool dispatch (#843) | Only if the app adopts `ChatSession`; `ToolChainUnit` runs tools today | Overlaps tool latency with generation. Low value while the app drives `generate` itself. |
| Descend into `CacheList` for prompt reuse | `MLXPromptCacheReuse.attentionOffset` | Qwen4 multi-turn reuse instead of full re-prefill: about 66 s per round saved at 32K, at 483 tok/s. Needs `Qwen4ExpIndexerKeyCache` offset checks and a measurement. |
| Qwen3-VL embeddings (#665), reranker support query (#878) | `RelevanceScorerFactory` / knowledge-base search | On-device multimodal retrieval. A product decision. |

---

## Verification

- **Fork gate:**
  - P3: `swift build` → "Build complete! (64.36 secs.)".
  - `swift test --filter "ToolTests|TokenStreamDecoder|ChatTests|LFM2VLProcessorTests|ChatSessionTests"` → XCTest
    `ChatSessionTests` 125 tests, 0 failures.
  - P3b (adapted test) → "Test run with 153 tests in 4 suites passed … with 2 known issues" (MiniCPM5, pre-existing).
- **Not run yet** (the Mac is shared; the coordinator runs these):
  - Both app schemes.
  - `swift test --filter "Qwen4MoE|Qwen4Exp|ToolCallBatch|CancelledPrefill|FileBackedEmbedding|RotatingKVCacheWindowMask"`.
  - App unit suites `MLXPromptCacheReuseTests MLXVLMLongPromptTests MLXReasoningStreamTests MLXFinalStatsTests MLXMemoryBudgetTests MLXKVCacheEstimateTests MLXAssistantReplayTests`.
  - The MLX regression sweep, and the Qwen4 before/after benchmark (R3).
- **Not verifiable on macOS:** the R4 iOS embedding-storage behaviour and jetsam headroom (device only).

## Follow-ups
1. Build both schemes (`AIAssistant` iOS, `AIAssistantMac`).
2. Settle R1. Then run the Qwen4 MLX tool-call regression row and the 1K/32K/125K benchmark (R3).
3. Run `testcases/engines/local/MLXVLMLongPromptTests.swift` on macOS (`AIAssistantMacUnitTests`) and on a device for the LFM2-VL rework (R5).
4. Update `helper/docs/mlx-swift.md`:
   - Qwen4 now loads as a VLM through PR #870, not through the fork registry line.
   - The PR-carry note.
   - The patch count (94).
5. Next upgrade: reconcile with the merged form of #870 (see "PR carry").
