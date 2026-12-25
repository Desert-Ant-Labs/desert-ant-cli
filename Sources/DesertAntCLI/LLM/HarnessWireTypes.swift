import Foundation
import LLM

/// What the CLI and Ant Stride send each other, as JSON over `antstride.h`.
extension HarnessEngine {
    struct Message: Codable, Equatable, Sendable {
        let role: String
        let content: String

        init(role: String, content: String) {
            self.role = role
            self.content = content
        }

        init(_ message: LLMMessage) {
            switch message.role {
            case .system: self.init(role: "system", content: message.content)
            case .user: self.init(role: "user", content: message.content)
            case .assistant: self.init(role: "assistant", content: message.content)
            }
        }

        var llmMessage: LLMMessage {
            switch role {
            case "system": return .system(content)
            case "assistant": return .assistant(content)
            default: return .user(content)
            }
        }
    }

    struct ToolCall: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let argumentsJSON: String

        init(id: String, name: String, argumentsJSON: String) {
            self.id = id
            self.name = name
            self.argumentsJSON = argumentsJSON
        }

        init(_ call: ParsedToolCall) {
            self.init(id: call.id, name: call.name, argumentsJSON: call.argumentsJSONString)
        }

        func parsed() -> ParsedToolCall {
            let data = Data(argumentsJSON.utf8)
            let args = ToolJSONValue.parsePreservingNumbers(data) ?? .object([:])
            let order = ToolJSONValue.parseOrderedTopLevelKeys(data)
            return ParsedToolCall(id: id, name: name, arguments: args, argumentOrder: order)
        }
    }

    struct ValueChange: Codable, Equatable, Sendable {
        let file: String
        let key: String?
        let before: String
        let after: String

        var transcriptChange: ChatTranscript.CheckValueChange {
            ChatTranscript.CheckValueChange(
                file: file,
                key: key,
                before: ChatTranscript.CheckValueChange.clipped(before),
                after: ChatTranscript.CheckValueChange.clipped(after)
            )
        }
    }

    struct UnsureItem: Codable, Equatable, Sendable {
        let file: String
        let key: String?
        let values: [String]

        var transcriptValue: ChatTranscript.CheckUnsureValue {
            ChatTranscript.CheckUnsureValue(file: file, key: key, values: values)
        }
    }

    enum CheckReason: String, Codable, Equatable, Sendable {
        case tooBig = "too_big"
        case interrupted = "interrupted"
        case failed = "failed"
        case budget = "budget"
        case notCallable = "not_callable"
        case noGuidance = "no_guidance"
    }

    struct MergeOutcome: Codable, Equatable, Sendable {
        let files: [String: Data]
        let changedFiles: [String]
        let changes: [ValueChange]
        let unsure: [UnsureItem]

        var hasCorrections: Bool { !changedFiles.isEmpty }
        var hasUnsure: Bool { !unsure.isEmpty }
    }

    enum BackgroundOutcome: Codable, Equatable, Sendable {
        case agreed(files: [String])
        case corrected(
            winningFiles: [String: Data],
            changedFiles: [String],
            changes: [ValueChange],
            unsure: [UnsureItem],
            files: [String]
        )
        case unsure(files: [String], unsure: [UnsureItem])
        case stopped(files: [String], reason: CheckReason? = nil)
    }

    struct PassingEntry: Codable, Equatable, Sendable {
        let bytes: Data
        let existedInitially: Bool
    }

    struct FileRestoration: Codable, Equatable, Sendable {
        let relativePath: String
        let before: Data
        let current: Data?
    }

    struct WorkspaceCheckState: Codable, Equatable, Sendable {
        let currentFiles: Set<String>
        let changedFiles: Set<String>
        let passingEntries: [String: PassingEntry]
        let passingCurrentBytes: [String: Data]
        let fileProblems: [String: [String]]
        let referencedRuleTexts: [String: String]

        init(
            currentFiles: Set<String> = [],
            changedFiles: Set<String> = [],
            passingEntries: [String: PassingEntry] = [:],
            passingCurrentBytes: [String: Data] = [:],
            fileProblems: [String: [String]] = [:],
            referencedRuleTexts: [String: String] = [:]
        ) {
            self.currentFiles = currentFiles
            self.changedFiles = changedFiles
            self.passingEntries = passingEntries
            self.passingCurrentBytes = passingCurrentBytes
            self.fileProblems = fileProblems
            self.referencedRuleTexts = referencedRuleTexts
        }
    }

    struct ArtifactDescriptor: Codable, Equatable, Sendable {
        let id: String
        let tool: String
        let label: String
        let bytes: Int
        let lines: Int
        let contentHash: String
        let preview: String
    }

    struct PendingArtifact: Codable, Equatable, Sendable {
        let id: String
        let tool: String
        let label: String
        let content: String
        let bytes: Int
        let lines: Int
        let contentHash: String
        let preview: String
    }

    struct AskBackState: Codable, Equatable, Sendable {
        private var hasEdited = false
        private var isFollowUp = false
        private var isUsed = false

        init() {}

        mutating func startTurn() {
            isFollowUp = hasEdited
            isUsed = false
        }

        mutating func record(changedFiles: Bool) {
            hasEdited = hasEdited || changedFiles
        }
    }

    struct FoldHoldState: Codable, Equatable, Sendable {
        private var heldAt = 0
        init() {}
    }

    struct ModelRequest: Codable, Equatable, Sendable {
        let messages: [Message]
        let toolFilter: [String]?
        let toolChoice: String?
        let mustCallOneOf: [String]
        let allowedToolsAuto: [String]
        let replyWithText: Bool
        let maxTokens: Int?
        let temperature: Float
        let seed: UInt64
        let noThink: Bool
        let reasoningEffort: String?
        let maxReasoningTokens: Int?
        let thinkingLimitEnabled: Bool
        let thinkingLimitTokens: Int
        let stepIndex: Int
        let isSynthesisRound: Bool
        let includeTurnImages: Bool
    }

    struct AuxRequest: Codable, Equatable, Sendable {
        let tag: String
        let messages: [Message]
        let maxTokens: Int
        let temperature: Float
        let seed: UInt64
        let includeTools: Bool
        let toolChoice: String?
        let replyWithText: Bool
        let noThink: Bool
        let reasoningEffort: String?
        let maxReasoningTokens: Int?
        let statusLabel: String?
    }

    enum ToolExecutionMode: Codable, Equatable, Sendable {
        case execute(
            maxReadBytes: Int,
            maxResultBytes: Int,
            compactReadsInStep: Int,
            trackContentFingerprint: Bool,
            trackCommandDiff: Bool
        )
        case reject(
            summary: String,
            jsonPayload: String,
            isError: Bool,
            maxResultBytes: Int,
            compactReadsInStep: Int
        )
    }

    struct ToolRequest: Codable, Equatable, Sendable {
        let call: ToolCall
        let mode: ToolExecutionMode
    }

    struct CompactRequest: Codable, Equatable, Sendable {
        let reason: String
        let knownTokens: Int
        let promptOverhead: Int
        let activeRequest: String
        let force: Bool
        let messages: [Message]
        let messageOrigins: [String: String]
    }

    struct StepEnd: Codable, Equatable, Sendable {
        let discard: Bool
        let finalThinking: String?
        let finalAssistant: String?
        let assistantRole: String?
        let thinkingElapsedMs: Double
    }

    struct WorkspaceSwitch: Codable, Equatable, Sendable {
        let rootPath: String?
        let resetClock: Bool
        let trackedFiles: [String]
    }

    enum StatusKind: String, Codable, Equatable, Sendable {
        case dim
        case warn
        case structured
    }

    struct Finish: Codable, Equatable, Sendable {
        let reply: String
        let messages: [Message]
        let turnStartIndex: Int
        let didCompact: Bool
        let outcome: String
        let reason: String?
        let loopChannel: String?
        let loopSnippet: String?
        let loopRepeatCount: Int?
        let loopPeriodBytes: Int?
        let finalPromptTokens: Int
        let totalGeneratedTokens: Int
    }

    struct CheckStart: Codable, Equatable, Sendable {
        let ok: Bool
        let copyRootPath: String?
        let answerFiles: [String: Data]
        let copyTooBig: Bool
    }

    struct CopyFiles: Codable, Equatable, Sendable {
        let hasOutsideEffects: Bool
        let truncated: Bool
        let changed: [String]
        let touchedPaths: Set<String>
        let baseFiles: Set<String>
        let fileByteCounts: [String: Int]
        let skippedPaths: Set<String>
        let filesByPath: [String: Data]
        let copyTooBig: Bool
    }

    struct WorkbookPair: Codable, Equatable, Sendable {
        let key: String
        let left: Data
        let right: Data
    }

    struct WorkbookCell: Codable, Equatable, Sendable {
        let cell: String
        let left: String
        let right: String
    }

    struct WorkbookDiffResult: Codable, Equatable, Sendable {
        let key: String
        let cells: [WorkbookCell]?
    }

    struct SnapshotMetadata: Codable, Equatable, Sendable {
        let initialFiles: Set<String>
        let truncated: Bool
        let initialSizes: [String: Int]
    }

    struct SyncCheckEndRecord: Codable, Equatable, Sendable {
        let outcome: String
        let files: [String]
        let changes: [ValueChange]
        let reason: String?
    }

    enum HostQuery: Codable, Equatable, Sendable {
        case checkToolSandbox(call: ToolCall)
        case willRunTool(call: ToolCall)
        case recordTool(call: ToolCall, failed: Bool, declined: Bool)
        case captureCheckState(request: String, capturePassing: Bool, trackedPassing: [String])
        case readPassingBytes(files: [String])
        case stageScript(filename: String, content: String)
        case restoreFiles(restorations: [FileRestoration])
        case stepLimitChangedFiles
        case resetWorkspaceSnapshot(rootPath: String?)
        case cleanupCheckFolder
        case readCopyFiles(explicitPaths: [String]?)
        case compareWorkbooks(pairs: [WorkbookPair])
        case makeCopy
        case recordOutcome(outcome: BackgroundOutcome)
        case startCheck(targets: [String], reply: String, answerMessages: [Message])
        case launchBackgroundCheck(files: [String], copyRootPath: String, nextConvo: [Message])
        case applyFiles(files: [String: Data])
        case recordCheckSummary(
            syncCheckEnd: SyncCheckEndRecord?,
            skipFiles: [String]?,
            skipReason: String?,
            endsCheck: Bool
        )
        case queryTempPaths
        case queryWorkspaceChanges(paths: [String], limit: Int)
    }

    enum HostQueryResult: Codable, Equatable, Sendable {
        case ack
        case toolSandboxRefusal(String?)
        case checkState(WorkspaceCheckState)
        case fileBytes([String: Data])
        case stagedScript(path: String?)
        case restored(Bool)
        case changedFiles([String])
        case snapshotMetadata(SnapshotMetadata)
        case copyFiles(CopyFiles)
        case workbookDiffs([WorkbookDiffResult])
        case copyMade(rootPath: String?, failureReason: String?)
        case checkStarted(CheckStart)
        case filesApplied(Bool)
        case tempPaths([String])
        case workspaceChanges(String)
    }

    enum Action: Codable, Equatable, Sendable {
        case modelCall(ModelRequest)
        case auxCall(AuxRequest)
        case runTool(ToolRequest)
        case commitToolResult(callId: String, payload: String)
        case compact(CompactRequest)
        case switchWorkspace(WorkspaceSwitch)
        case emitStepEnd(StepEnd)
        case showStatus(kind: StatusKind, text: String)
        case writeStdout(String)
        case hostQuery(HostQuery)
        case finish(Finish)
    }

    struct ModelReply: Codable, Equatable, Sendable {
        let content: String
        let reasoning: String
        let toolCalls: [ToolCall]
        let finishReason: String?
        let promptTokens: Int
        let generatedTokens: Int
        let ttftMs: Double
        let elapsedSeconds: Double
        let cancelled: Bool
        let thinkingLimitReached: Bool
        let loopChannel: String?
        let loopSnippet: String?
        let loopRepeatCount: Int?
        let loopPeriodBytes: Int?
        let supportsAllowedTools: Bool
        let contextWindow: Int
    }

    struct ToolOutcome: Codable, Equatable, Sendable {
        let callId: String
        let toolName: String
        let summary: String
        let rawPayload: String
        let boundedPayload: String
        let isError: Bool
        let declined: Bool
        let elapsedMs: Double
        let workspaceChanged: Bool?
        let changedPaths: [String]
        let cancelled: Bool
    }

    struct CompactionOutcome: Codable, Equatable, Sendable {
        let didShrink: Bool
        let didMutateHistory: Bool
        let didDropOrTrimResults: Bool
        let newTurnStartIndex: Int?
        let tokensAfter: Int?
        let messages: [Message]
        let summaryMarkdown: String?
        let cancelled: Bool
        let wroteLedger: Bool

        init(
            didShrink: Bool,
            didMutateHistory: Bool,
            didDropOrTrimResults: Bool,
            newTurnStartIndex: Int?,
            tokensAfter: Int?,
            messages: [Message],
            summaryMarkdown: String?,
            cancelled: Bool = false,
            wroteLedger: Bool = false
        ) {
            self.didShrink = didShrink
            self.didMutateHistory = didMutateHistory
            self.didDropOrTrimResults = didDropOrTrimResults
            self.newTurnStartIndex = newTurnStartIndex
            self.tokensAfter = tokensAfter
            self.messages = messages
            self.summaryMarkdown = summaryMarkdown
            self.cancelled = cancelled
            self.wroteLedger = wroteLedger
        }
    }

    enum Event: Codable, Equatable, Sendable {
        case start
        case modelReply(ModelReply)
        case auxReply(tag: String, content: String, failed: Bool)
        case toolResult(ToolOutcome)
        case toolCommitted
        case compacted(CompactionOutcome)
        case workspaceSwitched(ok: Bool)
        case stepEndEmitted
        case statusShown
        case stdoutWritten
        case hostQueryResult(HostQueryResult)
        case stopped(reason: String)
    }

    struct TurnConfig: Codable, Equatable, Sendable {
        let modelID: String
        let contextWindow: Int
        let temperature: Float
        let seed: UInt64
        let noThink: Bool
        let maxTokensOverride: Int?
        let maxToolRounds: Int?
        let userText: String
        let toolNames: [String]
        let allowedToolNames: Set<String>
        let maxToolResultBytes: Int
        let useAnswerFirst: Bool
        let hasWorkspace: Bool
        let supportsAllowedTools: Bool
        let initialTurnStartIndex: Int
        let initialCompactionSummary: String?
        let initialCommandChangedByCallId: [String: [String]]
        let initialVerifiedEditedPaths: [String]
        let initialSnapshot: SnapshotMetadata
        let checkEnabled: Bool
        let realRootPath: String?
        let preTurnConvo: [Message]
        let preTurnStartIndex: Int
        let requestMessage: String
        let messageOrigins: [String: String]
        let handoverEnabled: Bool
        let lastLookEnabled: Bool

        init(
            modelID: String,
            contextWindow: Int,
            temperature: Float,
            seed: UInt64,
            noThink: Bool,
            maxTokensOverride: Int?,
            maxToolRounds: Int?,
            userText: String,
            toolNames: [String],
            allowedToolNames: Set<String>,
            maxToolResultBytes: Int,
            useAnswerFirst: Bool,
            hasWorkspace: Bool,
            supportsAllowedTools: Bool,
            initialTurnStartIndex: Int,
            initialCompactionSummary: String?,
            initialCommandChangedByCallId: [String: [String]],
            initialVerifiedEditedPaths: [String],
            initialSnapshot: SnapshotMetadata,
            checkEnabled: Bool = false,
            realRootPath: String? = nil,
            preTurnConvo: [Message] = [],
            preTurnStartIndex: Int = 0,
            requestMessage: String = "",
            messageOrigins: [String: String] = [:],
            handoverEnabled: Bool = true,
            lastLookEnabled: Bool = true
        ) {
            self.modelID = modelID
            self.contextWindow = contextWindow
            self.temperature = temperature
            self.seed = seed
            self.noThink = noThink
            self.maxTokensOverride = maxTokensOverride
            self.maxToolRounds = maxToolRounds
            self.userText = userText
            self.toolNames = toolNames
            self.allowedToolNames = allowedToolNames
            self.maxToolResultBytes = maxToolResultBytes
            self.useAnswerFirst = useAnswerFirst
            self.hasWorkspace = hasWorkspace
            self.supportsAllowedTools = supportsAllowedTools
            self.initialTurnStartIndex = initialTurnStartIndex
            self.initialCompactionSummary = initialCompactionSummary
            self.initialCommandChangedByCallId = initialCommandChangedByCallId
            self.initialVerifiedEditedPaths = initialVerifiedEditedPaths
            self.initialSnapshot = initialSnapshot
            self.checkEnabled = checkEnabled
            self.realRootPath = realRootPath
            self.preTurnConvo = preTurnConvo
            self.preTurnStartIndex = preTurnStartIndex
            self.requestMessage = requestMessage
            self.messageOrigins = messageOrigins
            self.handoverEnabled = handoverEnabled
            self.lastLookEnabled = lastLookEnabled
        }
    }

    struct CheckConfig: Codable, Equatable, Sendable {
        let modelID: String
        let contextWindow: Int
        let baseTemperature: Float
        let baseSeed: UInt64
        let noThink: Bool
        let maxTokensOverride: Int?
        let maxToolRounds: Int?
        let request: String
        let maxToolResultBytes: Int
        let toolNames: [String]
        let allowedToolNames: Set<String>
        let files: [String]
        let answerFiles: [String: Data]
        let preTurnConvo: [Message]
        let preTurnStartIndex: Int
        let realRootPath: String
        let initialConvo: [Message]
        let initialSnapshot: SnapshotMetadata
    }

    enum SessionOpenOptions: Codable, Equatable, Sendable {
        case turn(config: TurnConfig, initialConvo: [Message], askBack: AskBackState)
        case check(config: CheckConfig)
    }

    struct TurnStateSnapshot: Codable, Equatable, Sendable {
        let convo: [Message]
        let turnStartIndex: Int
        let compactedSinceLastPrompt: Bool
        let midTurnLLMSummarized: Bool
        let askBack: AskBackState
        let finalReply: String
        let currentPromptTokens: Int
        let currentRoundCompletionTokens: Int
        let currentTotalCompletionTokens: Int
        let messageOrigins: [String: String]
    }

    // MARK: - Folding Wire DTOs

    enum FoldStage: String, Codable, Equatable, Sendable {
        case none
        case offload
        case micro
        case ledger
        case semantic
    }

    enum FoldMode: String, Codable, Equatable, Sendable {
        case auto
        case micro
        case fast
        case ledger
        case semantic

        static func parse(_ raw: String?) -> FoldMode {
            switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "micro": return .micro
            case "fast": return .fast
            case "ledger": return .ledger
            case "semantic", "llm": return .semantic
            default: return .auto
            }
        }
    }

    struct FoldSweetSpot: Codable, Equatable, Sendable {
        let modelTier: String
        let contextWindow: Int
        let sweetSpotTokens: Int
        let keepRecentTokens: Int
        let reserveTokens: Int
        let offloadThresholdBytes: Int
        let prefersDeterministicRollup: Bool
    }

    struct FoldCommandRecord: Codable, Equatable, Sendable {
        let command: String
        let outcome: String
    }

    struct FoldTurnNote: Codable, Equatable, Sendable {
        let user: String
        let assistant: String
    }

    struct UserMessageRecordDTO: Codable, Equatable, Sendable {
        let turn: Int
        var text: String
        let changedFiles: Bool
        var artifactHandle: String?
    }

    struct FoldLedger: Codable, Equatable, Sendable {
        static let ledgerAckText = "Context ledger loaded. Continuing with the active request."

        var activeRequest: String?
        var filesRead: [String]
        var filesModified: [String]
        var recentCommands: [FoldCommandRecord]
        var artifacts: [String]
        var earlierTurns: [FoldTurnNote]
        var userMessages: [UserMessageRecordDTO]
        var archivedUserTurns: [String]
        var pinnedDocumentsMarkdown: String
        var workStateMarkdown: String

        init(
            activeRequest: String? = nil,
            filesRead: [String] = [],
            filesModified: [String] = [],
            recentCommands: [FoldCommandRecord] = [],
            artifacts: [String] = [],
            earlierTurns: [FoldTurnNote] = [],
            userMessages: [UserMessageRecordDTO] = [],
            archivedUserTurns: [String] = [],
            pinnedDocumentsMarkdown: String = "",
            workStateMarkdown: String = ""
        ) {
            self.activeRequest = activeRequest
            self.filesRead = filesRead
            self.filesModified = filesModified
            self.recentCommands = recentCommands
            self.artifacts = artifacts
            self.earlierTurns = earlierTurns
            self.userMessages = userMessages
            self.archivedUserTurns = archivedUserTurns
            self.pinnedDocumentsMarkdown = pinnedDocumentsMarkdown
            self.workStateMarkdown = workStateMarkdown
        }
    }

    struct FoldOutcome: Codable, Equatable, Sendable {
        let stage: FoldStage
        let didCompact: Bool
        let tokensBefore: Int
        let tokensAfter: Int
        let tokensSaved: Int
        let foldedToolResults: Int
        let foldedTurns: Int
        let elapsedMs: Double
        let ledger: FoldLedger?
        let summaryMarkdown: String?
        let artifactsToStore: [PendingArtifact]
        let keptStartIndex: Int?
    }

    enum TurnFoldDecision: Codable, Equatable, Sendable {
        case deterministicDone(messages: [Message], outcome: FoldOutcome)
        case needSemantic
        case noOp
    }

    struct SemanticRetentionBlocks: Codable, Equatable, Sendable {
        let userMessagesBlock: String
        let pinnedDocumentsBlock: String
        let workStateBlock: String
        let artifactsToStore: [PendingArtifact]
    }

    struct ActiveFoldInput: Codable, Equatable, Sendable {
        let messages: [Message]
        let modelID: String
        let contextWindow: Int
        let knownTokens: Int
        let promptOverhead: Int
        let activePosition: Int
        let activeUserRequest: String?
        let previousSummary: String?
        let previousReadFiles: [String]
        let previousModifiedFiles: [String]
        let editHistoryEntries: [String]
        let commandChangedByCallId: [String: [String]]
        let force: Bool
        let existingArtifacts: [ArtifactDescriptor]
        let hasArtifactStore: Bool
        let messageOrigins: [String: String]
    }

    struct ActiveFoldOutcome: Codable, Equatable, Sendable {
        let messages: [Message]
        let artifactsToStore: [PendingArtifact]
        let didShrink: Bool
        let didMutateHistory: Bool
        let didDropOrTrimResults: Bool
        let newTurnStartIndex: Int?
        let resetSessionRequired: Bool
        let estimatedPositionAfter: Int?
        let lastStage: FoldStage?
        let lastSavedTokens: Int?
        let lastCompactionMs: Double?
        let wroteLedger: Bool
        let ledger: FoldLedger?
        let summaryMarkdown: String?
        let foldedTurns: Int
        let archivedBannerToolResults: Int
        let bannerTokensBefore: Int
        let bannerTokensAfter: Int
        let bannerElapsedMs: Double
        let needsSemanticEscalation: Bool
        let estAfterMicro: Int
        let overhead: Int
        let updatedHeldFold: FoldHoldState
    }

    struct PreloadedFile: Codable, Equatable, Sendable {
        let relativePath: String
        let content: String
    }

    struct LabeledCommand: Codable, Equatable, Sendable {
        let label: String
        let command: String
    }

    struct NoteWords: Codable, Equatable, Sendable {
        let path: String
        let words: Int
    }

    struct ToolSpecInput: Codable, Equatable, Sendable {
        let name: String
        let runTimeoutDescription: String?
    }

    struct ShortSpec: Codable, Equatable, Sendable {
        let description: String
        let parametersJSON: String
    }

    struct ToolSpecAnswer: Codable, Equatable, Sendable {
        let name: String
        let omit: Bool
        let spec: ShortSpec?
    }

    struct CompactDeterministicAnswer: Codable, Equatable, Sendable {
        let messages: [Message]
        let outcome: FoldOutcome
    }

    enum StatelessCall: Codable, Equatable, Sendable {
        case writableWorkspaceNote
        case formatWritableFolderNote(shortPath: String, gitBranch: String?)
        case formatWorkspaceProfile(
            kindDisplayLabel: String,
            isCode: Bool,
            isObsidianVault: Bool,
            topEntries: [String],
            allFiles: [String],
            folders: [String],
            detectedCommands: [LabeledCommand],
            notableNotes: [NoteWords],
            noteCount: Int,
            totalSampledFiles: Int
        )
        case foldingBudget(modelID: String, contextWindow: Int)
        case compactReadPayload(json: String, tool: String, readsInStep: Int)
        case shortToolSpecs(tools: [ToolSpecInput])
        case shouldCompactBeforeTurn(estimatedTokens: Int, modelID: String, contextWindow: Int)
        case formatFileSummary(files: [String])
        case formatCorrectionBanner(files: [String], changes: [ValueChange], unsure: [UnsureItem])
        case formatUnsureBanner(files: [String], unsure: [UnsureItem])
        case formatConversationCorrectionNote(files: [String], changes: [ValueChange])
        case inferModelTier(modelID: String, contextWindow: Int)
        case reasoningBudgetTokens(modelID: String, contextWindow: Int, used: Int)
        case toolEffort(modelID: String)
        case roomAfterFold(contextWindow: Int, roundTokens: Int, toolCount: Int)
        case pinnedInitialCandidates(
            messages: [Message],
            previousSummary: String?,
            commandChangedByCallId: [String: [String]]
        )
        case pinnedLinkedCandidates(files: [String: String])
        case runBetweenTurns(
            messages: [Message],
            modelID: String,
            contextWindow: Int,
            reason: String,
            hasCustomInstructions: Bool,
            fastOnly: Bool,
            knownTokensBefore: Int?,
            previousSummary: String?,
            previousReadFiles: [String],
            previousModifiedFiles: [String],
            editHistoryEntries: [String],
            commandChangedByCallId: [String: [String]],
            existingArtifacts: [ArtifactDescriptor],
            hasArtifactStore: Bool,
            messageOrigins: [String: String],
            hasWorkspace: Bool,
            preloadedFiles: [String: PreloadedFile]
        )
        case runActiveFold(
            input: ActiveFoldInput,
            heldFold: FoldHoldState,
            hasWorkspace: Bool,
            preloadedFiles: [String: PreloadedFile]
        )
        case buildSemanticRetentionBlocks(
            messagesToSummarize: [Message],
            previousSummary: String?,
            modelID: String,
            contextWindow: Int,
            editHistoryEntries: [String],
            commandChangedByCallId: [String: [String]],
            existingArtifacts: [ArtifactDescriptor],
            hasArtifactStore: Bool,
            messageOrigins: [String: String],
            hasWorkspace: Bool,
            preloadedFiles: [String: PreloadedFile]
        )
        case compactDeterministic(
            messages: [Message],
            modelID: String,
            contextWindow: Int,
            mode: FoldMode,
            previousSummary: String?,
            previousReadFiles: [String],
            previousModifiedFiles: [String],
            activeRequest: String?,
            omitActiveRequest: Bool,
            editHistoryEntries: [String],
            commandChangedByCallId: [String: [String]],
            existingArtifacts: [ArtifactDescriptor],
            hasArtifactStore: Bool,
            overheadTokens: Int,
            force: Bool,
            messageOrigins: [String: String],
            hasWorkspace: Bool,
            preloadedFiles: [String: PreloadedFile]
        )
    }

    protocol Policy {
        mutating func next(after event: Event) -> Action
    }
}
