// Copyright © 2025 Apple Inc.

import Foundation

/// Processes generated text to detect and extract tool calls during streaming generation.
///
/// `ToolCallProcessor` handles the streaming detection of tool calls in model output,
/// buffering partial content and extracting complete tool calls when detected.
///
/// Example:
/// ```swift
/// let processor = ToolCallProcessor(format: .lfm2)
/// for chunk in generatedChunks {
///     if let text = processor.processChunk(chunk) {
///         // Regular text to display
///         print(text)
///     }
/// }
/// // After generation completes:
/// for toolCall in processor.toolCalls {
///     // Handle extracted tool calls
///     print(toolCall.function.name)
/// }
/// ```
public class ToolCallProcessor {

    /// An ordered item emitted while processing generated output.
    public enum Output: Sendable, Equatable {
        case response(String)
        case toolCall(ToolCall)
        case rejectedToolCall(RejectedToolCall)
    }

    // MARK: - Properties

    private let validationPolicy: ToolCallValidationPolicy
    private let format: ToolCallFormat
    private let parser: any ToolCallParser
    // Bridge app-level fallback parser (ToolCallParserChain); tried after primary parse fails
    // wangqi modified 2026-03-10
    private let fallbackParser: (any ToolCallParser)?
    private let tools: [[String: any Sendable]]?
    private let allowedToolNames: Set<String>?
    private let supportsBareJSONFallback: Bool
    private let namedJSONScanner: NamedJSONCallScanner?
    private var recoveryScanner: TextToolCallRecoveryScanner?
    private let maxJSONFallbackBufferLength = 32_768
    private let maximumToolCallBufferByteCount = 65_536
    private let jsonObjectScanner = JSONLeadingObjectScanner(startCharacter: "{")
    private var state = State.normal
    private var toolCallBuffer = ""
    private var hasExplicitInlineMarker = false
    private var emittedToolCallIDs: Set<String> = []
    private var orderedOutputQueue: [Output] = []
    private var orderedOutputEnabled = false

    // wangqi modified 2026-04-13, hold conditions narrowed 2026-09-18.
    // Buffer for .normal-state output held back until we can confirm it is not a tool call.
    // This lets us suppress the JSON emitted by models whose <|tool_call_start|> special token
    // decodes to "" so the content arrives before <|tool_call_end|> without a visible start tag.
    // Only a chunk opening with `{` or `[` starts a hold; it ends when a newline appears in a
    // `[`-opening buffer, when the buffer exceeds the threshold, when a start-tag scan reaches a
    // verdict, or at EOS. Every one of those paths emits the text — it is never dropped.
    private var pendingOutput: String = ""
    private let pendingOutputFlushThreshold = 512

    /// The tool calls extracted during processing.
    public var toolCalls: [ToolCall] = []

    /// Tool-call-shaped outputs that were parsed incompletely, were malformed,
    /// or failed authorization.
    public private(set) var rejectedToolCalls: [RejectedToolCall] = []

    /// Total rejected calls observed by this processor, including drained calls.
    public private(set) var rejectedToolCallCount = 0

    /// Provenance for every call produced by cross-dialect recovery, in source
    /// order. Calls produced by the selected native parser are not included.
    public private(set) var recoveryEvents: [ToolCallRecoveryEvent] = []

    /// Total calls promoted by cross-dialect recovery, including events that
    /// have already been drained by a diagnostic consumer.
    public private(set) var recoveredToolCallCount = 0

    // MARK: - State Enum

    private enum State {
        case normal
        case potentialToolCall
        case collectingToolCall
        case collectingJSONToolCall
        /// An oversized explicit attempt is ignored until EOS. Resuming in the
        /// middle of its syntax could turn argument data into a new call.
        case quarantiningOversizedToolCall
    }

    private enum TaggedStartMode {
        case none
        case tagged
        case bareJSON
    }

    // MARK: - Initialization

    /// Initialize with a specific tool call format.
    /// - Parameters:
    ///   - format: The tool call format to use (defaults to `.json` for standard JSON format)
    ///   - tools: Optional tool schemas for type-aware parsing and authorization.
    ///     `nil` accepts any parsed function name; a supplied array, including
    ///     an empty one, authorizes only the names it declares.
    ///     A nonempty declaration also enables bounded cross-dialect recovery;
    ///     only an exactly declared function name can be promoted by recovery.
    ///   - fallbackParser: Optional fallback parser tried when the primary parse returns nil.
    ///     Fork-local, and orthogonal to `toolCallPolicy`: recovery heals a foreign *dialect*
    ///     upstream knows about, while this heals a syntax only the app knows about.
    ///     wangqi modified 2026-03-10 / re-merged 2026-09-18.
    ///   - toolCallPolicy: Recovery and validation rules. Defaults to conservative
    ///     recovery and permissive schema validation; tool-name authorization always applies.
    public init(
        format: ToolCallFormat = .json,
        tools: [[String: any Sendable]]? = nil,
        fallbackParser: (any ToolCallParser)? = nil,
        toolCallPolicy: ToolCallPolicy = .init()
    ) {
        self.validationPolicy = toolCallPolicy.validation
        self.format = format
        self.parser = format.createParser()
        self.tools = tools
        // wangqi modified 2026-03-10
        self.fallbackParser = fallbackParser
        self.allowedToolNames = tools.map { tools in
            Set(
                tools.compactMap { tool in
                    (tool["function"] as? [String: any Sendable])?["name"] as? String
                })
        }
        self.supportsBareJSONFallback = parser.supportsBareJSON
        self.namedJSONScanner =
            parser.supportsMarkerlessNamedJSON
            ? allowedToolNames.flatMap(NamedJSONCallScanner.init(toolNames:)) : nil
        self.recoveryScanner = TextToolCallRecoveryScanner(
            primaryFormat: format,
            policy: toolCallPolicy.recovery,
            tools: tools,
            allowedToolNames: self.allowedToolNames)
    }

    // MARK: - Computed Properties

    var canEndForSteering: Bool {
        state == .normal && toolCallBuffer.isEmpty && orderedOutputQueue.isEmpty
            && toolCalls.isEmpty && rejectedToolCallCount == 0
            && (recoveryScanner?.canEndForSteering ?? true)
    }

    /// Whether this processor uses inline format (no start tag).
    private var isInlineFormat: Bool {
        parser.startTag == nil
    }

    /// The first character of the start tag for quick detection.
    private var startTagFirstChar: Character? {
        parser.startTag?.first
    }

    /// True while `toolCallBuffer` is a PROPER prefix of the start tag: the one window in which
    /// `scanTaggedStart` emits nothing and reaches no verdict. pendingOutput may stay held only
    /// inside it. Everywhere else the scanner either emits the buffer as ordinary text or
    /// confirms a call, and text held from earlier chunks precedes both, so it has to go out
    /// first. wangqi modified 2026-09-18.
    private func toolCallBufferIsAmbiguousStart(_ startTag: String) -> Bool {
        toolCallBuffer.count < startTag.count && startTag.hasPrefix(toolCallBuffer)
    }

    /// Whether the selected format frames calls with `<tool_call>` tags and
    /// therefore closes frames only after a structurally complete payload.
    private var usesStructuralToolCallFrame: Bool {
        parser.startTag == ToolCallFrameScanner.startTag
            && parser.endTag == ToolCallFrameScanner.endTag
    }

    // MARK: - Public Methods

    /// Process a generated text chunk and extract any tool call content.
    /// - Parameter chunk: The text chunk to process
    /// - Returns: Regular text that should be displayed (non-tool call content), or `nil` if buffering
    public func processChunk(_ chunk: String) -> String? {
        guard recoveryScanner != nil else {
            return processNativeChunk(chunk)
        }
        if recoveryScanner!.consumeIfPassThrough(chunk) {
            // wangqi modified 2026-09-18: a tagged-only format buffers .normal text in
            // pendingOutput (the LFM2.5-VL invisible-start-tag case), so its text must reach
            // processTaggedChunk even when recovery hands the chunk straight back. Emitting it
            // here would leak the part of a tool-call body that happens to carry none of the
            // scanner's interesting bytes. Formats that accept bare JSON, and inline formats,
            // never buffer and keep upstream's fast path.
            let buffersNormalText = !isInlineFormat && !supportsBareJSONFallback
            if state == .normal, !buffersNormalText,
                isInlineFormat || startTagFirstChar == "<" || startTagFirstChar == "["
            {
                recordResponse(chunk)
                return chunk
            }
            return processNativeChunk(chunk)
        }

        let recovered = recoveryScanner!.process(chunk)
        return processRecoveryOutputs(recovered)
    }

    /// Sends text not claimed by recovery through the selected native parser.
    private func processNativeChunk(_ chunk: String) -> String? {
        if state == .normal, let match = namedJSONCall(opening: chunk) {
            appendToolCall(match.call, rawText: String(chunk[..<match.end]))
            // The lexer already classified this text; do not lex it again.
            return match.end == chunk.endIndex
                ? nil : processNativeChunk(String(chunk[match.end...]))
        }
        if isInlineFormat {
            return processInlineChunk(chunk)
        }
        return processTaggedChunk(chunk)
    }

    /// A markerless `name\n{json}` call at the start of `chunk`, with the
    /// index where it ends.
    ///
    /// The recovery lexer holds such a candidate until its arguments object
    /// closes and then delivers it whole, so no buffering happens here. The
    /// scanner exists only with declared tools, which also means the lexer
    /// exists, so every chunk seen here has already been lexed.
    private func namedJSONCall(opening chunk: String) -> (call: ToolCall, end: String.Index)? {
        guard let namedJSONScanner,
            case .complete(_, let arguments) = namedJSONScanner.scan(chunk[...]),
            let call = parser.parse(content: String(chunk[..<arguments.endIndex]), tools: tools)
        else { return nil }
        return (call, arguments.endIndex)
    }

    /// Processes a generated chunk and removes its output in source order.
    ///
    /// Tool protocol syntax that does not parse as a call is not emitted as a
    /// response. Use this streaming operation when tool calls and response text
    /// must retain their relative order. Do not mix this API with `processChunk`,
    /// `processEOS`, or `drainToolCalls()` on the same processor instance.
    public func processChunkOutputs(_ chunk: String) -> [Output] {
        orderedOutputEnabled = true
        let outputCount = orderedOutputQueue.count
        let visible = processChunk(chunk)
        if orderedOutputQueue.count == outputCount, let visible {
            recordResponse(sanitizingProtocol: visible)
        }
        _ = drainToolCalls()
        _ = drainRejectedToolCalls()
        return drainOrderedOutputs()
    }

    /// Removes and returns every parsed call in parse order.
    /// A second call returns an empty array until more chunks are processed.
    public func drainToolCalls() -> [ToolCall] {
        guard !toolCalls.isEmpty else { return [] }
        let drained = toolCalls
        toolCalls.removeAll(keepingCapacity: true)
        return drained
    }

    /// Removes and returns every rejected call in source order.
    /// A second call returns an empty array until more rejections are observed.
    public func drainRejectedToolCalls() -> [RejectedToolCall] {
        guard !rejectedToolCalls.isEmpty else { return [] }
        let drained = rejectedToolCalls
        rejectedToolCalls.removeAll(keepingCapacity: true)
        return drained
    }

    /// Removes and returns every cross-dialect recovery event in source order.
    /// A second call returns an empty array until more calls are recovered.
    public func drainRecoveryEvents() -> [ToolCallRecoveryEvent] {
        guard !recoveryEvents.isEmpty else { return [] }
        let drained = recoveryEvents
        recoveryEvents.removeAll(keepingCapacity: true)
        return drained
    }

    /// Process end-of-sequence, parsing any buffered content as tool call(s).
    ///
    /// Call this when generation ends (e.g., on EOS token) to handle formats
    /// whose end tag is never delivered as text (e.g., Mistral where `</s>`
    /// is intercepted at the token ID level).
    ///
    /// For formats with end tags that appear in the text stream, the buffer
    /// will already be empty at generation end, making this a no-op.
    public func processEOS() {
        _ = processEOS(returnBufferedText: false)
    }

    /// Process end-of-sequence and optionally return residual buffered text.
    ///
    /// Use this overload when callers need to preserve non-tool trailing content
    /// that remained buffered until generation end.
    ///
    /// - Parameter returnBufferedText: When `true`, returns residual text if no
    ///   tool call was parsed from the buffered content.
    /// - Returns: Residual buffered text that should be emitted as regular output,
    ///   or `nil` when the buffer was fully parsed as tool call content (or when
    ///   `returnBufferedText` is `false`).
    @discardableResult
    public func processEOS(returnBufferedText: Bool = true) -> String? {
        let recoveredText = finishRecoveryStream()
        // wangqi modified 2026-09-18: the legacy EOS entry point has to drain pendingOutput as
        // well. The fork's 2026-08-31 re-thread wired the drain only into processEOSOutputs,
        // which is the path the app takes, so nothing noticed that a processChunk/processEOS
        // consumer loses every .normal chunk still held back at end of stream. Upstream's
        // ToolCallProcessorStreamingTests exercise exactly that pair.
        //
        // Order: after the recovery drain (it can add to pendingOutput via processNativeChunk)
        // and before the native EOS parse, whose buffer always holds text that arrived later.
        var pending = flushPendingOutput()
        if !returnBufferedText { pending = nil }
        return combine(
            combine(recoveredText, pending),
            processNativeEOS(returnBufferedText: returnBufferedText))
    }

    private func processNativeEOS(returnBufferedText: Bool) -> String? {
        if state == .quarantiningOversizedToolCall {
            state = .normal
            toolCallBuffer = ""
            hasExplicitInlineMarker = false
            return nil
        }
        guard
            state == .collectingToolCall || state == .potentialToolCall
                || state == .collectingJSONToolCall
        else { return nil }
        guard !toolCallBuffer.isEmpty else {
            state = .normal
            hasExplicitInlineMarker = false
            return nil
        }

        let buffered = toolCallBuffer
        let terminalState = state
        var parsedCalls = parser.parseEOS(buffered, tools: tools)
        let usedRecovery = parsedCalls.isEmpty
        if parsedCalls.isEmpty {
            parsedCalls = recoveryScanner?.recoverEOSPayloads(buffered) ?? []
        }
        let acceptedCalls = appendToolCalls(parsedCalls, rawText: buffered)
        if usedRecovery {
            collectRecoveryEvents(acceptedCandidates: acceptedCalls)
        }

        let didReject: Bool
        if parsedCalls.isEmpty,
            let intent = residualRejection(
                buffered, state: terminalState, explicitInlineMarker: hasExplicitInlineMarker)
        {
            appendRejectedToolCall(intent, rawText: buffered)
            didReject = true
        } else {
            didReject = false
        }

        toolCallBuffer = ""
        state = .normal
        hasExplicitInlineMarker = false

        return returnBufferedText && parsedCalls.isEmpty && !didReject ? buffered : nil
    }

    // wangqi modified 2026-04-13
    /// Flush any text buffered in pendingOutput as regular (non-tool-call) content.
    /// Call this at EOS so buffered normal text is not silently dropped.
    public func flushPendingOutput() -> String? {
        guard !pendingOutput.isEmpty else { return nil }
        let flushed = pendingOutput
        pendingOutput = ""
        return flushed
    }

    /// Finishes processing and removes residual output in source order.
    ///
    /// This preserves non-tool text following EOS-delimited calls. Do not mix
    /// this API with the legacy processing and draining APIs.
    public func processEOSOutputs() -> [Output] {
        orderedOutputEnabled = true
        // wangqi modified 2026-04-13 / re-threaded onto upstream's ordered-output EOS API
        // 2026-08-31, re-merged 2026-09-18. pendingOutput holds normal-state text that never met
        // a flush condition — no newline, and under the size threshold. It precedes anything the
        // EOS parse produces, so it is emitted first, and it is carried outside the ordered
        // queue because the format-specific branches below clear that queue wholesale.
        //
        // finishRecoveryStream() runs FIRST: draining the recovery scanner replays its residual
        // text through processNativeChunk, which can append to pendingOutput. Flushing before
        // that drain would strand whatever the drain adds.
        _ = finishRecoveryStream()
        let pendingPrefix: [Output] = flushPendingOutput().map { [.response($0)] } ?? []

        if format == .mistral, let outputs = processMistralEOSOutputs() {
            orderedOutputQueue.removeAll(keepingCapacity: true)
            return pendingPrefix + outputs
        }
        if format == .lfm2, let outputs = processLFM2EOSOutputs() {
            orderedOutputQueue.removeAll(keepingCapacity: true)
            return pendingPrefix + outputs
        }

        let outputCount = orderedOutputQueue.count
        let visible = processNativeEOS(returnBufferedText: true)
        if orderedOutputQueue.count == outputCount, let visible {
            recordEOSResidual(visible)
        }
        _ = drainToolCalls()
        _ = drainRejectedToolCalls()
        return pendingPrefix + drainOrderedOutputs()
    }

    private func processRecoveryOutputs(_ outputs: [TextToolCallRecoveryScanner.Output])
        -> String?
    {
        var visible: String?
        var acceptedCandidates: [Bool] = []
        for output in outputs {
            switch output {
            case .text(let text):
                visible = combine(visible, processNativeChunk(text))
            case .protectedText(let text):
                // The recovery lexer has already classified this as inert
                // response data. Routing it through the native parser would
                // reopen the trust boundary and allow calls hidden in
                // reasoning, code, or JSON strings to execute.
                recordResponse(text)
                visible = combine(visible, text)
            case .toolCall(let call, let rawText):
                acceptedCandidates.append(appendToolCall(call, rawText: rawText))
            case .rejected(let rawText, let reason, let toolName):
                appendRejectedToolCall(
                    reason: reason,
                    rawText: rawText,
                    toolName: toolName,
                    detail: reason.diagnosticDetail)
            }
        }
        collectRecoveryEvents(acceptedCandidates: acceptedCandidates)
        return visible
    }

    /// Moves provenance for executable promotions into the public log.
    /// Candidates rejected by the common authorization/schema boundary are
    /// rejection telemetry, not successful recoveries.
    private func collectRecoveryEvents(acceptedCandidates: [Bool]) {
        guard let drained = recoveryScanner?.drainEvents(), !drained.isEmpty else { return }
        assert(drained.count == acceptedCandidates.count)
        let acceptedEvents = zip(drained, acceptedCandidates).compactMap { event, accepted in
            accepted ? event : nil
        }
        recoveredToolCallCount += acceptedEvents.count
        recoveryEvents.append(contentsOf: acceptedEvents)
    }

    private func finishRecoveryStream() -> String? {
        guard recoveryScanner != nil else { return nil }
        return processRecoveryOutputs(recoveryScanner!.finish())
    }

    // MARK: - Private Methods

    /// Process chunk for inline formats (no wrapper tags).
    ///
    /// Uses quote-aware JSON object scanning to detect when output looks like a JSON tool call.
    /// While the object is incomplete the content is buffered (returns `nil`)
    /// so partial JSON is never leaked to the UI.
    private func processInlineChunk(_ chunk: String) -> String? {
        switch state {
        case .normal:
            // Check if this chunk starts what looks like a JSON tool call
            if let braceIndex = chunk.firstIndex(of: "{") {
                let leading = String(chunk[..<braceIndex])
                let jsonPart = String(chunk[braceIndex...])
                toolCallBuffer = jsonPart
                state = .collectingToolCall
                hasExplicitInlineMarker =
                    hasExplicitInlineMarker || leading.contains("<|python_tag|>")
                let visibleLeading = cleanInlineLeading(leading)

                if let toolCall = parser.parse(content: toolCallBuffer, tools: tools) {
                    recordResponse(visibleLeading)
                    appendToolCall(toolCall, rawText: leading + toolCallBuffer)
                    toolCallBuffer = ""
                    state = .normal
                    hasExplicitInlineMarker = false
                    return visibleLeading.isEmpty ? nil : visibleLeading
                }

                // Still collecting — check if the first JSON object is complete (would mean parse
                // failed on complete JSON, so it's not a tool call)
                if jsonObjectScanner.splitLeadingObject(from: toolCallBuffer) != nil {
                    let buffered = toolCallBuffer
                    recordResponse(visibleLeading)
                    let rejected = rejectInlinePayloadIfNeeded(
                        buffered, explicitMarker: hasExplicitInlineMarker)
                    state = .normal
                    toolCallBuffer = ""
                    hasExplicitInlineMarker = false
                    let response = rejected ? visibleLeading : visibleLeading + buffered
                    if !rejected { recordResponse(buffered) }
                    return response
                }

                recordResponse(visibleLeading)
                return visibleLeading.isEmpty ? nil : visibleLeading
            }

            // No brace seen — pass through as regular text
            if chunk.contains("<|python_tag|>") {
                hasExplicitInlineMarker = true
            }
            recordResponse(sanitizingProtocol: chunk)
            return chunk

        case .potentialToolCall, .collectingToolCall, .collectingJSONToolCall:
            toolCallBuffer += chunk

            if toolCallBuffer.utf8.count > maximumToolCallBufferByteCount {
                rejectOversizedNativeBuffer()
                return nil
            }

            if let toolCall = parser.parse(content: toolCallBuffer, tools: tools) {
                appendToolCall(toolCall, rawText: toolCallBuffer)
                toolCallBuffer = ""
                state = .normal
                hasExplicitInlineMarker = false
                return nil
            }

            // If the object is complete but parse failed, this isn't a tool call — flush
            if jsonObjectScanner.splitLeadingObject(from: toolCallBuffer) != nil {
                let buffered = toolCallBuffer
                let rejected = rejectInlinePayloadIfNeeded(
                    buffered, explicitMarker: hasExplicitInlineMarker)
                state = .normal
                toolCallBuffer = ""
                hasExplicitInlineMarker = false
                guard !rejected else { return nil }
                recordResponse(buffered)
                return buffered
            }

            // Still collecting
            return nil

        case .quarantiningOversizedToolCall:
            return nil
        }
    }

    private func recordResponse(_ text: String) {
        guard orderedOutputEnabled, !text.isEmpty else { return }
        orderedOutputQueue.append(.response(text))
    }

    private func recordResponse(sanitizingProtocol text: String) {
        recordResponse(stripProtocolSpans(from: text))
    }

    private func recordEOSResidual(_ text: String) {
        recordResponse(sanitizeEOSResidual(text))
    }

    private func drainOrderedOutputs() -> [Output] {
        let outputs = orderedOutputQueue
        orderedOutputQueue.removeAll(keepingCapacity: true)
        return outputs
    }

    private func stripProtocolSpans(from text: String) -> String {
        var result = text
        let tags =
            [parser.startTag, parser.endTag].compactMap { $0 }
            + (format == .llama3 ? ["<|python_tag|>"] : [])

        for tag in tags {
            while let range = result.range(of: tag) {
                if tag == parser.startTag,
                    let endTag = parser.endTag,
                    let end = result.range(of: endTag, range: range.upperBound ..< result.endIndex)
                {
                    result.removeSubrange(range.lowerBound ..< end.upperBound)
                } else {
                    result.removeSubrange(range)
                }
            }

            guard let first = tag.first else { continue }
            var index = result.startIndex
            while index < result.endIndex {
                guard result[index] == first else {
                    index = result.index(after: index)
                    continue
                }
                let suffix = result[index...]
                let matchCount = zip(suffix, tag).prefix { $0 == $1 }.count
                guard matchCount >= nearCompleteMatchLength(for: tag) else {
                    index = result.index(after: index)
                    continue
                }
                let markerEnd =
                    suffix.firstIndex(of: ">")
                    ?? suffix.firstIndex(of: "]")
                let removalEnd = markerEnd.map { result.index(after: $0) } ?? result.endIndex
                result.removeSubrange(index ..< removalEnd)
            }
        }
        return result
    }

    private func sanitizeEOSResidual(_ text: String) -> String {
        guard let startTag = parser.startTag else {
            return stripProtocolSpans(from: text)
        }

        var searchStart = text.startIndex
        while let startRange = text.range(of: startTag, range: searchStart ..< text.endIndex) {
            guard
                let endTag = parser.endTag,
                let endRange = text.range(
                    of: endTag, range: startRange.upperBound ..< text.endIndex)
            else {
                return stripProtocolSpans(from: String(text[..<startRange.lowerBound]))
            }
            searchStart = endRange.upperBound
        }
        return stripProtocolSpans(from: text)
    }

    private func nearCompleteMatchLength(for tag: String) -> Int {
        max(tag.count - 2, 1)
    }

    private func processMistralEOSOutputs() -> [Output]? {
        guard
            state == .collectingToolCall || state == .potentialToolCall
                || state == .collectingJSONToolCall,
            !toolCallBuffer.isEmpty
        else { return nil }

        let startTag = "[TOOL_CALLS]"
        var remaining = toolCallBuffer

        while remaining.hasPrefix(startTag) {
            guard let brace = remaining.firstIndex(of: "{") else {
                appendRejectedToolCall(
                    reason: .incompleteOutput,
                    rawText: remaining,
                    detail: RejectedToolCall.Reason.incompleteOutput.diagnosticDetail)
                remaining = ""
                break
            }
            let arguments = String(remaining[brace...])
            guard let split = jsonObjectScanner.splitLeadingObject(from: arguments) else {
                appendRejectedToolCall(
                    reason: .incompleteOutput,
                    rawText: remaining,
                    detail: RejectedToolCall.Reason.incompleteOutput.diagnosticDetail)
                remaining = ""
                break
            }

            let callEnd = remaining.index(brace, offsetBy: split.object.count)
            let callText = String(remaining[..<callEnd])
            if let call = parser.parse(content: callText, tools: tools)
                ?? recoveryScanner?.recoverCompletePayload(callText)
            {
                let accepted = appendToolCall(call, rawText: callText)
                collectRecoveryEvents(acceptedCandidates: [accepted])
            } else {
                appendRejectedToolCall(classifyCompletePayload(callText), rawText: callText)
            }
            remaining = split.trailing
        }

        toolCallBuffer = ""
        state = .normal

        if !remaining.isEmpty {
            recordEOSResidualOutputs(remaining)
        }
        _ = drainToolCalls()
        _ = drainRejectedToolCalls()
        return drainOrderedOutputs()
    }

    private func processLFM2EOSOutputs() -> [Output]? {
        guard
            state == .collectingToolCall || state == .potentialToolCall
                || state == .collectingJSONToolCall,
            !toolCallBuffer.isEmpty,
            let startTag = parser.startTag
        else { return nil }

        var remaining = toolCallBuffer

        while let startRange = remaining.range(of: startTag) {
            let responsePrefix = String(remaining[..<startRange.lowerBound])
            let callStart = startRange.upperBound
            recordEOSResidualOutputs(responsePrefix)
            guard let callEnd = balancedBracketEnd(in: remaining, from: callStart) else {
                appendRejectedToolCall(
                    reason: .incompleteOutput,
                    rawText: String(remaining[startRange.lowerBound...]),
                    detail: RejectedToolCall.Reason.incompleteOutput.diagnosticDetail)
                remaining = ""
                break
            }

            let callText = String(remaining[startRange.lowerBound ... callEnd])
            if let call = parser.parse(content: callText, tools: tools) {
                appendToolCall(call, rawText: callText)
            } else {
                appendRejectedToolCall(classifyCompletePayload(callText), rawText: callText)
            }
            remaining = String(remaining[remaining.index(after: callEnd)...])
        }

        toolCallBuffer = ""
        state = .normal

        if !remaining.isEmpty {
            recordEOSResidualOutputs(remaining)
        }
        _ = drainToolCalls()
        _ = drainRejectedToolCalls()
        return drainOrderedOutputs()
    }

    /// End of the bracketed call list beginning at `start`, ignoring brackets
    /// that appear inside quoted argument values.
    private func balancedBracketEnd(in text: String, from start: String.Index) -> String.Index? {
        let tail = text[start...]
        guard let open = Self.listScanner.firstTopLevelIndex(of: "[", in: tail) else { return nil }
        return Self.listScanner.endOfGroup(in: tail, openedAt: open)
    }

    private func recordEOSResidualOutputs(_ text: String) {
        guard let startTag = parser.startTag,
            let attempt = protocolMarkerAttempt(in: text, startTag: startTag),
            let range = text.range(of: attempt)
        else {
            recordResponse(sanitizeEOSResidual(text))
            return
        }

        recordResponse(sanitizeEOSResidual(String(text[..<range.lowerBound])))
        appendRejectedToolCall(
            reason: .malformedSyntax,
            rawText: attempt,
            detail: RejectedToolCall.Reason.malformedSyntax.diagnosticDetail)
        recordEOSResidualOutputs(String(text[range.upperBound...]))
    }

    private static let listScanner = StructuredTextScanner(quotes: ["'", "\""])

    /// Process chunk for tagged formats.
    private func processTaggedChunk(_ chunk: String) -> String? {
        guard let startTag = parser.startTag,
            let startChar = startTagFirstChar
        else {
            return chunk
        }

        let startMode =
            state == .normal
            ? taggedStartMode(in: chunk, startChar: startChar)
            : .none

        // wangqi modified 2026-04-13 (merged with upstream's ordered-output recording 2026-08-10)
        // In .normal state with no start indicator: for tagged-only formats, buffer instead of
        // emitting immediately. This detects the invisible-start-tag pattern used by LFM2.5-VL,
        // where <|tool_call_start|> decodes to "" and the JSON body arrives before
        // <|tool_call_end|>. We flush on newline (safe — tool call JSON has no bare newlines) or
        // when the buffer grows large enough to rule out being a short tool call prefix.
        // Bare-JSON-capable formats keep upstream's immediate emission (and bareJSON detection),
        // so the two features never interact.
        // Every emitting path calls recordResponse so callers on upstream's ordered-output API
        // see the same text, in source order, that the legacy return value carries.
        if state == .normal && startMode == .none {
            // Only a chunk that OPENS a payload starts the hold, and only `{` (JSON) or `[`
            // (Pythonic, LFM2) can open one. Ordinary prose is emitted immediately, exactly as
            // upstream does. wangqi modified 2026-09-18: the hold used to cover every .normal
            // chunk, which was invisible while chunks arrived straight from the detokenizer but
            // is not any more — upstream's recovery scanner splits a chunk at each signal
            // boundary, so "before <|tool_call_start|>[...]" now reaches here as a bare
            // "before " that the old rule withheld until EOS.
            let opensPayload =
                !pendingOutput.isEmpty
                || chunk.drop(while: { $0.isWhitespace }).first.map { $0 == "{" || $0 == "[" }
                    ?? false
            if supportsBareJSONFallback || !opensPayload {
                recordResponse(chunk)
                return chunk
            }
            pendingOutput += chunk
            // Don't flush JSON-starting buffers on newline: models like Ternary-Bonsai emit
            // JSON\n</tool_call> where the \n separates the JSON from the end tag, not a sign
            // that the buffer isn't a tool call. A `[`-opening buffer keeps the newline escape,
            // so a markdown link or list still streams at the end of its line.
            // wangqi modified 2026-04-19
            let mightBeToolCall = pendingOutput.hasPrefix("{")
            if (!mightBeToolCall && pendingOutput.contains("\n"))
                || pendingOutput.count >= pendingOutputFlushThreshold
            {
                let flushed = pendingOutput
                pendingOutput = ""
                recordResponse(flushed)
                return flushed
            }
            return nil
        }

        toolCallBuffer += chunk
        var leadingToken: String?
        var leadingTokenWasRecorded = false
        var enteredCollectingThisChunk = false

        switch state {
        case .normal:
            if startMode == .bareJSON {
                // Fallback for models that sporadically emit bare JSON tool calls.
                state = .collectingJSONToolCall

                leadingToken = separateToken(
                    from: &toolCallBuffer,
                    separator: String(jsonObjectScanner.startCharacter),
                    returnLeading: true
                )

                return processCollectingJSONToolCall(
                    startTag: startTag,
                    startChar: startChar,
                    leadingToken: leadingToken
                )
            }

            guard startMode == .tagged else {
                return chunk
            }

            // Change state to potential tagged tool call.
            state = .potentialToolCall

            leadingToken = separateToken(
                from: &toolCallBuffer, separator: String(startChar), returnLeading: true)

            fallthrough

        case .potentialToolCall:
            // wangqi modified 2026-04-13 (merged with upstream's ordered-output recording
            // 2026-08-10, upstream's rejected-call reporting 2026-08-31, and upstream's
            // scanTaggedStart scanner 2026-09-18). If the buffer starts with the END tag, the
            // model used an invisible start tag (e.g. <|tool_call_start|> decoded to ""). The
            // JSON content accumulated in pendingOutput; try parsing it as a tool call and
            // suppress the output if it succeeds. Checked ahead of scanTaggedStart because that
            // scanner treats the buffer as ordinary text once it disproves every opener, which
            // would emit the suppressed body as visible response.
            if let endTag = parser.endTag, toolCallBuffer.hasPrefix(endTag),
                !pendingOutput.isEmpty
            {
                state = .normal
                let buffer = toolCallBuffer
                toolCallBuffer = ""
                let content = pendingOutput
                pendingOutput = ""
                let trailing = String(buffer.dropFirst(endTag.count))
                if let toolCall = parser.parse(content: content, tools: tools)
                    ?? fallbackParser?.parse(content: content, tools: tools)
                {
                    // Record in source order: leading text, then the call, then the trailing
                    // text. appendToolCall (not toolCalls.append) so the call also reaches the
                    // ordered-output queue, gets its id normalized, and is authorization
                    // checked against allowedToolNames.
                    if !leadingTokenWasRecorded {
                        recordResponse(leadingToken ?? "")
                    }
                    appendToolCall(toolCall, rawText: content)
                    recordResponse(trailing)
                    let result = (leadingToken ?? "") + trailing
                    return result.isEmpty ? nil : result
                }
                // Parse failed — flush everything as plain text
                let response = (leadingToken ?? "") + content + buffer
                recordResponse(sanitizingProtocol: response)
                return response
            }

            // wangqi modified 2026-04-13 / re-merged 2026-09-18. pendingOutput stays held only
            // while the start tag is still ambiguous; once the scanner has a verdict the held
            // text is ordinary response that precedes whatever the verdict produces, so it is
            // folded into leadingToken here rather than left for EOS. The pre-2026-09-18 rule
            // held it past a CONFIRMED start tag too, which emitted text from before a call
            // after that call: upstream's ordered-output tests catch it as
            // `<note>hi</` + call + `note>after`.
            //
            // Like the branch above, this assumes an invisible-start-tag call's end tag arrives
            // as one chunk. It always does — it is a single special token — and the buffering
            // has relied on that since 2026-04-13.
            if !pendingOutput.isEmpty, !toolCallBufferIsAmbiguousStart(startTag) {
                let pending = pendingOutput
                pendingOutput = ""
                leadingToken = combine(pending, leadingToken)
            }

            leadingToken = scanTaggedStart(
                startTag: startTag, startChar: startChar, leadingToken: leadingToken)
            leadingTokenWasRecorded = true
            guard toolCallBuffer.hasPrefix(startTag) else { return leadingToken }
            state = .collectingToolCall
            enteredCollectingThisChunk = true
            fallthrough

        case .collectingToolCall:
            if toolCallBuffer.utf8.count > maximumToolCallBufferByteCount {
                if !leadingTokenWasRecorded { recordResponse(leadingToken ?? "") }
                rejectOversizedNativeBuffer()
                return leadingToken
            }

            guard let endTag = parser.endTag else {
                return leadingToken
            }

            // Only the text this chunk appended can complete the end tag: an
            // earlier occurrence was already in the buffer when the previous
            // chunk was scanned. Scanning the whole buffered call on every
            // chunk is quadratic in the call's length — seconds for a call of
            // ten thousand tokens. The chunk that completes the start tag
            // scans the whole buffer, which then holds at most the start tag
            // and that chunk.
            guard
                enteredCollectingThisChunk
                    || ToolCallFrameScanner.marker(
                        endTag, mayHaveArrivedIn: toolCallBuffer,
                        appendedByteCount: chunk.utf8.count)
            else { return leadingToken }

            // `<tool_call>` frames close only after a structurally complete
            // payload, so a literal close marker inside a JSON string argument
            // cannot truncate the frame and expose its suffix as new input.
            // Other dialects keep the first textual close their parsers use.
            let frameEnd =
                usesStructuralToolCallFrame
                ? ToolCallFrameScanner.frameEnd(in: toolCallBuffer)
                : toolCallBuffer.range(of: endTag).map(\.upperBound)

            if let frameEnd {
                let bufferedToolCall = String(toolCallBuffer[..<frameEnd])
                let trailingToken = String(toolCallBuffer[frameEnd...])

                // Parse the tool call using the parser, then the fork's fallbackParser when the
                // primary parse returns nil — wangqi modified 2026-03-10 (merged 2026-07-03,
                // re-merged onto upstream's ordered-output recording 2026-08-10). Matches the
                // sibling inline-parse site above at collectingText.
                if let toolCall = parser.parse(content: bufferedToolCall, tools: tools)
                    ?? fallbackParser?.parse(content: bufferedToolCall, tools: tools) {
                    if !leadingTokenWasRecorded {
                        recordResponse(leadingToken ?? "")
                    }
                    appendToolCall(toolCall, rawText: bufferedToolCall)
                    state = .normal
                    toolCallBuffer = ""

                    // If trailing content may contain another tool call, recurse.
                    if tokenCouldContainToolStart(trailingToken, startChar: startChar) {
                        return combine(leadingToken, processChunk(trailingToken))
                    }

                    // Otherwise, return trailing text if non-empty.
                    let trailingText = trailingToken.isEmpty ? nil : trailingToken
                    if let trailingText { recordResponse(trailingText) }
                    return combine(leadingToken, trailingText)
                }

                // The native parser owns its advertised syntax. Only after it
                // declines a complete payload do we try the cross-dialect
                // healer, preserving the native path and its performance.
                if let toolCall = recoveryScanner?.recoverCompletePayload(bufferedToolCall) {
                    if !leadingTokenWasRecorded {
                        recordResponse(leadingToken ?? "")
                    }
                    let accepted = appendToolCall(toolCall, rawText: bufferedToolCall)
                    collectRecoveryEvents(acceptedCandidates: [accepted])
                    state = .normal
                    toolCallBuffer = ""

                    if tokenCouldContainToolStart(trailingToken, startChar: startChar) {
                        return combine(leadingToken, processChunk(trailingToken))
                    }
                    if !trailingToken.isEmpty { recordResponse(trailingToken) }
                    return combine(leadingToken, trailingToken.isEmpty ? nil : trailingToken)
                }

                // A complete tagged payload is unambiguously intended as a tool
                // call. Report it rather than leaking protocol text as response.
                state = .normal
                toolCallBuffer = ""
                if !leadingTokenWasRecorded {
                    recordResponse(leadingToken ?? "")
                }
                appendRejectedToolCall(
                    classifyCompletePayload(bufferedToolCall), rawText: bufferedToolCall)
                if tokenCouldContainToolStart(trailingToken, startChar: startChar) {
                    return combine(leadingToken, processChunk(trailingToken))
                }
                if !trailingToken.isEmpty { recordResponse(trailingToken) }
                return combine(leadingToken, trailingToken.isEmpty ? nil : trailingToken)
            }

            return leadingToken

        case .collectingJSONToolCall:
            return processCollectingJSONToolCall(
                startTag: startTag,
                startChar: startChar,
                leadingToken: leadingToken
            )

        case .quarantiningOversizedToolCall:
            return nil
        }
    }

    private func scanTaggedStart(
        startTag: String, startChar: Character, leadingToken: String?
    ) -> String? {
        let buffer = toolCallBuffer
        var candidate = buffer.startIndex
        var responseStart = candidate
        var response = leadingToken ?? ""
        var rejectedMarker = false
        recordResponse(response)

        func emitText(until end: String.Index) {
            let text = String(buffer[responseStart ..< end])
            recordResponse(sanitizingProtocol: text)
            response += rejectedMarker ? stripProtocolSpans(from: text) : text
        }

        // A disproven opener only rules out that candidate, not the remaining chunk.
        while candidate < buffer.endIndex {
            let suffix = buffer[candidate...]
            if suffix.hasPrefix(startTag) || startTag.hasPrefix(suffix) {
                emitText(until: candidate)
                toolCallBuffer = String(suffix)
                return response.isEmpty ? nil : response
            }

            let next =
                buffer[buffer.index(after: candidate)...].firstIndex(of: startChar)
                ?? buffer.endIndex
            if let attempt = protocolMarkerAttempt(
                in: String(buffer[candidate ..< next]), startTag: startTag)
            {
                emitText(until: candidate)
                appendRejectedToolCall(
                    reason: .malformedSyntax,
                    rawText: attempt,
                    detail: RejectedToolCall.Reason.malformedSyntax.diagnosticDetail)
                rejectedMarker = true
                responseStart = buffer.index(candidate, offsetBy: attempt.count)
            }
            candidate = next
        }

        emitText(until: buffer.endIndex)
        toolCallBuffer = ""
        state = .normal
        return response.isEmpty ? nil : response
    }

    private func processCollectingJSONToolCall(
        startTag: String,
        startChar: Character,
        leadingToken: String?
    ) -> String? {
        if toolCallBuffer.count > maxJSONFallbackBufferLength {
            // Safety valve: flush pathological unmatched JSON-like buffers as text.
            state = .normal
            let buffered = toolCallBuffer
            toolCallBuffer = ""
            let response = (leadingToken ?? "") + buffered
            recordResponse(sanitizingProtocol: response)
            return response
        }

        switch jsonObjectScanner.evaluatePrefix(in: toolCallBuffer) {
        case .invalidObject:
            state = .normal
            let buffered = toolCallBuffer
            toolCallBuffer = ""
            // vLLM-style recovery: if a tagged tool call exists later, retry tagged parsing.
            if buffered.contains(startTag) {
                recordResponse(leadingToken ?? "")
                return combine(leadingToken, processChunk(buffered))
            }
            let response = (leadingToken ?? "") + buffered
            recordResponse(sanitizingProtocol: response)
            return response
        case .needsMore, .validObject:
            break
        }

        guard let split = jsonObjectScanner.splitLeadingObject(from: toolCallBuffer) else {
            // Continue buffering until a complete top-level JSON object is available.
            recordResponse(leadingToken ?? "")
            return leadingToken?.isEmpty ?? true ? nil : leadingToken
        }

        let jsonCandidate = split.object
        let trailingToken = split.trailing
        recordResponse(leadingToken ?? "")

        if let toolCall = parser.parse(content: jsonCandidate, tools: tools) {
            appendToolCall(toolCall, rawText: jsonCandidate)

            state = .normal
            toolCallBuffer = ""

            if trailingToken.isEmpty {
                return leadingToken?.isEmpty ?? true ? nil : leadingToken
            }

            if tokenCouldContainToolStart(trailingToken, startChar: startChar) {
                return combine(leadingToken, processChunk(trailingToken))
            }

            recordResponse(trailingToken)
            return combine(leadingToken, trailingToken)
        }

        // Bare JSON remains response text unless it carries clear tool-call
        // intent. This avoids classifying ordinary JSON as malformed protocol.
        let rejected = rejectBareJSONPayloadIfNeeded(jsonCandidate)
        state = .normal
        toolCallBuffer = ""
        if tokenCouldContainToolStart(trailingToken, startChar: startChar) {
            if !rejected {
                recordResponse(jsonCandidate)
            }
            return combine(
                leadingToken,
                combine(rejected ? nil : jsonCandidate, processChunk(trailingToken)))
        }
        let response = (rejected ? "" : jsonCandidate) + trailingToken
        recordResponse(response)
        return combine(leadingToken, response)
    }

    private func taggedStartMode(
        in chunk: String,
        startChar: Character
    ) -> TaggedStartMode {
        let taggedStartIndex = chunk.firstIndex(of: startChar)
        let jsonStartIndex =
            supportsBareJSONFallback
            ? chunk.firstIndex(of: jsonObjectScanner.startCharacter)
            : nil

        switch (taggedStartIndex, jsonStartIndex) {
        case (nil, nil):
            return .none
        case (.some, nil):
            return .tagged
        case (nil, .some):
            return .bareJSON
        case (.some(let tagged), .some(let json)):
            if json >= tagged {
                return .tagged
            }

            // If the earlier `{` cannot begin a JSON object, prefer tagged parsing.
            if case .invalidObject = jsonObjectScanner.evaluatePrefix(in: chunk, from: json) {
                return .tagged
            }

            return .bareJSON
        }
    }

    private func tokenCouldContainToolStart(_ token: String, startChar: Character) -> Bool {
        token.contains(startChar)
            || (supportsBareJSONFallback && token.contains(jsonObjectScanner.startCharacter))
    }

    private func combine(_ first: String?, _ second: String?) -> String? {
        let merged = (first ?? "") + (second ?? "")
        return merged.isEmpty ? nil : merged
    }

    private func appendToolCalls(_ calls: [ToolCall], rawText: String) -> [Bool] {
        calls.map { appendToolCall($0, rawText: rawText) }
    }

    @discardableResult
    private func appendToolCall(_ call: ToolCall, rawText: String) -> Bool {
        guard allowedToolNames?.contains(call.function.name) ?? true else {
            appendRejectedToolCall(
                reason: .undeclaredTool,
                rawText: rawText,
                toolName: call.function.name,
                callID: call.id,
                detail: RejectedToolCall.Reason.undeclaredTool.diagnosticDetail)
            return false
        }

        let call = ToolArgumentNormalization.normalize(call, tools: tools)
        if validationPolicy == .strict,
            case .invalid(let violations) = ToolSchemaValidator.validate(
                arguments: call.function.arguments,
                forToolNamed: call.function.name,
                in: tools)
        {
            appendRejectedToolCall(
                reason: .invalidArguments,
                rawText: rawText,
                toolName: call.function.name,
                callID: call.id,
                detail: ToolSchemaValidator.describe(violations))
            return false
        }

        let normalized = normalizedToolCall(call)
        toolCalls.append(normalized)
        if orderedOutputEnabled {
            orderedOutputQueue.append(.toolCall(normalized))
        }
        return true
    }

    private func appendRejectedToolCall(
        reason: RejectedToolCall.Reason,
        rawText: String,
        toolName: String? = nil,
        callID: String? = nil,
        detail: String? = nil
    ) {
        let rejection = RejectedToolCall(
            reason: reason,
            format: format,
            toolName: toolName,
            callID: callID,
            rawText: rawText,
            detail: detail)
        rejectedToolCalls.append(rejection)
        rejectedToolCallCount += 1
        if orderedOutputEnabled {
            orderedOutputQueue.append(.rejectedToolCall(rejection))
        }
    }

    private func appendRejectedToolCall(_ intent: ToolCallIntent, rawText: String) {
        appendRejectedToolCall(
            reason: intent.reason,
            rawText: rawText,
            toolName: intent.toolName,
            callID: intent.callID,
            detail: intent.reason.diagnosticDetail)
    }

    private func residualRejection(
        _ text: String,
        state: State,
        explicitInlineMarker: Bool
    ) -> ToolCallIntent? {
        switch state {
        case .normal:
            return nil
        case .potentialToolCall:
            guard let startTag = parser.startTag,
                protocolMarkerAttempt(in: text, startTag: startTag) != nil
            else { return nil }
            return ToolCallIntent(
                reason: partialMatch(buffer: text, tag: startTag)
                    ? .incompleteOutput : .malformedSyntax)
        case .collectingToolCall:
            if isInlineFormat {
                guard explicitInlineMarker || inspectJSONToolIntent(text) != nil else {
                    return nil
                }
                if jsonObjectScanner.splitLeadingObject(from: text) == nil {
                    return ToolCallIntent(reason: .incompleteOutput)
                }
                return classifyCompletePayload(text)
            }
            if let endTag = parser.endTag, text.contains(endTag) {
                return classifyCompletePayload(text)
            }
            return ToolCallIntent(reason: .incompleteOutput)
        case .collectingJSONToolCall:
            guard inspectJSONToolIntent(text) != nil else { return nil }
            if jsonObjectScanner.splitLeadingObject(from: text) == nil {
                return ToolCallIntent(reason: .incompleteOutput)
            }
            return classifyCompletePayload(text)
        case .quarantiningOversizedToolCall:
            return ToolCallIntent(reason: .resourceLimitExceeded)
        }
    }

    private func rejectOversizedNativeBuffer() {
        let raw = toolCallBuffer
        toolCallBuffer = ""
        state = .quarantiningOversizedToolCall
        hasExplicitInlineMarker = false
        appendRejectedToolCall(
            reason: .resourceLimitExceeded,
            rawText: raw,
            detail: RejectedToolCall.Reason.resourceLimitExceeded.diagnosticDetail)
    }

    private func rejectInlinePayloadIfNeeded(
        _ text: String, explicitMarker: Bool
    ) -> Bool {
        guard explicitMarker || inspectJSONToolIntent(text) != nil else { return false }
        appendRejectedToolCall(classifyCompletePayload(text), rawText: text)
        return true
    }

    private func rejectBareJSONPayloadIfNeeded(_ text: String) -> Bool {
        guard inspectJSONToolIntent(text) != nil else { return false }
        appendRejectedToolCall(classifyCompletePayload(text), rawText: text)
        return true
    }

    /// Classifies a complete payload the parser declined.
    private func classifyCompletePayload(_ text: String) -> ToolCallIntent {
        if let call = undeclaredToolCall(in: text) {
            return ToolCallIntent(
                reason: .undeclaredTool, toolName: call.function.name, callID: call.id)
        }
        if let inspection = inspectJSONToolIntent(text) {
            return inspection
        }
        if text.range(of: #"<function\s*=\s*>"#, options: .regularExpression) != nil {
            return ToolCallIntent(reason: .missingToolName)
        }
        return ToolCallIntent(reason: .malformedSyntax)
    }

    /// The well-formed call in `text` when its function is not declared.
    ///
    /// Some parsers enforce the declared tools themselves and decline such a
    /// payload. Parsing it again without the declarations recovers the name, so
    /// the rejection reports an undeclared tool as `appendToolCall` does for
    /// every other parser. The call is only inspected and never runs.
    private func undeclaredToolCall(in text: String) -> ToolCall? {
        guard let allowedToolNames,
            let call = parser.parse(content: text, tools: nil),
            !allowedToolNames.contains(call.function.name)
        else { return nil }
        return call
    }

    private struct ToolCallIntent {
        let reason: RejectedToolCall.Reason
        var toolName: String? = nil
        var callID: String? = nil
    }

    /// Identifies JSON as tool protocol only when it has tool-specific keys.
    /// Ordinary JSON remains response text.
    private func inspectJSONToolIntent(_ rawText: String) -> ToolCallIntent? {
        var text =
            rawText
            .replacingOccurrences(of: "<|python_tag|>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let startTag = parser.startTag, let range = text.range(of: startTag) {
            text = String(text[range.upperBound...])
        }
        if let endTag = parser.endTag, let range = text.range(of: endTag) {
            text = String(text[..<range.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let data = text.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let hasToolKeys =
                text.contains("\"name\"")
                && (text.contains("\"arguments\"") || text.contains("\"parameters\""))
            return hasToolKeys
                ? ToolCallIntent(reason: .malformedSyntax, toolName: nil, callID: nil)
                : nil
        }

        let call = (root["function"] as? [String: Any]) ?? root
        let name = call["name"] as? String
        let callID = (root["id"] as? String) ?? (call["id"] as? String)
        let argumentValue = call["arguments"] ?? call["parameters"]
        let hasArgumentKey = call.keys.contains("arguments") || call.keys.contains("parameters")

        guard name != nil || hasArgumentKey else { return nil }
        guard let name, !name.isEmpty else {
            return ToolCallIntent(
                reason: .missingToolName, toolName: nil, callID: callID)
        }
        guard hasArgumentKey else {
            // A name by itself is common in ordinary JSON and is not enough to
            // infer a bare tool call. Explicit tagged formats are classified by
            // `classifyCompletePayload` instead.
            return nil
        }

        let argumentsAreValid: Bool
        if argumentValue is [String: Any] {
            argumentsAreValid = true
        } else if let string = argumentValue as? String,
            let data = string.data(using: .utf8),
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) != nil
        {
            argumentsAreValid = true
        } else {
            argumentsAreValid = false
        }

        return ToolCallIntent(
            reason: argumentsAreValid ? .malformedSyntax : .invalidArguments,
            toolName: name,
            callID: callID)
    }

    private func protocolMarkerAttempt(in text: String, startTag: String) -> String? {
        guard let first = startTag.first, let start = text.firstIndex(of: first) else {
            return nil
        }
        let suffix = text[start...]
        let matchCount = zip(suffix, startTag).prefix { $0 == $1 }.count
        guard matchCount >= nearCompleteMatchLength(for: startTag) else { return nil }
        let end =
            suffix.firstIndex(of: ">")
            .map { text.index(after: $0) }
            ?? suffix.firstIndex(of: "]").map { text.index(after: $0) }
            ?? text.endIndex
        return String(text[start ..< end])
    }

    private func cleanInlineLeading(_ text: String) -> String {
        text.replacingOccurrences(of: "<|python_tag|>", with: "")
    }

    private func normalizedToolCall(_ call: ToolCall) -> ToolCall {
        if let id = call.id, !id.isEmpty, emittedToolCallIDs.insert(id).inserted {
            return call
        }

        return ToolCall(function: call.function, id: generateToolCallID())
    }

    private func generateToolCallID() -> String {
        while true {
            let id = format.generateToolCallID()
            if emittedToolCallIDs.insert(id).inserted {
                return id
            }
        }
    }

    /// Separates a token from a string buffer based on a separator
    /// - Parameters:
    ///   - buffer: The string buffer to modify
    ///   - separator: The separator string to search for
    ///   - returnLeading: If true, returns text before separator; if false, returns text after
    /// - Returns: The separated token, or nil if separator not found
    private func separateToken(from buffer: inout String, separator: String, returnLeading: Bool)
        -> String?
    {
        guard let range = buffer.range(of: separator) else { return nil }

        let token: String
        if returnLeading {
            token = String(buffer[..<range.lowerBound])
            buffer = String(buffer[range.lowerBound...])
        } else {
            token = String(buffer[range.upperBound...])
            buffer = String(buffer[..<range.upperBound])
        }

        return token
    }

    private func partialMatch(buffer: String, tag: String) -> Bool {
        for (tagIndex, bufferIndex) in zip(tag.indices, buffer.indices) {
            if buffer[bufferIndex] != tag[tagIndex] {
                return false
            }
        }

        return true
    }
}

struct JSONLeadingObjectScanner {
    enum PrefixState {
        case needsMore
        case validObject
        case invalidObject
    }

    let startCharacter: Character

    func evaluatePrefix(in buffer: String) -> PrefixState {
        guard let start = buffer.firstIndex(where: { !$0.isWhitespace }) else {
            return .invalidObject
        }
        return evaluatePrefix(in: buffer, from: start)
    }

    func evaluatePrefix(in buffer: String, from start: String.Index) -> PrefixState {
        var openingIndex = start
        while openingIndex < buffer.endIndex, buffer[openingIndex].isWhitespace {
            openingIndex = buffer.index(after: openingIndex)
        }

        guard openingIndex < buffer.endIndex, buffer[openingIndex] == startCharacter else {
            return .invalidObject
        }

        var index = buffer.index(after: openingIndex)
        while index < buffer.endIndex, buffer[index].isWhitespace {
            index = buffer.index(after: index)
        }

        guard index < buffer.endIndex else {
            return .needsMore
        }

        let firstToken = buffer[index]
        if firstToken == "\"" || firstToken == "}" {
            return .validObject
        }

        return .invalidObject
    }

    /// Splits a buffer that starts with optional whitespace + startCharacter into:
    /// 1) the first complete top-level JSON object
    /// 2) trailing remainder after that object
    func splitLeadingObject(from buffer: String) -> (object: String, trailing: String)? {
        guard let start = buffer.firstIndex(where: { !$0.isWhitespace }),
            buffer[start] == startCharacter
        else { return nil }

        var depth = 0
        var inString = false
        var isEscaped = false

        var index = start
        while index < buffer.endIndex {
            let character = buffer[index]

            if inString {
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                switch character {
                case "\"":
                    inString = true
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        let object = String(buffer[start ... index])
                        let trailingStart = buffer.index(after: index)
                        let trailing =
                            trailingStart < buffer.endIndex
                            ? String(buffer[trailingStart...])
                            : ""
                        return (object, trailing)
                    }
                default:
                    break
                }
            }

            index = buffer.index(after: index)
        }

        return nil
    }
}
