# mlx-swift-lm Upgrade — `tag-20261113` → `tag-20261127`

**Merged:** 2026-11-27
**Upstream base:** `ml-explore/mlx-swift-lm` main, 29 upstream commits (PRs #352, #630, #716, #727, #733, #734, #755, #756, #760, #764, #772, #773, #780, #783, #792, #793, #795, #798, #799, #800/#803, #802, #809, #812, #813, #817, #822, #829, #830, #835)
**Old fork tip:** `d438d5a` (tag-20261113) · **New:** `6863829` (merge of upstream/main)
**Dependencies:** no move. Upstream did not touch `Package.swift`, so mlx-swift stays on `prism-1bit-0.33.0` and mlx core on `prism-1bit-0.32.4`, with the PrismML 1-bit/2-bit patch untouched.
**Local integration doc:** `helper/docs/mlx-swift.md`
**Primary consumer:** `ai/AIChatModelMLX.swift`

This merge brings in 29 upstream commits. For our iOS integration the most important item is the merge conflict in
`ChatSession.swift`. Upstream #716 adds a prompt-checkpoint restore (`.restoreCheckpoint`) for caches that cannot
trim back, and it reduces the prompt with a 1-D `LMInput`. The fork keeps its rank-preserving `reducedInput(from:)`
for that case, so a VLM `[1, N]` prompt stays 2-D (R1). The app drives `generateRecordingTokens` and does not use
`ChatSession`, so this path matters to the fork's `ChatSession` users, not to `AIChatModelMLX`. The new model
families are DiffusionGemma (block diffusion, 26B), Hadamard-rotated ternary Qwen 3.5 checkpoints
(`prism_hadamard_qwen35`, Ternary Bonsai 2 / 2.5), and a reworked LFM3 text model that now validates its
tokenizer at load (R2). Nothing here is a silent ship-blocker. No app source change was forced: no public symbol
the app uses was renamed or removed, and no exhaustive switch in the app breaks. The regression gate decides
whether this ships.

---

## Highlights

### On-device / iOS memory & stability
- **Prompt-checkpoint restore in `ChatSession` (#716).** When the next prompt diverges inside the previous reply
  (reasoning templates drop past thinking), a wrapped sliding window or recurrent state cannot trim back that far,
  so `ChatSession` used to rebuild and report 0 cached tokens. It now records a checkpoint at the end of the
  prompt and restores it. New public `KVCacheStatus.Checkpoint` (`tokens`, `memory`) on the cache status, new
  `PromptCacheReuseDecision.restoreCheckpoint(prefixLength:)` (internal). The app's own reuse mirror
  (`MLXPromptCacheReuse`) is unaffected: it is app-owned and never sees the upstream enum.
- **Rotating cache with a rewind reserve attends in place (#727).** `RotatingKVCache` now conforms to
  `KVCacheAttentionProtocol`. A one-token write with a reserve no longer copies the window every step (granite
  8B: decode 8.8 → 11.5 tok/s). This only applies with `kvCache.rewind`, which the app never sets. Without a
  reserve the output is byte-identical.
- **Gemma 4 bidirectional image attention on a warm cache (#813).** On the "vision" bidirectional variants (31B,
  26B-A4B, 12B), image tokens prefilled onto a warm cache now attend bidirectionally, as on a cold one. Our
  `gemma-4-e2b-it-4bit` row does not use bidirectional vision attention.
- **Per-row rotary positions and attention scaling (#773, #772).** Every LLM and VLM model now applies RoPE through
  `applyRotaryPosition` with per-row offsets, and Gemma 2 masks each batch row correctly. For our batch-1 decode
  the result should be identical (R4).
- **Activations stay in the model dtype:** GPT-OSS SwiGLU clip (#792), DeepSeek-V3 MoE output (#793).

### New models
- **DiffusionGemma (#352, #809):** block-diffusion text and VLM (`diffusion_gemma`, 26B-A4B mxfp4). It has its own
  `BlockDiffusionTokenIterator` and `BlockDiffusionParameters` (`GenerateParameters.diffusion`). Autoregressive
  generation throws `GenerateError.unsupportedAutoregressiveGeneration`. It is too large for the catalogue.
- **Hadamard-rotated ternary checkpoints (#630, #835):** `model_type: prism_hadamard_qwen35` (base `qwen3_5`),
  registered in both MLXLLM and MLXVLM. `HadamardQuantized.swift` adds `SignedBlockHadamard`,
  `HadamardQuantizedLinear` / `Embedding`, a manifest and a checkpoint policy; #835 fuses the rotation into one
  Metal kernel. Ternary Bonsai 2 (2B / 4B / 9B / 27B) and 2.5 (27B) use it. Without it these weights load and
  decode nonsense. The fork's Prism patch (bits=1 allow-list in `Load.swift`) is separate and unchanged.
- **LFM3 text rework (#756):** the backbone moved to `MLXLMCommon/Models/LFM3.swift` for a future VLM wrapper.
  `LFM3Model.validate(tokenizer:)` throws `LFM3TokenizerError.incompatible` when the tokenizer splits its probe
  strings wrongly. `lfm3_vl` / `lfm3_omni` / `lfm3_audio` are still not registered.

### New capabilities / API
- `LanguageModel.validate(tokenizer:) throws` (default no-op), called by every factory after load.
- `LMModelCapabilities` (`.blockDiffusion`), `BlockDiffusionLanguageModel`, `GenerateError` (6 cases).
- `GenerateTokenLogProbability.entropy` (#822): full-vocabulary entropy next to the token log probabilities.
- `ChatSession.interrupt(response:)` and `GenerateStopReason.interrupted` (#798). Steering now ends a step at the
  next safe point, also inside a thought. The app has no exhaustive switch over `GenerateStopReason`.
- `LogitProcessor.removingAll(where:)`, `SequentialLogitProcessor`. Guided generation takes the caller's sampler and
  logit processor (#733, MLXGuidedGeneration only).
- `ReasoningConfig.declaringBudgetTransition(_:)`, `QwenReasoningProtocol.qwen35`, `OnyxReasoningProtocol.glimmer`
  (#734). Qwen 3.5 models now report `.qwen35`, which has the same delimiters as `.tagged` and adds `.immediate` as
  the hard-budget transition. The app sets no reasoning budget, so its reasoning stream does not change.
- `KVCache.currentKeyValues()` on every cache type (needed by DiffusionGemma).
- LoRA/DoRA refuse layers the adapter cannot reproduce (#800/#803).

### Correctness fixes
- Qwen XML tool calls: a `<parameter=` at the start of a line closes a parameter left open, so every argument is
  kept (#812). A well-formed call to an undeclared tool is now rejected as `undeclaredTool` with its name instead
  of `malformedSyntax`. Our Qwen 3.5 rows use this scanner.
- Null tool-call arguments render in chat history (#780): swift-jinja threw on `NSNull`. This fixes the
  `Chat.Message` path, which our VLM replay uses. The app's text path builds its own dicts (see Opportunities).
- PythonLiteralParser reads `r` / `u` prefixes and adjacent string literals (#799).
- QwenVL `targetSize` matches Python `smart_resize` (half-to-even rounding, aspect check, clamp), and GLM-OCR
  scales up images under 28 px instead of throwing (#764). GLM-OCR counts the temporal patch in the pixel budget
  (#783). Qwen2-VL vision attention stays inside each image (#755). Idefics3/SmolVLM2 validate image inputs (#817).
- LFM2-MoE picks experts in mlx-lm's order (#830); this changes bf16 rounding on `LFM2.5-8B-A1B-MLX-4bit`.
- DeepSeek-V3 MoE gate matches mlx-lm (#795). Mamba2 `segsum` batch mask fixed for B > 1 (#829).

### Build / toolchain
- No toolchain floor moved. #835 adds a runtime-compiled Metal kernel (`SignedBlockHadamard`), reached only by
  Hadamard checkpoints.

### Tests
- New suites: ChatSessionCheckpoint, KVCacheCheckpoint, PromptCheckpointNumerics, RotatingKVCacheRewind,
  Gemma4WarmImagePrefill, RoPEApplication, LLMRowPosition, HadamardQuantized, LFM3 / LFM3Reference, DiffusionGemma,
  ToolCallId. Integration tests share one `TestModelManager` (#760; `evictLLM` is gone from
  IntegrationTestHelpers, and the app does not use it).

---

## Fork-local work this cycle

### Conflicts and fork patches (P3)
| File | Resolution |
|---|---|
| `MLXLMCommon/ChatSession.swift` | Only conflict. Took upstream's combined case `.trimToCommonPrefix(let prefixLength, _), .restoreCheckpoint(let prefixLength)` with the fork's `input = reducedInput(from: prefixLength)` (2026-08-24 patch: a VLM `[1, N]` prompt must stay 2-D, else `Qwen3VL.getRopeIndex` aborts). Upstream's checkpoint restore above it is untouched. Tagged `wangqi modified 2026-11-27`. |

- **`.trimToCommonPrefixMainOnly`** (the MTP / draft path) still builds a 1-D input, as at OLD. Decided: leave it,
  since no VLM has a draft model today (R5).
- **Hot spots checked:** Hadamard/PrismML — one rotation path only (the fork carries no rotation code; TurboQuant's
  Hadamard is KV rotation). `chunkedVLMPrefill` — still no callers. Tool calls — `fallbackParser` intact through
  `TokenLoopHandler`, both `Evaluate` call sites and `ToolCallProcessor`; #812's `ToolCallIntent` refactor merged
  around the fork blocks. LFM2VL fork markers (6) intact. KV caches — upstream-owned, no fork markers.
- `wangqi modified` inventory: 26 files / 87 marks at `d438d5a` → 26 files / 88 marks now (+1, the ChatSession
  resolution). No mark dropped, no fork-patched file deleted or renamed upstream.

### Dependency reconciliation (P4)
No move. Upstream `Package.swift` is unchanged. `swift build` is green, and the Mac app resolves with no GitHub
mlx-swift (P5).

### App consumers (P7)
- **Removed / renamed public symbols:** `IntegrationTestHelpers.evictLLM` (not used by the app);
  `LMModelCapabilities` is new (#352 renamed it inside its own branch; the app's
  `LanguageModelCapabilities` reference in `AIChatModelApple` is Apple's FoundationModels type). No app or test
  file references any changed symbol.
- **Changed signatures:** `GenerateTokenLogProbability.init` gained `entropy:` with a default;
  `KVCacheStatus` gained `checkpoint:` with a default; `GenerateParameters` gained a `diffusion:` overload that
  needs the label, so the app's existing `GenerateParameters(...)` calls do not become ambiguous. The fork-local
  `generateRecordingTokens(...)` signature is unchanged.
- **New enum cases:** `GenerateStopReason.interrupted` — the app matches no `GenerateStopReason`.
- **Defaults that changed under us:** none the app relies on. No rewind reserve is set (#727), no reasoning budget
  (#734), and `ChatSession` is not used (#716, #798).
- **Other consumers:** `thirdparty/mlx-audio-swift` does not depend on this package (it only names MLXLMCommon in a
  comment). `libs/imagegen/` and `libs/audio/mlxaudio/` use mlx-swift only, and mlx-swift did not move.
  `ai/tool/parser/` does not import MLXLMCommon.

---

## iOS / On-Device Impact Summary

| Area | Effect on iOS |
|------|---------------|
| App generation path | Unchanged API: `generateRecordingTokens` + app-owned prompt-cache reuse. |
| Qwen 3.5 rows (3) | Tool calls with an unclosed `<parameter=` now keep every argument (#812). Image sizes follow Python rounding (#764). |
| GLM-OCR | Small images scale up instead of throwing (#764); pixel budget counts the temporal patch (#783). OCR output may change. |
| LFM3-1.7B-MLX-4bit | New code path and a load-time tokenizer check (R2). |
| LFM2.5-8B-A1B (MoE) | Expert-sum order changed (#830); slight bf16 drift. |
| All MLX rows | RoPE now goes through per-row `applyRotaryPosition` (#773); batch-1 output should not change (R4). |
| Ternary Bonsai 2 (2B / 4B) | Now loadable (`prism_hadamard_qwen35`); not in the catalogue (P8 candidates). |
| Background / ANE | Nothing. MLX still needs the GPU. |

---

## Risk Assessment — **6 identified risks** (2 medium, 4 low)

### R1 — `.restoreCheckpoint` multi-turn VLM path keeps a 2-D prompt (MEDIUM)
The fork resolution makes the new restore case use `reducedInput(from:)` so a VLM `[1, N]` prompt stays 2-D. Unit
coverage is scripted 1-D models, so a real VLM restore is untested. Only `ChatSession` users reach it; the app does not.
*Verify:* done in P7: `swift test --filter "ChatSessionCheckpointTests|PromptCacheReusePolicyTests|KVCacheCheckpointTests|PromptCheckpointNumericsTests|LFM3Tests"`, 55 XCTest + 30 Swift Testing passed
(`run-20261127/mlx/p7-swift-test.log`). Still to do: one live `ChatSession` two-turn chat on a Qwen3-VL or Qwen3.5 VLM
with an image on turn 1 and a thinking-template turn 2 (it diverges inside the reply). It must not abort in
`getRopeIndex`, and turn 2 must report cached prompt tokens > 0.

### R2 — LFM3 load-time tokenizer validation (MEDIUM)
`LFM3Model.validate(tokenizer:)` now throws `incompatible` if swift-transformers splits `.reduce` or `line.\r\nThis`
differently from the reference (ignore_merges). If our tokenizer build fails the probe, `LFM3-1.7B-MLX-4bit`
stops loading, where at OLD it loaded.
*Verify:* the P10 generate, tool-call and reasoning sweeps must load `LFM3-1.7B-MLX-4bit` (baseline p1: generate
26/0/0). A load error naming `LFM3TokenizerError` means the tokenizer, not the model, is wrong.

### R3 — Qwen XML scanner change on Qwen 3.5 tool calls (LOW)
#812 ends a parameter value at a line-leading `<parameter=`. A value that legitimately starts a line with
`<parameter=` would now be split. Undeclared calls are now rejected as `undeclaredTool`, which the app only logs.
*Verify:* P10 tool-call sweep on `Qwen3.5-0.8B/2B/4B-MLX-4bit`; compare with baseline p1 (tool-call 18/0/2 macOS).

### R4 — Per-row RoPE rewrite across all models (LOW)
#773 changes how every model applies rotary positions (including M-RoPE in Qwen2/2.5-VL and the Mistral3 text
scaling). Batch-1 output should match; a mistake would show as incoherent text on one family.
*Verify:* P10 generate sweep on every MLX row versus baseline p1; judge by reply quality.

### R5 — `.trimToCommonPrefixMainOnly` still builds a 1-D input (LOW, decision taken)
A VLM with a draft or MTP model that trims through this case would abort in `getRopeIndex`.
*Verify:* only reachable with a VLM plus a draft model through `ChatSession` (none today). When one is added, switch
the case to `reducedInput(from:)` and run a two-turn image chat with speculation on.

### R6 — Numeric drift: LFM2-MoE (#830), GLM-OCR (#764, #783), Qwen VL image sizes (#764) (LOW)
Intended changes, but the outputs differ from the 20261113 baseline.
*Verify:* in the P10 sweeps, judge `LFM2.5-8B-A1B-MLX-4bit`, `GLM-OCR-4bit-mlx` and the Qwen 3.5 rows by reply
quality, not by an exact match with the old output.

---

## New models (≤ 4B)

| Model (HF repo) | Size | License | Note |
|---|---|---|---|
| `prism-ml/Ternary-Bonsai-2-4B-mlx-2bit` (`prism_hadamard_qwen35`, image-text-to-text) | 1.95 GB | Apache-2.0 | Candidate. It replaces the Ternary-Bonsai-4B row's family and is a VLM. 2-bit, not 4-bit. |
| `prism-ml/Ternary-Bonsai-2-2B-mlx-2bit` (same) | 1.21 GB | Apache-2.0 | Candidate, same family. |
| DiffusionGemma 26B-A4B, Ternary Bonsai 2 9B / 27B, 2.5 27B | > 4B | — | Out of target. |
| `LiquidAI/LFM3-VL-2B-MLX-4bit`, `LFM3-Omni-2B-MLX-4bit`, `LFM3-Audio-2B-MLX-4bit` | 1.6–2.1 GB | LFM 1.0 | Still not registered upstream (#756 is text only). |

---

## Verification

- P3 quick gate: `swift build` OK; `ToolTests|TokenStreamDecoder|ChatTests` 130 passed (2 known issues, present at OLD).
- P7: checkpoint / prompt-cache / LFM3 fork suites passed (R1 above).
- P5: Mac app build green against the merged fork. iOS build, unit suites and P10 sweeps: run by the coordinator.

## Opportunities (not built)

| Upstream feature | Consumer that would use it | Value |
|---|---|---|
| `Value.templateValue` null handling (#780) | `AIChatModelMLX.assembledToMLXDict` (text path): `FunctionCall.argumentsObject` comes from `JSONSerialization`, so a `null` argument reaches swift-jinja as `NSNull` | Same crash upstream fixed: once a tool call with a null argument is in history, every later text-path prompt fails to render. Map `NSNull` to `Optional.none` before building the dict. Pre-existing, not caused by this merge. |
| Ternary Bonsai 2 (Hadamard) | Catalogue (P8), `AIChatModelMLX` VLM path | A 1.2–2 GB ternary Qwen 3.5 VLM on iPhone. |
| `GenerateTokenLogProbability.entropy` (#822) | Laya / confidence displays | Per-token uncertainty from local models without a second pass. |
| Prompt checkpoint (#716) | `AIChatModelMLX.applyPromptCacheReuse` (it rebuilds when a hybrid or wrapped cache cannot trim) | Cache reuse after a thinking-template divergence on Qwen 3.5 / LFM rows. Needs `ChatSession` or an app port of the checkpoint. |
| `ChatSession.interrupt` + safe-point steering (#798) | Chat input while a local reply streams | Redirect a thinking model mid-thought. Requires `ChatSession`. |
| Rotating-cache rewind reserve, now cheap (#727) | `AIChatModelMLX` if a KV capacity is ever introduced | Bounded KV memory that keeps prompt-cache reuse. |
| DiffusionGemma / block diffusion | none at ≤ 4B | Watch for a small checkpoint. |

---

## Follow-ups
1. Build both schemes (`AIAssistant` iOS, `AIAssistantMac`). No app source changed in this upgrade.
2. Unit suites: `MLXFinalStatsTests`, `MLXKVCacheEstimateTests`, `MLXMemoryBudgetTests`, `MLXPromptCacheReuseTests`,
   `MLXAssistantReplayTests`, `MLXReasoningStreamTests`, `AppToolCallParserBridgeTests`, `MLXBrokenQuantConfigTests`.
3. Mac regression sweeps on all MLX rows; R2 (LFM3 loads), R3, R4 and R6 are judged there.
4. P8: decide on `Ternary-Bonsai-2-2B/4B-mlx-2bit`. Update `helper/docs/mlx-swift.md` (current version, the
   ChatSession resolution, `prism_hadamard_qwen35`) and `LocalModelEngineInfo.mlxSwiftInfo`.
