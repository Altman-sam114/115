import CryptoKit
import Foundation

enum ClawMissionRunCheckpointLoadResult: Equatable, Sendable {
    case none
    case loaded(ClawMissionRunCheckpoint)
    case invalid
    case unavailable
}

enum ClawMissionRunCheckpointWriteResult: Equatable, Sendable {
    case saved
    case writeFailed
    case unavailable
}

enum ClawMissionRunCheckpointClearResult: Equatable, Sendable {
    case cleared
    case failed
    case unavailable
}

protocol ClawMissionRunCheckpointStore: Sendable {
    func load() -> ClawMissionRunCheckpointLoadResult
    func save(_ checkpoint: ClawMissionRunCheckpoint) -> ClawMissionRunCheckpointWriteResult
    func clear() -> ClawMissionRunCheckpointClearResult
}

struct ClawNoopMissionRunCheckpointStore: ClawMissionRunCheckpointStore {
    func load() -> ClawMissionRunCheckpointLoadResult {
        .none
    }

    func save(_ checkpoint: ClawMissionRunCheckpoint) -> ClawMissionRunCheckpointWriteResult {
        .unavailable
    }

    func clear() -> ClawMissionRunCheckpointClearResult {
        .cleared
    }
}

struct ClawMissionRunCheckpointFileStore: ClawMissionRunCheckpointStore {
    let directoryURL: URL?

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            self.directoryURL = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first?.appendingPathComponent("ClawMissionRun", isDirectory: true)
        }
    }

    private var checkpointURL: URL? {
        directoryURL?.appendingPathComponent("last-checkpoint.json", isDirectory: false)
    }

    func load() -> ClawMissionRunCheckpointLoadResult {
        guard let checkpointURL else {
            return .unavailable
        }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: checkpointURL.path) else {
            return .none
        }
        do {
            let data = try Data(contentsOf: checkpointURL, options: [.mappedIfSafe])
            return .loaded(try ClawMissionRunCheckpoint.decode(from: data))
        } catch let error as ClawMissionRunCheckpointError {
            switch error {
            case .invalidVersion, .invalidValue, .malformed, .oversized:
                return .invalid
            }
        } catch {
            return .unavailable
        }
    }

    func save(_ checkpoint: ClawMissionRunCheckpoint) -> ClawMissionRunCheckpointWriteResult {
        guard let directoryURL, let checkpointURL else {
            return .unavailable
        }
        let fileManager = FileManager.default
        let data: Data
        do {
            data = try checkpoint.encodedData()
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            try data.write(to: checkpointURL, options: [.atomic])
            #if os(iOS)
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directoryURL.path
            )
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: checkpointURL.path
            )
            #endif
            return .saved
        } catch {
            return .writeFailed
        }
    }

    func clear() -> ClawMissionRunCheckpointClearResult {
        guard let checkpointURL else {
            return .unavailable
        }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: checkpointURL.path) else {
            return .cleared
        }
        do {
            try fileManager.removeItem(at: checkpointURL)
            return .cleared
        } catch {
            return .failed
        }
    }
}

final class ClawInMemoryMissionRunCheckpointStore: @unchecked Sendable, ClawMissionRunCheckpointStore {
    private(set) var loadCount = 0
    private(set) var saveCount = 0
    private(set) var clearCount = 0
    private(set) var storedCheckpoint: ClawMissionRunCheckpoint?
    var failLoad = false
    var failSave = false
    var failClear = false
    var loadResultOverride: ClawMissionRunCheckpointLoadResult?
    var saveResultOverride: ClawMissionRunCheckpointWriteResult?
    var clearResultOverride: ClawMissionRunCheckpointClearResult?

    init(checkpoint: ClawMissionRunCheckpoint? = nil) {
        storedCheckpoint = checkpoint
    }

    func load() -> ClawMissionRunCheckpointLoadResult {
        loadCount += 1
        if let loadResultOverride {
            return loadResultOverride
        }
        if failLoad {
            return .unavailable
        }
        guard let storedCheckpoint else {
            return .none
        }
        return .loaded(storedCheckpoint)
    }

    func save(_ checkpoint: ClawMissionRunCheckpoint) -> ClawMissionRunCheckpointWriteResult {
        saveCount += 1
        if let saveResultOverride {
            if saveResultOverride == .saved {
                storedCheckpoint = checkpoint
            }
            return saveResultOverride
        }
        guard failSave == false else {
            return .writeFailed
        }
        storedCheckpoint = checkpoint
        return .saved
    }

    func clear() -> ClawMissionRunCheckpointClearResult {
        clearCount += 1
        if let clearResultOverride {
            if clearResultOverride == .cleared {
                storedCheckpoint = nil
            }
            return clearResultOverride
        }
        guard failClear == false else {
            return .failed
        }
        storedCheckpoint = nil
        return .cleared
    }
}

enum ClawGatewayReadinessTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration
    case connectionFailed
    case timedOut
    case cancelled
    case invalidResponse
    case nonceMismatch
    case contractViolation
    case serverRejected

    var diagnostic: String {
        switch self {
        case .invalidConfiguration:
            return "readiness_not_configured"
        case .connectionFailed:
            return "readiness_connection_failed"
        case .timedOut:
            return "readiness_timeout"
        case .cancelled:
            return "readiness_cancelled"
        case .invalidResponse:
            return "readiness_invalid_response"
        case .nonceMismatch:
            return "readiness_nonce_mismatch"
        case .contractViolation:
            return "readiness_contract_failed"
        case .serverRejected:
            return "readiness_rejected"
        }
    }

    var errorDescription: String? {
        diagnostic
    }
}

private final class ClawGatewayReadinessSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let completedResult: Bool?
            lock.lock()
            if let result {
                completedResult = result
            } else {
                completedResult = nil
                waiter = continuation
            }
            lock.unlock()

            if let completedResult {
                continuation.resume(returning: completedResult)
            }
        }
    }

    func signal() {
        complete(with: true)
    }

    func cancel() {
        complete(with: false)
    }

    private func complete(with result: Bool) {
        let continuation: CheckedContinuation<Bool, Never>?
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }
}

private func waitForClawGatewayReadinessSignal(
    _ signal: ClawGatewayReadinessSignal,
    timeoutNanoseconds: UInt64
) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            await withTaskCancellationHandler(operation: {
                await signal.wait()
            }, onCancel: {
                signal.cancel()
            })
        }
        group.addTask {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                signal.cancel()
                return false
            }
            signal.cancel()
            return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
    }
}

final class ClawGatewayReadinessResultLatch<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var didComplete = false
    private var value: Value?
    private var waiter: CheckedContinuation<Value?, Never>?

    func finish(_ value: Value) {
        let continuation: CheckedContinuation<Value?, Never>?
        lock.lock()
        guard didComplete == false else {
            lock.unlock()
            return
        }
        didComplete = true
        self.value = value
        continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func wait(timeoutNanoseconds: UInt64) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask {
                await withTaskCancellationHandler(operation: {
                    await self.waitForValue()
                }, onCancel: {
                    self.cancelWaiter()
                })
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                } catch {
                    self.cancelWaiter()
                    return nil
                }
                self.cancelWaiter()
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    private func waitForValue() async -> Value? {
        await withCheckedContinuation { continuation in
            let completedValue: Value?
            let isComplete: Bool
            lock.lock()
            if didComplete {
                isComplete = true
                completedValue = value
            } else {
                isComplete = false
                completedValue = nil
                waiter = continuation
            }
            lock.unlock()

            if isComplete {
                continuation.resume(returning: completedValue)
            }
        }
    }

    private func cancelWaiter() {
        let continuation: CheckedContinuation<Value?, Never>?
        lock.lock()
        continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(returning: nil)
    }
}

protocol ClawGatewayReadinessTransport: Sendable {
    func requestReadiness(
        request: ClawGatewayReadinessTransportRequest,
        timeoutNanoseconds: UInt64
    ) async throws -> ClawGatewayReadinessTransportResult
}

final class ClawGatewayReadinessTransportFake: @unchecked Sendable, ClawGatewayReadinessTransport {
    enum Outcome: Equatable, Sendable {
        case success
        case connectionFailed
        case timedOut
        case cancelled
        case invalidResponse
        case waitForRelease
    }

    let outcome: Outcome
    let response: ClawGatewayReadinessResponse?
    private let releaseSignal = ClawGatewayReadinessSignal()
    private let callSignal = ClawGatewayReadinessSignal()
    private let closeSignal = ClawGatewayReadinessSignal()
    private let stateLock = NSLock()
    private var didClose = false
    private var _callCount = 0
    private var _requestBodyCount = 0
    private var _responseCount = 0
    private var _closeCount = 0
    private var _timeoutCount = 0
    private var _cancelCount = 0
    private var _requestBodies: [String] = []
    private var _headerNames: [[String]] = []
    private var _authorizationHeaderPresent: [Bool] = []

    var callCount: Int {
        withStateLock { _callCount }
    }

    var requestBodyCount: Int {
        withStateLock { _requestBodyCount }
    }

    var responseCount: Int {
        withStateLock { _responseCount }
    }

    var closeCount: Int {
        withStateLock { _closeCount }
    }

    var timeoutCount: Int {
        withStateLock { _timeoutCount }
    }

    var cancelCount: Int {
        withStateLock { _cancelCount }
    }

    var requestBodies: [String] {
        withStateLock { _requestBodies }
    }

    var headerNames: [[String]] {
        withStateLock { _headerNames }
    }

    var authorizationHeaderPresent: [Bool] {
        withStateLock { _authorizationHeaderPresent }
    }

    init(
        outcome: Outcome = .success,
        response: ClawGatewayReadinessResponse? = nil
    ) {
        self.outcome = outcome
        self.response = response
    }

    @discardableResult
    func waitForCall(timeoutNanoseconds: UInt64 = 1_000_000_000) async -> Bool {
        guard callCount == 0 else {
            return true
        }
        return await waitForClawGatewayReadinessSignal(
            callSignal,
            timeoutNanoseconds: timeoutNanoseconds
        )
    }

    @discardableResult
    func waitForClose(timeoutNanoseconds: UInt64 = 1_000_000_000) async -> Bool {
        guard closeCount == 0 else {
            return true
        }
        return await waitForClawGatewayReadinessSignal(
            closeSignal,
            timeoutNanoseconds: timeoutNanoseconds
        )
    }

    func release() {
        releaseSignal.signal()
    }

    func requestReadiness(
        request: ClawGatewayReadinessTransportRequest,
        timeoutNanoseconds: UInt64
    ) async throws -> ClawGatewayReadinessTransportResult {
        defer {
            closeOnce()
        }

        guard Task.isCancelled == false else {
            incrementCancelCount()
            throw ClawGatewayReadinessTransportError.cancelled
        }

        let encodedBody = try request.body.encodedData()
        withStateLock {
            _callCount += 1
            _requestBodyCount += 1
            _requestBodies.append(String(data: encodedBody, encoding: .utf8) ?? "")
            _headerNames.append(request.headers.keys.sorted())
            _authorizationHeaderPresent.append(request.authorizationHeaderPresent)
        }
        callSignal.signal()

        if outcome == .waitForRelease {
            let released = await waitForClawGatewayReadinessSignal(
                releaseSignal,
                timeoutNanoseconds: timeoutNanoseconds
            )
            if Task.isCancelled || released == false {
                if Task.isCancelled {
                    incrementCancelCount()
                    throw ClawGatewayReadinessTransportError.cancelled
                }
                incrementTimeoutCount()
                throw ClawGatewayReadinessTransportError.timedOut
            }
        }

        switch outcome {
        case .success, .waitForRelease:
            let response = response ?? .defaultResponse(requestNonce: request.body.requestNonce)
            incrementResponseCount()
            guard response.requestNonce == request.body.requestNonce else {
                throw ClawGatewayReadinessTransportError.nonceMismatch
            }
            guard (try? response.encodedData()) != nil else {
                throw ClawGatewayReadinessTransportError.invalidResponse
            }
            closeOnce()
            let counts = stateSnapshot()
            return ClawGatewayReadinessTransportResult(
                response: response,
                requestCount: counts.callCount,
                responseCount: counts.responseCount,
                closeCount: counts.closeCount,
                didSendApplicationMessage: true
            )
        case .connectionFailed:
            throw ClawGatewayReadinessTransportError.connectionFailed
        case .timedOut:
            incrementTimeoutCount()
            throw ClawGatewayReadinessTransportError.timedOut
        case .cancelled:
            incrementCancelCount()
            throw ClawGatewayReadinessTransportError.cancelled
        case .invalidResponse:
            incrementResponseCount()
            throw ClawGatewayReadinessTransportError.invalidResponse
        }
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func incrementResponseCount() {
        withStateLock {
            _responseCount += 1
        }
    }

    private func incrementTimeoutCount() {
        withStateLock {
            _timeoutCount += 1
        }
    }

    private func incrementCancelCount() {
        withStateLock {
            _cancelCount += 1
        }
    }

    private func closeOnce() {
        let shouldSignal = withStateLock { () -> Bool in
            guard didClose == false else {
                return false
            }
            didClose = true
            _closeCount += 1
            return true
        }
        if shouldSignal {
            closeSignal.signal()
        }
    }

    private func stateSnapshot() -> (
        callCount: Int,
        responseCount: Int,
        closeCount: Int
    ) {
        withStateLock {
            (_callCount, _responseCount, _closeCount)
        }
    }
}

@MainActor
final class ClawStore: ObservableObject {
    private struct MissionRunResolution {
        var task: ClawMobileTask?
        var session: ClawGatewaySession?
        var liveRequest: ClawGatewayLiveRequest?
        var events: [ClawGatewayEvent]
        var connectionState: ClawGatewayConnectionState
    }

    private struct ContinuationReceiptEntry {
        var handle: String
        var localSessionID: UUID
        var offer: ClawGatewayContinuationOffer
    }

    private struct ExplicitResumeIntent {
        var taskID: UUID
        var sessionID: UUID
        var requestID: UUID
        var profileDigest: String
        var sessionUpdatedAt: Date
        var continuationFingerprint: String
        var createdAt: Date
    }

    private struct ExplicitResumeContext {
        var taskID: UUID
        var sessionID: UUID
        var requestID: UUID
        var profileDigest: String
        var sessionUpdatedAt: Date
        var continuationFingerprint: String
        var bindingDigest: String
    }

    private struct GatewayTransportProbeContext {
        var request: ClawGatewayLiveRequest
        var bindingDigest: String
        var endpoint: String
    }

    private struct GatewayReadinessContext {
        var endpoint: String
        var safeEndpointDisplay: String
        var token: String
        var deviceName: String
        var bindingDigest: String
    }

    @Published private(set) var model: LocalClawModel
    @Published private(set) var validation: ArtifactValidationResult
    @Published var selectedCategory: ClawCapabilityCategory?
    @Published var selectedSkill: ClawSkill?
    @Published var query: String
    @Published private(set) var messages: [ChatMessage]
    @Published private(set) var documents: [WorkspaceContext]
    @Published private(set) var skills: [ClawSkill]
    @Published private(set) var automationTargets: [AutomationTarget]
    @Published var gatewayURL: String {
        didSet { invalidateGatewayConfigurationAuthorization() }
    }
    @Published var gatewayToken: String {
        didSet { invalidateGatewayConfigurationAuthorization() }
    }
    @Published private(set) var gatewayConfigurationState: ClawGatewayConfigurationState = .notSaved
    @Published private(set) var lastAutomationDraft: String
    @Published private(set) var phoneAgentCapabilities: [PhoneAgentCapability]
    @Published var phoneAgentCommand: String {
        didSet {
            if phoneAgentCommand != oldValue {
                modelPlanningCommandRevision &+= 1
                invalidateModelPlanning()
            }
        }
    }
    @Published private(set) var phoneAgentPlan: PhoneAgentPlan
    @Published private(set) var modelPlanningPhase: ClawModelPlanningPhase = .idle
    @Published private(set) var modelPlanningUsage: ClawModelPlanningUsage?
    @Published private(set) var phoneAgentExecutionLog: String
    @Published private(set) var clawGatewayProfile: ClawGatewayProfile
    @Published private(set) var clawMobileTasks: [ClawMobileTask] {
        didSet { reconcileArtifactPreview() }
    }
    @Published private(set) var lastClawMobileEnvelope: String
    @Published private(set) var clawGatewaySessions: [ClawGatewaySession] {
        didSet { reconcileArtifactPreview() }
    }
    @Published private(set) var artifactPreviewState: ClawArtifactPreviewState = .idle
    @Published private(set) var lastGatewayEvent: String
    @Published var gatewayDispatchMode: ClawGatewayDispatchMode {
        didSet { advanceLiveGatewayPresentationGeneration() }
    }
    @Published private(set) var gatewayConnectionState: ClawGatewayConnectionState
    @Published private(set) var lastGatewayLiveRequest: ClawGatewayLiveRequest?
    @Published private(set) var gatewayEvents: [ClawGatewayEvent]
    @Published private(set) var autonomousLoop: ClawAutonomousLoopState
    @Published private(set) var continuationDraft: ClawContinuationDraft?
    @Published private(set) var gatewayTransportProbeState: ClawGatewayTransportProbeSummary
    var canRetryLatestGatewayFailures: Bool {
        guard let session = clawGatewaySessions.first else { return false }
        return simulatedGatewaySessionIDs.contains(session.id) && session.retryableCount > 0
    }
    @Published private(set) var gatewayReadinessState: ClawGatewayReadinessSummary
    @Published private(set) var missionRunCheckpointPresentationSummary: ClawMissionRunCheckpointPresentationSummary

    private let artifactDirectoryURL: URL
    private let missionRunCheckpointStore: any ClawMissionRunCheckpointStore
    private let gatewayConfigurationStore: any ClawGatewayConfigurationStore
    private var appliedGatewayToken = ""
    private var gatewayConnectionSessionID: UUID?
    private var liveGatewayPresentationGeneration = 0
    private var liveGatewaySessionGenerations: [UUID: Int] = [:]
    private struct DetachedLivePresentation {
        let session: ClawGatewaySession
        let request: ClawGatewayLiveRequest?
        let events: [ClawGatewayEvent]
        let connectionState: ClawGatewayConnectionState
    }
    private var detachedLivePresentations: [UUID: DetachedLivePresentation] = [:]
    private var simulatedGatewaySessionIDs: Set<UUID>
    private struct OrdinaryTaskApproval {
        let taskDigest: String
        let profileDigest: String
    }
    private var ordinaryTaskApprovals: [UUID: OrdinaryTaskApproval] = [:]
    private var continuationReceipts: [String: ContinuationReceiptEntry]
    private var continuationApprovalRecords: [UUID: ClawContinuationApprovalRecord]
    private var frozenContinuationEnvelopes: [UUID: String]
    private var explicitResumeIntent: ExplicitResumeIntent?
    private var gatewayTransportProbeGeneration: Int
    private var gatewayTransportProbeReviewFocus: ClawMissionRunReviewFocus?
    private var gatewayReadinessGeneration: Int
    private var gatewayReadinessReviewFocus: ClawMissionRunReviewFocus?
    private var gatewayReadinessTransportTask: Task<ClawGatewayReadinessTransportResult, Error>?
    private var gatewayReadinessStateBindingDigest: String?
    private var missionRunCheckpoint: ClawMissionRunCheckpoint?
    private var lastMissionRunCheckpointAttempt: ClawMissionRunCheckpoint?
    private var modelPlanningTask: Task<Data, Error>?
    private var modelPlanningUsesArtifactPreview = false
    private var modelPlanningGeneration = 0
    private var modelPlanningCommandRevision = 0
    private var artifactPreviewTask: Task<Data, Error>?
    private var artifactPreviewGeneration = 0
    private var acceptedModelPlanID: UUID?
    private var acceptedModelPlanProfile: String?
    private var acceptedModelPlanCommandRevision: Int?
    // Model-provided execution fields need an explicit typed Apply before live approval.
    private var modelParameterReviewsRequired: [UUID: Set<UUID>] = [:]

    init(
        model: LocalClawModel? = nil,
        artifactDirectoryURL: URL = ModelArtifactStore.defaultDirectoryURL(),
        autoScanLocalArtifacts: Bool = true,
        checkpointStore: any ClawMissionRunCheckpointStore = ClawNoopMissionRunCheckpointStore(),
        gatewayConfigurationStore: any ClawGatewayConfigurationStore = ClawNoopGatewayConfigurationStore()
    ) {
        let resolvedModel = model ?? ClawStore.defaultModel
        let capabilities = ClawStore.defaultPhoneAgentCapabilities
        let starterCommand = "接管我的电脑，打开浏览器搜索竞品信息，整理成表格后发到 Slack"
        self.model = resolvedModel
        self.artifactDirectoryURL = artifactDirectoryURL
        self.missionRunCheckpointStore = checkpointStore
        self.gatewayConfigurationStore = gatewayConfigurationStore
        self.validation = LocalArtifactValidator.validate(
            manifest: resolvedModel.artifactManifest,
            presentFiles: []
        )
        self.selectedCategory = nil
        self.selectedSkill = ClawStore.defaultSkills.first
        self.query = ""
        self.messages = ClawStore.initialMessages
        self.documents = ClawStore.defaultDocuments
        self.skills = ClawStore.defaultSkills
        self.automationTargets = ClawStore.defaultAutomationTargets
        self.gatewayURL = ""
        self.gatewayToken = ""
        self.lastAutomationDraft = "尚未生成自动化 payload。"
        self.phoneAgentCapabilities = capabilities
        self.phoneAgentCommand = starterCommand
        self.phoneAgentPlan = PhoneAgentPlanner.makePlan(
            command: starterCommand,
            capabilities: capabilities
        )
        self.phoneAgentExecutionLog = "尚未执行 Claw 电脑接管计划。"
        self.clawGatewayProfile = ClawStore.defaultClawGatewayProfile
        self.clawMobileTasks = []
        self.lastClawMobileEnvelope = "尚未生成 Claw computer-control envelope。"
        self.clawGatewaySessions = []
        self.lastGatewayEvent = "尚未创建 Claw Gateway session。"
        self.gatewayDispatchMode = .simulatedEventStream
        self.gatewayConnectionState = .idle
        self.lastGatewayLiveRequest = nil
        self.gatewayEvents = []
        self.gatewayConnectionSessionID = nil
        self.simulatedGatewaySessionIDs = []
        self.continuationDraft = nil
        self.continuationReceipts = [:]
        self.continuationApprovalRecords = [:]
        self.frozenContinuationEnvelopes = [:]
        self.explicitResumeIntent = nil
        self.gatewayTransportProbeState = .unavailable
        self.gatewayTransportProbeGeneration = 0
        self.gatewayTransportProbeReviewFocus = nil
        self.gatewayReadinessState = .unavailable
        self.gatewayReadinessGeneration = 0
        self.gatewayReadinessReviewFocus = nil
        self.gatewayReadinessTransportTask = nil
        self.gatewayReadinessStateBindingDigest = nil
        self.missionRunCheckpoint = nil
        self.lastMissionRunCheckpointAttempt = nil
        self.missionRunCheckpointPresentationSummary = .none
        self.autonomousLoop = ClawAutonomousLoopState(
            phase: .idle,
            runMode: .simulatedEventStream,
            iteration: 0,
            maxIterations: 3,
            command: starterCommand,
            statusLine: "自治循环空闲。输入任务后可一键生成计划、排队任务并等待审批。",
            lastDecision: "尚未启动。",
            requiresUserApproval: false
        )

        if autoScanLocalArtifacts {
            scanLocalArtifacts()
        }
        reloadSavedGatewayConfiguration()
        loadMissionRunCheckpoint()
    }

    var visibleSkills: [ClawSkill] {
        guard let selectedCategory else {
            return skills
        }
        return skills.filter { $0.category == selectedCategory }
    }

    var rankedSkills: [ClawSkill] {
        skills.sorted {
            if $0.popularity == $1.popularity {
                return $0.runCount > $1.runCount
            }
            return $0.popularity > $1.popularity
        }
    }

    var installedStatusText: String {
        "\(model.installState.title) / \(validation.availability.title)"
    }

    var phoneAgentBoundaryText: String {
        "这个原型把 iPhone 当作 Claw 控制台：手机负责下达任务、审批高风险动作和查看审计；真正的电脑接管由用户自托管的 Claw Gateway 在桌面端执行。"
    }

    var clawMobileStatusText: String {
        "\(clawGatewayProfile.securityMode.title) / \(clawMobileTasks.count) 个任务 / \(clawGatewaySessions.count) 个会话"
    }

    var gatewayConnectionText: String {
        "\(gatewayDispatchMode.title) / \(gatewayConnectionState.title)"
    }

    var missionRunLiveGatewayHealthStrip: ClawMissionRunLiveGatewayHealthStrip {
        gatewayLiveHealthSummary.asMissionRunHealthStrip()
    }

    var gatewayTransportProbeSummary: ClawGatewayTransportProbeSummary {
        currentGatewayTransportProbeSummary(for: gatewayTransportProbeReviewFocus)
    }

    func gatewayTransportProbeSummary(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> ClawGatewayTransportProbeSummary {
        currentGatewayTransportProbeSummary(for: reviewFocus)
    }

    func updateGatewayTransportProbeReviewFocus(_ reviewFocus: ClawMissionRunReviewFocus?) {
        guard gatewayTransportProbeReviewFocus != reviewFocus else {
            return
        }
        gatewayTransportProbeReviewFocus = reviewFocus
        gatewayTransportProbeGeneration &+= 1
    }

    var gatewayReadinessSummary: ClawGatewayReadinessSummary {
        currentGatewayReadinessSummary(for: gatewayReadinessReviewFocus)
    }

    func gatewayReadinessSummary(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> ClawGatewayReadinessSummary {
        currentGatewayReadinessSummary(for: reviewFocus)
    }

    func updateGatewayReadinessReviewFocus(_ reviewFocus: ClawMissionRunReviewFocus?) {
        guard gatewayReadinessReviewFocus != reviewFocus else {
            return
        }
        cancelGatewayReadinessTransport()
        gatewayReadinessReviewFocus = reviewFocus
        gatewayReadinessGeneration &+= 1
    }

    var continuationAuthorizationFingerprintForTesting: String {
        continuationAuthorizationFingerprint()
    }

    var continuationReceiptCountForTesting: Int {
        continuationReceipts.count
    }

    var frozenContinuationEnvelopeCountForTesting: Int {
        frozenContinuationEnvelopes.count
    }

    var continuationApprovalRecordCountForTesting: Int {
        continuationApprovalRecords.count
    }

    var gatewayTransportProbeReviewFocusForTesting: ClawMissionRunReviewFocus? {
        gatewayTransportProbeReviewFocus
    }

    var gatewayTransportProbeGenerationForTesting: Int {
        gatewayTransportProbeGeneration
    }

    var gatewayReadinessReviewFocusForTesting: ClawMissionRunReviewFocus? {
        gatewayReadinessReviewFocus
    }

    var gatewayReadinessGenerationForTesting: Int {
        gatewayReadinessGeneration
    }

    var missionRunCheckpointForTesting: ClawMissionRunCheckpoint? {
        missionRunCheckpoint
    }

    func clearLastMissionRunCheckpoint() {
        switch missionRunCheckpointStore.clear() {
        case .cleared:
            missionRunCheckpoint = nil
            lastMissionRunCheckpointAttempt = nil
            missionRunCheckpointPresentationSummary = .none
        case .failed:
            missionRunCheckpointPresentationSummary = .make(
                state: .writeFailed,
                checkpoint: missionRunCheckpoint,
                canClear: true
            )
        case .unavailable:
            missionRunCheckpointPresentationSummary = .make(
                state: .unavailable,
                checkpoint: missionRunCheckpoint,
                canClear: missionRunCheckpoint != nil
            )
        }
    }

    var gatewayLiveHealthSummary: ClawGatewayLiveHealthSummary {
        let resolution = missionRunResolution
        return ClawGatewayLiveHealthSummary.make(
            request: resolution.liveRequest,
            connectionState: resolution.connectionState,
            events: resolution.events,
            latestSession: resolution.session
        )
    }

    var gatewayPairingDiagnosticsSummary: ClawGatewayPairingDiagnosticsSummary {
        makeGatewayPairingDiagnosticsSummary()
    }

    var gatewayResumeIntentPresentationSummary: ClawGatewayResumeIntentPresentationSummary {
        makeGatewayResumeIntentPresentationSummary()
    }

    @discardableResult
    func probeLiveGatewayTransport<T: ClawGatewayProbeTransport>(
        transport: T = URLSessionClawGatewayTransport(),
        timeoutNanoseconds: UInt64 = 3_000_000_000,
        reviewFocus: ClawMissionRunReviewFocus? = nil
    ) async -> Bool {
        guard reviewFocus == nil || reviewFocus == gatewayTransportProbeReviewFocus else {
            return false
        }
        let effectiveReviewFocus = reviewFocus ?? gatewayTransportProbeReviewFocus
        guard let context = gatewayTransportProbeContext(for: effectiveReviewFocus),
              context.request.canAttemptLive else {
            resetGatewayTransportProbeState(for: effectiveReviewFocus)
            return false
        }

        let current = currentGatewayTransportProbeSummary(for: effectiveReviewFocus)
        guard current.bindingDigest == context.bindingDigest,
              current.state != .probing,
              current.state != .stale else {
            return false
        }

        gatewayTransportProbeGeneration &+= 1
        let generation = gatewayTransportProbeGeneration
        gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
            state: .probing,
            endpoint: context.endpoint,
            bindingDigest: context.bindingDigest,
            canProbe: false,
            status: "正在检查当前 Live Gateway transport。",
            guidance: "只建立独立 socket 并发送一次 control-frame ping；不发送任务、不执行电脑动作、不自动配对或重试。"
        )

        do {
            let result = try await transport.probeTransport(
                request: context.request,
                timeoutNanoseconds: timeoutNanoseconds
            )
            guard Task.isCancelled == false,
                  generation == gatewayTransportProbeGeneration,
                  let currentContext = gatewayTransportProbeContext(for: effectiveReviewFocus),
                  currentContext.bindingDigest == context.bindingDigest else {
                return false
            }

            guard result.pingCount == 1,
                  result.didSendApplicationMessage == false,
                  result.didCloseSocket else {
                gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
                    state: .failed,
                    endpoint: context.endpoint,
                    bindingDigest: context.bindingDigest,
                    diagnostic: "probe_contract_failed",
                    canProbe: true,
                    status: "Live Gateway transport 探测失败。",
                    guidance: "探测合同未满足；没有任务、Gateway action、session、event 或 artifact 副作用。"
                )
                return false
            }

            gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
                state: .transportReachable,
                endpoint: context.endpoint,
                bindingDigest: context.bindingDigest,
                pingCount: result.pingCount,
                latencyMilliseconds: result.latencyMilliseconds,
                canProbe: true,
                status: "Live Gateway transport 可达。",
                guidance: "一次 control-frame ping 已成功；这不等于 Gateway 已配对、已授权、已收到任务或允许执行电脑动作。"
            )
            return true
        } catch {
            guard generation == gatewayTransportProbeGeneration,
                  let currentContext = gatewayTransportProbeContext(for: effectiveReviewFocus),
                  currentContext.bindingDigest == context.bindingDigest else {
                return false
            }
            let diagnostic: String
            if Task.isCancelled {
                diagnostic = ClawGatewayTransportProbeError.cancelled.diagnostic
            } else if let probeError = error as? ClawGatewayTransportProbeError {
                diagnostic = probeError.diagnostic
            } else {
                diagnostic = "probe_failed"
            }
            gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
                state: .failed,
                endpoint: context.endpoint,
                bindingDigest: context.bindingDigest,
                diagnostic: diagnostic,
                canProbe: true,
                status: "Live Gateway transport 探测失败。",
                guidance: "只记录固定脱敏诊断；不会发送任务、执行电脑动作、模拟回退、自动配对或自动重试。"
            )
            return false
        }
    }

    @discardableResult
    func requestGatewayReadiness<T: ClawGatewayReadinessTransport>(
        transport: T = URLSessionClawGatewayTransport(),
        timeoutNanoseconds: UInt64 = 3_000_000_000,
        reviewFocus: ClawMissionRunReviewFocus? = nil
    ) async -> Bool {
        guard reviewFocus == nil || reviewFocus == gatewayReadinessReviewFocus else {
            return false
        }
        let effectiveReviewFocus = reviewFocus ?? gatewayReadinessReviewFocus
        guard let context = gatewayReadinessContext(for: effectiveReviewFocus) else {
            gatewayReadinessState = .unavailable
            gatewayReadinessStateBindingDigest = nil
            return false
        }
        let current = currentGatewayReadinessSummary(for: effectiveReviewFocus)
        guard current.state != .requesting,
              current.state != .stale,
              current.canRequest else {
            return false
        }

        let nonce = makeGatewayReadinessNonce()
        let body: ClawGatewayReadinessRequest
        do {
            body = try ClawGatewayReadinessRequest(requestNonce: nonce)
        } catch {
            gatewayReadinessState = ClawGatewayReadinessSummary.make(
                state: .failed,
                endpoint: context.safeEndpointDisplay,
                diagnostic: ClawGatewayReadinessSchemaError.invalidRequest.diagnostic,
                status: "Gateway readiness 请求未生成。",
                guidance: "只记录固定脱敏诊断；不会发送任务或改变当前 Mission。",
                canRequest: true
            )
            gatewayReadinessStateBindingDigest = context.bindingDigest
            return false
        }

        var headers = [
            "X-Claw-Control-Plane": ClawGatewayReadinessRequest.controlPlane,
            "X-Claw-Device": context.deviceName
        ]
        if context.token.isEmpty == false {
            headers["Authorization"] = "Bearer \(context.token)"
        }
        let request = ClawGatewayReadinessTransportRequest(
            endpoint: context.endpoint,
            safeEndpointDisplay: context.safeEndpointDisplay,
            headers: headers,
            body: body,
            bindingDigest: context.bindingDigest
        )

        gatewayReadinessGeneration &+= 1
        let generation = gatewayReadinessGeneration
        gatewayReadinessStateBindingDigest = context.bindingDigest
        gatewayReadinessState = ClawGatewayReadinessSummary.make(
            state: .requesting,
            endpoint: context.safeEndpointDisplay,
            status: "正在读取当前 Gateway readiness。",
            guidance: "只发送一条固定 readiness request，等待一条固定回应后关闭连接；不发送任务、不创建 session/event/artifact、不执行电脑动作。",
            canRequest: false
        )

        let transportTask = Task<ClawGatewayReadinessTransportResult, Error> {
            try await transport.requestReadiness(
                request: request,
                timeoutNanoseconds: timeoutNanoseconds
            )
        }
        gatewayReadinessTransportTask = transportTask
        defer {
            if generation == gatewayReadinessGeneration {
                gatewayReadinessTransportTask = nil
            }
        }

        do {
            let result = try await withTaskCancellationHandler(operation: {
                await Task.yield()
                return try await transportTask.value
            }, onCancel: {
                transportTask.cancel()
            })
            guard Task.isCancelled == false,
                  generation == gatewayReadinessGeneration,
                  let currentContext = gatewayReadinessContext(for: effectiveReviewFocus),
                  currentContext.bindingDigest == context.bindingDigest else {
                return false
            }
            guard result.requestCount == 1,
                  result.responseCount == 1,
                  result.closeCount == 1,
                  result.didSendApplicationMessage,
                  result.response.requestNonce == request.body.requestNonce,
                  let encodedResponse = try? result.response.encodedData(),
                  let decodedResponse = try? JSONDecoder.clawGateway.decode(
                      ClawGatewayReadinessResponse.self,
                      from: encodedResponse
                  ),
                  decodedResponse == result.response else {
                throw ClawGatewayReadinessTransportError.contractViolation
            }

            let response = result.response
            gatewayReadinessState = ClawGatewayReadinessSummary.make(
                state: .attested,
                endpoint: context.safeEndpointDisplay,
                assessment: response.assessment,
                tokenHeader: response.tokenHeader,
                capabilities: response.capabilities,
                policies: response.policies,
                effects: response.effects,
                redaction: response.redaction,
                status: "已收到 Gateway readiness 回应 · \(response.assessment.title)。",
                guidance: readinessGuidance(for: response),
                canRequest: true
            )
            return true
        } catch {
            guard generation == gatewayReadinessGeneration,
                  let currentContext = gatewayReadinessContext(for: effectiveReviewFocus),
                  currentContext.bindingDigest == context.bindingDigest else {
                return false
            }
            let diagnostic: String
            if Task.isCancelled {
                diagnostic = ClawGatewayReadinessTransportError.cancelled.diagnostic
            } else if let readinessError = error as? ClawGatewayReadinessTransportError {
                diagnostic = readinessError.diagnostic
            } else {
                diagnostic = ClawGatewayReadinessTransportError.connectionFailed.diagnostic
            }
            gatewayReadinessState = ClawGatewayReadinessSummary.make(
                state: .failed,
                endpoint: context.safeEndpointDisplay,
                diagnostic: diagnostic,
                status: "Gateway readiness 读取失败。",
                guidance: "只记录固定脱敏诊断；等待下一次用户点击，不会自动重连、重试、发送任务或执行电脑动作。",
                canRequest: true
            )
            return false
        }
    }

    private func currentGatewayReadinessSummary(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> ClawGatewayReadinessSummary {
        guard let context = gatewayReadinessContext(for: reviewFocus) else {
            return .unavailable
        }
        guard isValidProbeEndpoint(context.endpoint),
              context.token.isEmpty == false,
              clawGatewayProfile.tokenFingerprint != "unset" else {
            return ClawGatewayReadinessSummary.make(
                state: .notConfigured,
                endpoint: context.safeEndpointDisplay,
                status: "Gateway readiness 尚未配置。",
                guidance: "需要合法 ws:// 或 wss:// endpoint 与运行时 header；配置本身不代表 pairing、authorization 或电脑可控。",
                canRequest: false
            )
        }

        guard gatewayReadinessStateBindingDigest == context.bindingDigest else {
            if gatewayReadinessState.state == .requesting {
                return ClawGatewayReadinessSummary.make(
                    state: .stale,
                    endpoint: context.safeEndpointDisplay,
                    status: "旧的 Gateway readiness 请求已过期。",
                    guidance: "当前 Mission、profile 或复核 scope 已变化；旧回应不会覆盖当前状态，也不会继续打开连接。",
                    canRequest: false
                )
            }
            return ClawGatewayReadinessSummary.make(
                state: .ready,
                endpoint: context.safeEndpointDisplay,
                status: "Gateway readiness 等待用户读取。",
                guidance: "点击后只发送一条固定 request 并读取一条固定回应；不表示 pairing、authorization 或任务成功。",
                canRequest: true
            )
        }
        return gatewayReadinessState
    }

    private func gatewayReadinessContext(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> GatewayReadinessContext? {
        let resolution = missionRunResolution
        guard let task = resolution.task else {
            return nil
        }
        let endpoint = clawGatewayProfile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = gatewayConfigurationIsReady ? appliedGatewayToken : ""
        let parts = [
            task.id.uuidString,
            task.status.rawValue,
            ClawContinuationContract.sha256(task.command),
            resolution.session?.id.uuidString ?? "none",
            resolution.session?.taskID.uuidString ?? "none",
            resolution.session?.status.rawValue ?? "none",
            String(resolution.session?.updatedAt.timeIntervalSinceReferenceDate ?? 0),
            resolution.liveRequest?.id.uuidString ?? "none",
            resolution.liveRequest?.sessionID?.uuidString ?? "none",
            String(resolution.events.count),
            String(resolution.events.map(\.sequence).max() ?? 0),
            endpoint,
            clawGatewayProfile.tokenFingerprint,
            ClawMobileBridge.tokenFingerprint(for: token),
            liveGatewayProfileDigest(),
            continuationAuthorizationFingerprint(),
            reviewFocusBindingDigest(reviewFocus),
            autonomousLoop.phase.rawValue,
            String(autonomousLoop.iteration),
            autonomousLoop.taskID?.uuidString ?? "none",
            autonomousLoop.sessionID?.uuidString ?? "none"
        ]
        return GatewayReadinessContext(
            endpoint: endpoint,
            safeEndpointDisplay: ClawGatewayLiveRequest.safeEndpointDisplay(endpoint),
            token: token,
            deviceName: clawGatewayProfile.deviceName,
            bindingDigest: ClawContinuationContract.sha256(parts.joined(separator: "|"))
        )
    }

    private func makeGatewayReadinessNonce() -> String {
        let bytes = (0..<18).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func readinessGuidance(
        for response: ClawGatewayReadinessResponse
    ) -> String {
        let tokenText = response.tokenHeader == .acceptedForThisRequest
            ? "本次 header 已被接受"
            : "本次不要求 token header"
        return "\(tokenText)，只代表本次 readiness 请求语义，不代表 pairing、authorization、trusted 或电脑可控；assessment 仅是 Gateway 固定脱敏自报。transport reachable、readiness 回应和任务执行状态彼此独立。"
    }

    private func resetGatewayReadinessState() {
        cancelGatewayReadinessTransport()
        gatewayReadinessGeneration &+= 1
        gatewayReadinessStateBindingDigest = nil
        guard let context = gatewayReadinessContext(for: gatewayReadinessReviewFocus) else {
            gatewayReadinessState = .unavailable
            return
        }
        guard isValidProbeEndpoint(context.endpoint),
              context.token.isEmpty == false,
              clawGatewayProfile.tokenFingerprint != "unset" else {
            gatewayReadinessState = ClawGatewayReadinessSummary.make(
                state: .notConfigured,
                endpoint: context.safeEndpointDisplay,
                status: "Gateway readiness 尚未配置。",
                guidance: "需要合法 ws:// 或 wss:// endpoint 与运行时 header；不会因为配置存在就自动发送请求。",
                canRequest: false
            )
            return
        }
        gatewayReadinessState = ClawGatewayReadinessSummary.make(
            state: .ready,
            endpoint: context.safeEndpointDisplay,
            status: "Gateway readiness 等待用户读取。",
            guidance: "用户点击后只读取固定脱敏状态；不发送任务、不创建 session/event/artifact、不执行电脑动作。",
            canRequest: true
        )
    }

    private func cancelGatewayReadinessTransport() {
        gatewayReadinessTransportTask?.cancel()
        gatewayReadinessTransportTask = nil
    }

    private func currentGatewayTransportProbeSummary(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> ClawGatewayTransportProbeSummary {
        guard let context = gatewayTransportProbeContext(for: reviewFocus) else {
            return .unavailable
        }
        guard context.request.canAttemptLive else {
            return ClawGatewayTransportProbeSummary.make(
                state: .notConfigured,
                endpoint: context.endpoint,
                bindingDigest: context.bindingDigest,
                canProbe: false,
                status: "Live Gateway transport 探测未配置。",
                guidance: "需要合法 ws:// 或 wss:// endpoint 与运行时 token；不会因为配置存在就发送网络请求。"
            )
        }

        guard gatewayTransportProbeState.bindingDigest == context.bindingDigest else {
            if gatewayTransportProbeState.state == .probing {
                return ClawGatewayTransportProbeSummary.make(
                    state: .stale,
                    endpoint: context.endpoint,
                    bindingDigest: gatewayTransportProbeState.bindingDigest,
                    canProbe: false,
                    status: "旧的 Live Gateway 探测结果已过期。",
                    guidance: "当前 task/session/profile 已变化；旧 probe 结果不会覆盖当前 Mission，也不会继续打开 socket。"
                )
            }
            return ClawGatewayTransportProbeSummary.make(
                state: .ready,
                endpoint: context.endpoint,
                bindingDigest: context.bindingDigest,
                canProbe: true,
                status: "Live Gateway transport 探测待用户触发。",
                guidance: "点击后只发送一次 control-frame ping；可达不等于已配对、已授权或任务成功。"
            )
        }
        return gatewayTransportProbeState
    }

    private func gatewayTransportProbeContext(
        for reviewFocus: ClawMissionRunReviewFocus?
    ) -> GatewayTransportProbeContext? {
        let resolution = missionRunResolution
        guard let task = resolution.task else {
            return nil
        }
        var request = ClawGatewayLiveClient.makeRequest(
            task: task,
            profile: clawGatewayProfile,
            envelopeJSON: "",
            rawToken: gatewayConfigurationIsReady ? appliedGatewayToken : "",
            sessionID: resolution.session?.id
        )
        if task.status == .blocked {
            request.canAttemptLive = false
        }
        request.canAttemptLive = request.canAttemptLive && gatewayConfigurationIsReady
        let digestParts = [
            task.id.uuidString,
            task.status.rawValue,
            ClawContinuationContract.sha256(task.command),
            (sessionScopeID(task: task, session: resolution.session)?.uuidString ?? "none"),
            resolution.session?.id.uuidString ?? "none",
            resolution.session?.taskID.uuidString ?? "none",
            resolution.session?.status.rawValue ?? "none",
            String(resolution.session?.updatedAt.timeIntervalSinceReferenceDate ?? 0),
            resolution.liveRequest?.id.uuidString ?? "none",
            resolution.liveRequest?.sessionID?.uuidString ?? "none",
            String(resolution.liveRequest?.createdAt.timeIntervalSinceReferenceDate ?? 0),
            ClawContinuationContract.sha256(resolution.liveRequest?.endpoint ?? "none"),
            resolution.liveRequest?.taskID.uuidString ?? "none",
            resolution.liveRequest?.requestPath ?? "none",
            resolution.liveRequest?.transport ?? "none",
            String(resolution.liveRequest?.bodyBytes ?? 0),
            String(task.createdAt.timeIntervalSinceReferenceDate),
            String(resolution.events.count),
            String(resolution.events.map(\.sequence).max() ?? 0),
            liveGatewayProfileDigest(),
            continuationAuthorizationFingerprint(),
            reviewFocusBindingDigest(reviewFocus),
            String(resolution.session?.createdAt.timeIntervalSinceReferenceDate ?? 0),
            autonomousLoop.phase.rawValue,
            String(autonomousLoop.iteration),
            String(autonomousLoop.requiresUserApproval),
            autonomousLoop.taskID?.uuidString ?? "none",
            autonomousLoop.sessionID?.uuidString ?? "none"
        ]
        return GatewayTransportProbeContext(
            request: request,
            bindingDigest: ClawContinuationContract.sha256(digestParts.joined(separator: "|")),
            endpoint: request.safeEndpointDisplay
        )
    }

    private func sessionScopeID(task: ClawMobileTask, session: ClawGatewaySession?) -> UUID? {
        session?.id ?? task.id
    }

    private func reviewFocusBindingDigest(_ reviewFocus: ClawMissionRunReviewFocus?) -> String {
        guard let reviewFocus else {
            return "none"
        }
        return ClawContinuationContract.sha256(
            "\(reviewFocus.scopeID.uuidString)|\(ClawContinuationContract.sha256(reviewFocus.reviewKind))"
        )
    }

    private func isValidProbeEndpoint(_ endpoint: String) -> Bool {
        ClawGatewayConfiguration.validatedEndpoint(endpoint) != nil
    }

    private func resetGatewayTransportProbeState(
        for reviewFocus: ClawMissionRunReviewFocus? = nil
    ) {
        gatewayTransportProbeGeneration &+= 1
        guard let context = gatewayTransportProbeContext(for: reviewFocus ?? gatewayTransportProbeReviewFocus) else {
            gatewayTransportProbeState = .unavailable
            return
        }
        guard context.request.canAttemptLive else {
            gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
                state: .notConfigured,
                endpoint: context.endpoint,
                bindingDigest: context.bindingDigest,
                canProbe: false,
                status: "Live Gateway transport 探测未配置。",
                guidance: "需要合法 ws:// 或 wss:// endpoint 与运行时 token；不会因为配置存在就发送网络请求。"
            )
            return
        }
        gatewayTransportProbeState = ClawGatewayTransportProbeSummary.make(
            state: .ready,
            endpoint: context.endpoint,
            bindingDigest: context.bindingDigest,
            canProbe: true,
            status: "Live Gateway transport 探测待用户触发。",
            guidance: "点击后只发送一次 control-frame ping；可达不等于已配对、已授权或任务成功。"
        )
    }

    private func loadMissionRunCheckpoint() {
        switch missionRunCheckpointStore.load() {
        case .none:
            missionRunCheckpoint = nil
            missionRunCheckpointPresentationSummary = .none
        case .loaded(let checkpoint):
            missionRunCheckpoint = checkpoint
            lastMissionRunCheckpointAttempt = checkpoint
            missionRunCheckpointPresentationSummary = .make(
                state: .restored,
                checkpoint: checkpoint,
                canClear: true
            )
        case .invalid:
            missionRunCheckpoint = nil
            lastMissionRunCheckpointAttempt = nil
            missionRunCheckpointPresentationSummary = .make(
                state: .invalid,
                checkpoint: nil,
                canClear: true
            )
        case .unavailable:
            missionRunCheckpoint = nil
            lastMissionRunCheckpointAttempt = nil
            missionRunCheckpointPresentationSummary = .make(
                state: .unavailable,
                checkpoint: nil,
                canClear: false
            )
        }
    }

    private func persistMissionRunCheckpointIfNeeded() {
        let resolution = missionRunResolution
        let summary = missionRunSummary
        let health = gatewayLiveHealthSummary
        let readiness = summary.reviewReadinessSummary
        let phase = missionRunPhase(task: resolution.task, session: resolution.session)
        guard let checkpoint = try? ClawMissionRunCheckpoint(
            phase: phase,
            taskStatus: resolution.task?.status,
            sessionStatus: resolution.session?.status,
            connectionState: health.connectionState,
            riskScore: summary.riskScore,
            approvalCount: summary.approvalCount,
            blockedCount: summary.blockedCount,
            succeededCount: summary.succeededCount,
            failedCount: summary.failedCount,
            retryableCount: summary.retryableCount,
            artifactCount: summary.artifactCount,
            priorityCount: readiness.totalPriorityCount,
            actionablePriorityCount: readiness.actionablePriorityCount,
            criticalOrHighCount: readiness.criticalOrHighCount,
            metadataPendingCount: readiness.metadataPendingCount,
            requiresUserApproval: summary.requiresUserApproval,
            hasGatewayAck: health.hasGatewayAck,
            hasFallback: health.hasFallback,
            hasError: health.hasError,
            isCompleted: health.isCompleted,
            transportAttemptCount: health.transportAttemptCount,
            reconnectCount: health.reconnectCount,
            lastPingSucceeded: health.lastPingSucceeded
        ) else {
            missionRunCheckpointPresentationSummary = .make(
                state: .invalid,
                checkpoint: missionRunCheckpoint,
                canClear: missionRunCheckpoint != nil
            )
            return
        }

        if let lastAttempt = lastMissionRunCheckpointAttempt,
           lastAttempt.hasSameMetadata(as: checkpoint) {
            return
        }
        lastMissionRunCheckpointAttempt = checkpoint

        switch missionRunCheckpointStore.save(checkpoint) {
        case .saved:
            missionRunCheckpoint = checkpoint
            missionRunCheckpointPresentationSummary = .make(
                state: .saved,
                checkpoint: checkpoint,
                canClear: true
            )
        case .writeFailed:
            missionRunCheckpointPresentationSummary = .make(
                state: .writeFailed,
                checkpoint: checkpoint,
                canClear: true
            )
        case .unavailable:
            missionRunCheckpointPresentationSummary = .make(
                state: .unavailable,
                checkpoint: checkpoint,
                canClear: missionRunCheckpoint != nil
            )
        }
    }

    var autonomousLoopStatusText: String {
        "\(autonomousLoop.phase.title) / \(autonomousLoop.iteration)-\(autonomousLoop.maxIterations) / \(autonomousLoop.runMode.title)"
    }

    var missionRunSummary: ClawMissionRunSummary {
        let resolution = missionRunResolution
        let task = resolution.task
        let session = resolution.session
        let phase = missionRunPhase(task: task, session: session)
        let primaryAction = missionRunPrimaryAction(for: phase, session: session)
        let command = missionRunCommand(task: task, session: session)
        let progressTotal = max(autonomousLoop.maxIterations, 1)
        let progressCurrent = phase == .idle ? 0 : min(max(autonomousLoop.iteration, 1), progressTotal)
        let artifactKinds = missionRunArtifactKinds(from: session)
        let artifactMetadataReview = missionRunArtifactMetadataReview(from: session)
        let gatewayExtractionCompletenessReview = missionRunGatewayExtractionCompletenessReview(from: session)
        let gatewayBrowserControlReview = missionRunGatewayBrowserControlReview(from: session)
        let gatewayDeliverySafetyReview = missionRunGatewayDeliverySafetyReview(from: session)
        let gatewayFileChangeSafetyReview = missionRunGatewayFileChangeSafetyReview(from: session)
        let gatewayShellCommandSafetyReview = missionRunGatewayShellCommandSafetyReview(from: session)
        let agentTraceReview = missionRunAgentTraceReview(from: session)
        let gatewayAccessibilityReview = missionRunGatewayAccessibilityReview(from: session)
        let gatewayCapabilityReview = missionRunGatewayCapabilityReview(from: session)
        let gatewayTaskReplayGuardReview = missionRunGatewayTaskReplayGuardReview(from: session)
        let requiresUserApproval = autonomousLoop.requiresUserApproval || task?.status == .waitingForApproval || session?.status == .needsAttention
        let reviewPriorityQueue = missionRunReviewPriorityQueue(
            phase: phase,
            task: task,
            session: session,
            requiresUserApproval: requiresUserApproval,
            artifactMetadataReview: artifactMetadataReview,
            gatewayExtractionCompletenessReview: gatewayExtractionCompletenessReview,
            gatewayBrowserControlReview: gatewayBrowserControlReview,
            gatewayDeliverySafetyReview: gatewayDeliverySafetyReview,
            gatewayFileChangeSafetyReview: gatewayFileChangeSafetyReview,
            gatewayShellCommandSafetyReview: gatewayShellCommandSafetyReview,
            agentTraceReview: agentTraceReview,
            gatewayAccessibilityReview: gatewayAccessibilityReview,
            gatewayCapabilityReview: gatewayCapabilityReview,
            gatewayTaskReplayGuardReview: gatewayTaskReplayGuardReview
        )

        return ClawMissionRunSummary(
            command: command,
            phaseTitle: phase.title,
            phaseIcon: phase.icon,
            progressCurrent: progressCurrent,
            progressTotal: progressTotal,
            riskScore: task?.riskScore ?? 0,
            approvalCount: task?.approvalCount ?? phoneAgentPlan.confirmationCount,
            blockedCount: task?.blockedCount ?? phoneAgentPlan.blockedCount,
            succeededCount: session?.succeededCount ?? 0,
            failedCount: session?.failedCount ?? 0,
            retryableCount: session?.retryableCount ?? 0,
            artifactCount: session?.artifactCount ?? 0,
            artifactKinds: artifactKinds,
            artifactMetadataReview: artifactMetadataReview,
            gatewayExtractionCompletenessReview: gatewayExtractionCompletenessReview,
            gatewayBrowserControlReview: gatewayBrowserControlReview,
            gatewayDeliverySafetyReview: gatewayDeliverySafetyReview,
            gatewayFileChangeSafetyReview: gatewayFileChangeSafetyReview,
            gatewayShellCommandSafetyReview: gatewayShellCommandSafetyReview,
            agentTraceReview: agentTraceReview,
            gatewayAccessibilityReview: gatewayAccessibilityReview,
            gatewayCapabilityReview: gatewayCapabilityReview,
            gatewayTaskReplayGuardReview: gatewayTaskReplayGuardReview,
            reviewPriorityQueue: reviewPriorityQueue,
            approvalQueue: missionRunApprovalQueue(
                phase: phase,
                task: task,
                session: session,
                requiresUserApproval: requiresUserApproval,
                gatewayDeliverySafetyReview: gatewayDeliverySafetyReview,
                agentTraceReview: agentTraceReview,
                reviewPriorityQueue: reviewPriorityQueue
            ),
            actionPreflightItems: missionRunActionPreflightItems(
                task: task,
                session: session,
                reviewPriorityQueue: reviewPriorityQueue
            ),
            primaryActionTitle: primaryAction.title,
            primaryActionIcon: primaryAction.icon,
            primaryActionKind: primaryAction.kind,
            isPrimaryActionEnabled: primaryAction.isEnabled,
            requiresUserApproval: requiresUserApproval,
            statusLine: missionRunStatusLine(phase: phase, task: task, session: session),
            stageTrack: missionRunStageTrack(phase: phase, session: session),
            taskID: task?.id,
            sessionID: session?.id,
            sessionTaskID: session?.taskID,
            missionScopeID: session?.id ?? task?.id,
            continuationDraft: continuationDraftPresentation(
                task: task,
                session: session,
                agentTraceReview: agentTraceReview
            )
        )
    }

    var missionRunSmartOperatorActionSummary: ClawMissionRunSmartOperatorActionSummary {
        let mission = missionRunSummary
        let continuation = mission.continuationDraft
        let resume = gatewayResumeIntentPresentationSummary
        let nextReview = mission.nextReviewAction
        let continuationBindingDigest = continuationAuthorizationFingerprint()

        func makeSummary(
            kind: ClawMissionRunSmartOperatorActionKind,
            title: String,
            status: String,
            guidance: String,
            icon: String,
            tone: ClawMissionRunOperatorLaneTone,
            isEnabled: Bool,
            requiresHumanAction: Bool,
            continuationActionKind: ClawContinuationDraftActionKind? = nil,
            reviewKind: String? = nil,
            reviewCanFocus: Bool = false
        ) -> ClawMissionRunSmartOperatorActionSummary {
            ClawMissionRunSmartOperatorActionSummary(
                kind: kind,
                title: title,
                status: status,
                guidance: guidance,
                icon: icon,
                tone: tone,
                isEnabled: isEnabled,
                requiresHumanAction: requiresHumanAction,
                isVisible: true,
                commandDigest: ClawContinuationContract.sha256(mission.command),
                profileBindingDigest: liveGatewayProfileDigest(),
                phaseTitle: mission.phaseTitle,
                phaseIcon: mission.phaseIcon,
                primaryActionKind: mission.primaryActionKind,
                primaryActionTitle: mission.primaryActionTitle,
                primaryActionIcon: mission.primaryActionIcon,
                isPrimaryActionEnabled: mission.isPrimaryActionEnabled,
                taskID: mission.taskID,
                sessionID: mission.sessionID,
                sessionTaskID: mission.sessionTaskID,
                missionScopeID: mission.missionScopeID,
                continuationState: continuation.state,
                continuationActionKind: continuationActionKind,
                continuationSourceTaskID: continuation.sourceTaskID,
                continuationSourceSessionID: continuation.sourceSessionID,
                continuationDraftID: continuation.draftID,
                continuationChildTaskID: continuation.childTaskID,
                continuationBindingDigest: continuationBindingDigest,
                resumeBindingDigest: resume.bindingDigest,
                reviewKind: reviewKind,
                reviewScopeID: mission.missionScopeID,
                reviewCanFocus: reviewCanFocus
            )
        }

        let hasCurrentContinuationScope = continuation.sourceTaskID == mission.taskID &&
            continuation.sourceSessionID == mission.sessionID
        let hasContinuationDraftAction: Bool = {
            guard continuation.isVisible,
                  continuation.canPerformAction,
                  let actionKind = continuation.actionKind else {
                return false
            }
            if actionKind == .prepare {
                return continuation.draftID == nil &&
                    continuation.state == nil &&
                    hasCurrentContinuationScope
            }
            guard continuation.draftID != nil else {
                return false
            }
            switch actionKind {
            case .prepare:
                return false
            case .queue:
                return continuation.state == .readyForApproval
            case .approve:
                return continuation.state == .queued && continuation.childTaskID != nil
            case .send:
                return continuation.state == .approvedFrozen && continuation.childTaskID != nil
            }
        }()

        if hasContinuationDraftAction, let actionKind = continuation.actionKind {
            let isPrepare = actionKind == .prepare
            return makeSummary(
                kind: isPrepare ? .prepareContinuation : .continueContinuationDraft,
                title: continuation.actionTitle ?? (isPrepare ? "生成下一步草稿" : "继续续接草稿"),
                status: continuation.status,
                guidance: continuation.guidance,
                icon: isPrepare ? "doc.badge.plus" : "arrow.triangle.branch",
                tone: isPrepare ? .info : .warning,
                isEnabled: true,
                requiresHumanAction: true,
                continuationActionKind: actionKind
            )
        }

        if mission.isPrimaryActionEnabled {
            return makeSummary(
                kind: .primaryMission,
                title: mission.primaryActionTitle,
                status: mission.phaseTitle,
                guidance: "只执行当前 Mission 的既有人工入口；仍需用户按现有流程确认，不会自动发送或重试。",
                icon: mission.primaryActionIcon,
                tone: mission.requiresUserApproval ? .warning : .info,
                isEnabled: true,
                requiresHumanAction: true
            )
        }

        if resume.state == .reviewBeforeResume,
           resume.canPrepare,
           resume.bindingDigest != nil {
            return makeSummary(
                kind: .prepareResumeIntent,
                title: resume.actionTitle ?? "记录恢复意图",
                status: resume.status,
                guidance: "只记录当前 scope 的恢复意图，不会自动执行 Gateway、审批、发送、重试或刷新 receipt。",
                icon: resume.icon,
                tone: .warning,
                isEnabled: true,
                requiresHumanAction: true
            )
        }

        if nextReview.isReviewable,
           let reviewKind = nextReview.reviewKind,
           mission.activeReviewFocus(from: reviewKind) != nil {
            return makeSummary(
                kind: .focusReview,
                title: nextReview.primaryButtonTitle ?? "查看复核",
                status: nextReview.status,
                guidance: "只聚焦当前复核项，不改变任务状态，不执行 Gateway、审批、发送或重试。",
                icon: "scope",
                tone: .info,
                isEnabled: true,
                requiresHumanAction: false,
                reviewKind: reviewKind,
                reviewCanFocus: true
            )
        }

        return makeSummary(
            kind: .none,
            title: "无安全下一步",
            status: mission.phaseTitle,
            guidance: "当前没有可执行的安全入口；等待状态更新或补齐人工复核，不会自动执行 Gateway、审批、发送或重试。",
            icon: "pause.circle",
            tone: .neutral,
            isEnabled: false,
            requiresHumanAction: false
        )
    }

    private var missionRunResolution: MissionRunResolution {
        let latestTask = clawMobileTasks.first
        let task = autonomousLoop.taskID.flatMap { taskID in
            guard latestTask?.id == taskID else {
                return nil
            }
            return latestTask
        } ?? latestTask

        guard let task else {
            return MissionRunResolution(
                task: nil,
                session: nil,
                liveRequest: nil,
                events: [],
                connectionState: .idle
            )
        }

        let exactSession = autonomousLoop.sessionID.flatMap { sessionID in
            clawGatewaySessions.first {
                $0.id == sessionID && $0.taskID == task.id
            }
        }
        let candidateSession = exactSession ?? clawGatewaySessions.first { $0.taskID == task.id }
        let detached = candidateSession.flatMap { detachedLivePresentations[$0.id] }
        let session = detached?.session ?? candidateSession
        let liveRequest: ClawGatewayLiveRequest? = detached?.request ?? lastGatewayLiveRequest.flatMap { request in
            guard request.taskID == task.id else {
                return nil
            }
            guard let session else {
                return request
            }
            return request.sessionID == session.id ? request : nil
        }
        let events: [ClawGatewayEvent]
        if let detached {
            events = detached.events
        } else if let session {
            events = gatewayEvents.filter {
                $0.sessionID == session.id && $0.taskID == task.id
            }
        } else {
            events = []
        }

        return MissionRunResolution(
            task: task,
            session: session,
            liveRequest: liveRequest,
            events: events,
            connectionState: detached?.connectionState ?? (session?.id == gatewayConnectionSessionID ? gatewayConnectionState : .idle)
        )
    }

    private func missionRunCommand(task: ClawMobileTask?, session: ClawGatewaySession?) -> String {
        let candidates = [
            session?.command,
            task?.command,
            autonomousLoop.command,
            phoneAgentCommand
        ]
        for candidate in candidates {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty == false {
                return trimmed
            }
        }
        return "描述要让桌面 Gateway 完成的电脑任务"
    }

    private func missionRunPhase(task: ClawMobileTask?, session: ClawGatewaySession?) -> ClawAutonomousLoopPhase {
        if autonomousLoop.phase != .idle {
            return autonomousLoop.phase
        }
        if let session {
            switch session.status {
            case .prepared, .running:
                return .observingGateway
            case .completed:
                return .completed
            case .needsAttention:
                return .needsAttention
            case .blocked:
                return .blocked
            }
        }
        if let task {
            switch task.status {
            case .queued:
                return .planning
            case .waitingForApproval:
                return .waitingForUserApproval
            case .readyToSend:
                return .dispatching
            case .sent:
                return .observingGateway
            case .blocked:
                return .blocked
            }
        }
        return .idle
    }

    private func missionRunPrimaryAction(
        for phase: ClawAutonomousLoopPhase,
        session: ClawGatewaySession?
    ) -> (title: String, icon: String, kind: ClawMissionRunPrimaryActionKind, isEnabled: Bool) {
        switch phase {
        case .idle:
            return ("启动任务回合", "play.fill", .start, true)
        case .planning:
            return ("生成计划中", "list.bullet.rectangle.portrait.fill", .waitForGateway, false)
        case .waitingForUserApproval:
            return ("审批并继续", "checkmark.seal.fill", .approveAndContinue, true)
        case .dispatching, .observingGateway:
            return ("等待桌面 Gateway 事件", "hourglass", .waitForGateway, false)
        case .needsAttention:
            if (session?.retryableCount ?? 0) > 0 {
                return ("复核后重试", "arrow.clockwise.circle.fill", .continueAfterReview, true)
            }
            return ("查看处理要求", "exclamationmark.magnifyingglass", .continueAfterReview, true)
        case .completed:
            return ("重新启动当前任务", "play.circle.fill", .start, true)
        case .blocked:
            return ("修改任务或白名单", "lock.trianglebadge.exclamationmark.fill", .inspectBlocked, false)
        }
    }

    private func missionRunStatusLine(
        phase: ClawAutonomousLoopPhase,
        task: ClawMobileTask?,
        session: ClawGatewaySession?
    ) -> String {
        switch phase {
        case .idle:
            return "手机端只负责计划、审批和查看证据；真实电脑动作由用户授权的桌面 Gateway 执行。"
        case .waitingForUserApproval:
            return "计划已生成，\(task?.approvalCount ?? phoneAgentPlan.confirmationCount) 个审批点需要手机端确认后才会发送。"
        case .needsAttention:
            let waiting = session?.results.filter { $0.status == .waitingForApproval }.count ?? 0
            return "Gateway 需要复核：失败 \(session?.failedCount ?? 0) 个，可重试 \(session?.retryableCount ?? 0) 个，待确认 \(waiting) 个。"
        case .completed:
            return "任务回合完成：成功 \(session?.succeededCount ?? 0) 个动作，收集 \(session?.artifactCount ?? 0) 个 artifact。"
        case .blocked:
            if let replayReview = missionRunGatewayTaskReplayGuardReview(from: session) {
                let replayCount = replayReview.replayCount.map { "重复 \($0) 次" } ?? "重复任务"
                let actionCount = replayReview.actionCount.map { "跳过 \($0) 个动作" } ?? "已跳过动作"
                return "Gateway Replay Guard 已识别\(replayCount)，\(actionCount)，未重新执行桌面 handler。"
            }
            return "任务被安全策略阻断：\(task?.blockedCount ?? phoneAgentPlan.blockedCount) 个动作不能自动发送，请修改任务或网关白名单。"
        default:
            return autonomousLoop.statusLine
        }
    }

    private func missionRunArtifactKinds(from session: ClawGatewaySession?) -> [ClawGatewayArtifactKind] {
        guard let session else {
            return []
        }
        var seen: Set<ClawGatewayArtifactKind> = []
        var kinds: [ClawGatewayArtifactKind] = []
        for artifact in session.allArtifacts {
            if seen.insert(artifact.kind).inserted {
                kinds.append(artifact.kind)
            }
        }
        return kinds
    }

    private func missionRunAgentTraceReview(from session: ClawGatewaySession?) -> ClawAgentTraceReviewSummary? {
        ClawAgentTraceReviewSummary.latest(from: session)
    }

    private func missionRunArtifactMetadataReview(from session: ClawGatewaySession?) -> ClawGatewayArtifactMetadataReviewSummary? {
        ClawGatewayArtifactMetadataReviewSummary.latest(from: session)
    }

    private func missionRunGatewayExtractionCompletenessReview(from session: ClawGatewaySession?) -> ClawGatewayExtractionCompletenessReviewSummary? {
        ClawGatewayExtractionCompletenessReviewSummary.latest(from: session)
    }

    private func missionRunGatewayBrowserControlReview(from session: ClawGatewaySession?) -> ClawGatewayBrowserControlReviewSummary? {
        ClawGatewayBrowserControlReviewSummary.latest(from: session)
    }

    private func missionRunGatewayDeliverySafetyReview(from session: ClawGatewaySession?) -> ClawGatewayDeliverySafetyReviewSummary? {
        ClawGatewayDeliverySafetyReviewSummary.latest(from: session)
    }

    private func missionRunGatewayFileChangeSafetyReview(from session: ClawGatewaySession?) -> ClawGatewayFileChangeSafetyReviewSummary? {
        ClawGatewayFileChangeSafetyReviewSummary.latest(from: session)
    }

    private func missionRunGatewayShellCommandSafetyReview(from session: ClawGatewaySession?) -> ClawGatewayShellCommandSafetyReviewSummary? {
        ClawGatewayShellCommandSafetyReviewSummary.latest(from: session)
    }

    private func missionRunGatewayAccessibilityReview(from session: ClawGatewaySession?) -> ClawGatewayAccessibilityReviewSummary? {
        ClawGatewayAccessibilityReviewSummary.latest(from: session)
    }

    private func missionRunGatewayCapabilityReview(from session: ClawGatewaySession?) -> ClawGatewayCapabilityReviewSummary? {
        ClawGatewayCapabilityReviewSummary.latest(from: session)
    }

    private func missionRunGatewayTaskReplayGuardReview(from session: ClawGatewaySession?) -> ClawGatewayTaskReplayGuardReviewSummary? {
        ClawGatewayTaskReplayGuardReviewSummary.latest(from: session)
    }

    private func missionRunApprovalQueue(
        phase: ClawAutonomousLoopPhase,
        task: ClawMobileTask?,
        session: ClawGatewaySession?,
        requiresUserApproval: Bool,
        gatewayDeliverySafetyReview: ClawGatewayDeliverySafetyReviewSummary?,
        agentTraceReview: ClawAgentTraceReviewSummary?,
        reviewPriorityQueue: [ClawMissionRunReviewPriorityItem]
    ) -> [ClawMissionRunApprovalQueueItem] {
        var items: [ClawMissionRunApprovalQueueItem] = []

        func canFocus(_ reviewKind: String) -> Bool {
            ClawMissionRunSummary.detailReviewKindOrder.contains(reviewKind) ||
            reviewPriorityQueue.contains { $0.reviewKind == reviewKind }
        }

        func add(
            id: String,
            rank: Int,
            severity: ClawMissionRunReviewPrioritySeverity,
            title: String,
            status: String,
            reason: String,
            icon: String,
            reviewKind: String,
            actionKindTitle: String?,
            approvalTitle: String?,
            isActionable: Bool,
            hasMetadata: Bool
        ) {
            items.append(
                ClawMissionRunApprovalQueueItem(
                    id: id,
                    rank: rank,
                    severity: severity,
                    title: title,
                    status: status,
                    reason: reason,
                    icon: icon,
                    reviewKind: reviewKind,
                    actionKindTitle: actionKindTitle,
                    approvalTitle: approvalTitle,
                    isActionable: isActionable,
                    hasMetadata: hasMetadata,
                    canFocusReview: canFocus(reviewKind),
                    isFocused: false
                )
            )
        }

        if let task {
            let hasPendingTaskApproval = task.status == .waitingForApproval || phase == .waitingForUserApproval
            let actionableApprovals = task.actions
                .filter { $0.approval == .userConfirmation || $0.approval == .gatewayApproval }
                .prefix(4)
            for (offset, action) in actionableApprovals.enumerated() {
                add(
                    id: "task-approval-\(action.id.uuidString)",
                    rank: (hasPendingTaskApproval ? 10 : 90) + offset,
                    severity: action.approval == .userConfirmation ? .critical : .high,
                    title: action.title,
                    status: action.approval.title,
                    reason: hasPendingTaskApproval ? "任务发送前需要手机端确认。" : "该动作带有审批要求，可抽查执行结果。",
                    icon: action.approval == .userConfirmation ? "checkmark.seal.fill" : "server.rack",
                    reviewKind: "approval",
                    actionKindTitle: action.kind.title,
                    approvalTitle: action.approval.title,
                    isActionable: hasPendingTaskApproval,
                    hasMetadata: true
                )
            }

            let blockedActions = task.actions
                .filter { $0.approval == .blocked }
                .prefix(3)
            for (offset, action) in blockedActions.enumerated() {
                add(
                    id: "task-blocked-\(action.id.uuidString)",
                    rank: 30 + offset,
                    severity: .critical,
                    title: action.title,
                    status: "策略阻断",
                    reason: "该动作不可发送，需要修改任务或 Gateway allowlist。",
                    icon: "nosign",
                    reviewKind: "gateway-status",
                    actionKindTitle: action.kind.title,
                    approvalTitle: action.approval.title,
                    isActionable: true,
                    hasMetadata: true
                )
            }
        } else if requiresUserApproval || phase == .waitingForUserApproval {
            let count = phoneAgentPlan.confirmationCount
            add(
                id: "plan-approval",
                rank: 10,
                severity: .critical,
                title: "手机审批",
                status: "\(count) 个审批点待确认",
                reason: "先生成并审批 Claw 电脑任务。",
                icon: "checkmark.seal.fill",
                reviewKind: "approval",
                actionKindTitle: nil,
                approvalTitle: "用户确认",
                isActionable: true,
                hasMetadata: true
            )
        }

        if let session {
            let waitingResults = session.results
                .filter { $0.status == .waitingForApproval }
                .prefix(4)
            for (offset, result) in waitingResults.enumerated() {
                add(
                    id: "gateway-waiting-\(result.id.uuidString)",
                    rank: 40 + offset,
                    severity: .high,
                    title: result.actionTitle,
                    status: result.status.title,
                    reason: "Gateway 已停在确认点，需复核对应安全摘要。",
                    icon: "person.crop.circle.badge.checkmark",
                    reviewKind: reviewKind(forActionKind: result.actionKind),
                    actionKindTitle: result.actionKind.title,
                    approvalTitle: "Gateway 确认",
                    isActionable: true,
                    hasMetadata: result.artifacts.contains { ($0.metadata ?? [:]).isEmpty == false }
                )
            }

            let retryableResults = session.results
                .filter { $0.status == .failed || $0.isRetryable }
                .prefix(3)
            for (offset, result) in retryableResults.enumerated() {
                add(
                    id: "gateway-review-\(result.id.uuidString)",
                    rank: 55 + offset,
                    severity: result.status == .failed ? .high : .medium,
                    title: result.actionTitle,
                    status: result.status.title,
                    reason: result.isRetryable ? "失败后可重试，先确认原因。" : "失败动作需要人工复核。",
                    icon: result.isRetryable ? "arrow.clockwise.circle.fill" : "xmark.circle.fill",
                    reviewKind: reviewKind(forActionKind: result.actionKind),
                    actionKindTitle: result.actionKind.title,
                    approvalTitle: nil,
                    isActionable: true,
                    hasMetadata: result.artifacts.contains { ($0.metadata ?? [:]).isEmpty == false }
                )
            }
        }

        if let review = gatewayDeliverySafetyReview,
           review.finalSubmitRequiresApproval == true || review.submitBlocked == true || review.userApprovalRequired == true || review.hasMetadata == false {
            add(
                id: "delivery-final-submit",
                rank: 70,
                severity: review.hasMetadata ? .high : .critical,
                title: "最终提交安全",
                status: review.compactStatus,
                reason: review.hasMetadata ? "草稿或桌面提交停在人工确认前。" : "最终提交 metadata 待同步。",
                icon: "hand.raised.fill",
                reviewKind: "delivery-safety",
                actionKindTitle: nil,
                approvalTitle: review.userApprovalRequired == true ? "用户确认" : "最终提交闸门",
                isActionable: true,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = agentTraceReview {
            let needsApproval = review.handoffStatus == "waiting-for-approval" ||
                review.handoffStatus == "final-submit-review" ||
                review.selectedNextActionRequiresApproval == true
            if needsApproval || review.hasMetadata == false {
                add(
                    id: "agent-trace-approval",
                    rank: 80,
                    severity: review.hasMetadata ? .high : .critical,
                    title: "AgentTrace 交接",
                    status: review.handoffStatus ?? review.compactStatus,
                    reason: review.selectedNextActionKind.map { "下一步 \($0) 需要人工确认。" } ?? "Loop 交接需要人工复核。",
                    icon: "point.topleft.down.curvedto.point.bottomright.up",
                    reviewKind: "agent-trace",
                    actionKindTitle: review.selectedNextActionKind,
                    approvalTitle: review.selectedNextActionRequiresApproval == true ? "下一步需确认" : nil,
                    isActionable: true,
                    hasMetadata: review.hasMetadata
                )
            }
        }

        return items.sorted { lhs, rhs in
            if lhs.rank == rhs.rank {
                return lhs.id < rhs.id
            }
            return lhs.rank < rhs.rank
        }
    }

    private func reviewKind(forActionKind actionKind: ClawMobileActionKind) -> String {
        switch actionKind {
        case .manageFiles:
            return "file-change-safety"
        case .runShellCommand:
            return "shell-safety"
        case .extractData:
            return "extraction-completeness"
        case .controlBrowser:
            return "browser-control"
        case .operateDesktopApp, .composeMessage, .composeEmail:
            return "delivery-safety"
        case .observeScreen:
            return "accessibility"
        case .runAgentLoop:
            return "agent-trace"
        default:
            return "gateway-status"
        }
    }

    private func missionRunActionPreflightItems(
        task: ClawMobileTask?,
        session: ClawGatewaySession?,
        reviewPriorityQueue: [ClawMissionRunReviewPriorityItem]
    ) -> [ClawMissionRunActionPreflightItem] {
        guard let task else {
            return []
        }

        let resultsByActionID = Dictionary(uniqueKeysWithValues: (session?.results ?? []).map { ($0.actionID, $0) })

        func canFocus(_ reviewKind: String?) -> Bool {
            guard let reviewKind else {
                return false
            }
            return ClawMissionRunSummary.detailReviewKindOrder.contains(reviewKind) ||
                reviewPriorityQueue.contains { $0.reviewKind == reviewKind }
        }

        func reviewKind(for action: ClawMobileAction, result: ClawGatewayActionResult?) -> String? {
            if action.approval == .blocked || result?.status == .skipped {
                return "gateway-status"
            }
            if result == nil && (action.approval == .userConfirmation || action.approval == .gatewayApproval) {
                return "approval"
            }
            let kind = self.reviewKind(forActionKind: action.kind)
            return kind == "gateway-status" ? nil : kind
        }

        func hasMetadata(_ result: ClawGatewayActionResult?) -> Bool {
            guard let result else {
                return false
            }
            return result.artifacts.contains { artifact in
                artifact.metadata?.isEmpty == false
            }
        }

        return task.actions.enumerated().map { offset, action in
            let result = resultsByActionID[action.id]
            let resultHasMetadata = hasMetadata(result)
            let approvalPolicyRequiresHuman = action.approval == .userConfirmation ||
                action.approval == .gatewayApproval
            // Approval policy is not an outstanding gate once Gateway has started or finished an action.
            let requiresHumanAction = result.map {
                $0.status == .waitingForApproval || ($0.status == .pending && approvalPolicyRequiresHuman)
            } ?? approvalPolicyRequiresHuman
            let isBlocked = action.approval == .blocked ||
                result?.status == .failed ||
                result?.status == .skipped
            let hasStructuredArguments = action.toolArguments.isEmpty == false
            let hasResult = result != nil
            let isDegraded = hasResult && resultHasMetadata == false
            let isReady = isBlocked == false &&
                requiresHumanAction == false &&
                (result == nil ? hasStructuredArguments : (result?.status == .succeeded || result?.status == .running || result?.status == .pending))
            let reviewKind = reviewKind(for: action, result: result)

            let status: String
            let guidance: String
            let tone: ClawMissionRunOperatorLaneTone
            if action.approval == .blocked {
                status = "策略阻断"
                guidance = "Gateway allowlist 未覆盖该动作，需要修改任务或配置。"
                tone = .danger
            } else if let result {
                switch result.status {
                case .succeeded:
                    status = "已完成"
                    guidance = resultHasMetadata ? "Gateway 已回传结果和 metadata，可抽查复核域。" : "Gateway 已完成；等待 action metadata 后再抽查。"
                    tone = resultHasMetadata ? .success : .info
                case .failed:
                    status = "执行失败"
                    guidance = result.isRetryable ? "该 action 失败且可重试，先复核对应安全摘要。" : "该 action 失败，先复核对应安全摘要。"
                    tone = .danger
                case .skipped:
                    status = "已跳过"
                    guidance = "Gateway 跳过该 action，需确认策略、重复任务或审批状态。"
                    tone = .danger
                case .waitingForApproval:
                    status = "等待确认"
                    guidance = "Gateway 正等待人工确认；手机端只显示预检状态。"
                    tone = .warning
                case .running:
                    status = "执行中"
                    guidance = "Gateway 已接受该 action，等待结果事件和 metadata。"
                    tone = .info
                case .pending:
                    status = "待执行"
                    guidance = "Gateway 已登记该 action，等待执行事件。"
                    tone = .info
                }
            } else if requiresHumanAction {
                status = "待人工确认"
                guidance = "发送或执行前需要用户确认；矩阵不会自动审批。"
                tone = .warning
            } else if hasStructuredArguments {
                status = "可派发"
                guidance = "结构化 toolArguments 已准备；仍需用户明确发送。"
                tone = .success
            } else {
                status = "参数待确认"
                guidance = "尚未看到结构化参数，发送前需复核任务转换。"
                tone = .warning
            }

            return ClawMissionRunActionPreflightItem(
                id: action.id.uuidString,
                rank: offset,
                title: action.title,
                actionKindTitle: action.kind.title,
                approvalTitle: action.approval.title,
                status: status,
                guidance: guidance,
                icon: action.kind.icon,
                tone: tone,
                reviewKind: reviewKind,
                reviewTitle: reviewKind.map(ClawMissionRunSummary.title(forDetailReviewKind:)),
                canFocusReview: canFocus(reviewKind),
                isFocused: false,
                hasStructuredArguments: hasStructuredArguments,
                hasResult: hasResult,
                hasMetadata: resultHasMetadata,
                isReady: isReady,
                isBlocked: isBlocked,
                isDegraded: isDegraded,
                requiresHumanAction: requiresHumanAction,
                isRetryable: result?.isRetryable ?? false
            )
        }
    }

    private func missionRunReviewPriorityQueue(
        phase: ClawAutonomousLoopPhase,
        task: ClawMobileTask?,
        session: ClawGatewaySession?,
        requiresUserApproval: Bool,
        artifactMetadataReview: ClawGatewayArtifactMetadataReviewSummary?,
        gatewayExtractionCompletenessReview: ClawGatewayExtractionCompletenessReviewSummary?,
        gatewayBrowserControlReview: ClawGatewayBrowserControlReviewSummary?,
        gatewayDeliverySafetyReview: ClawGatewayDeliverySafetyReviewSummary?,
        gatewayFileChangeSafetyReview: ClawGatewayFileChangeSafetyReviewSummary?,
        gatewayShellCommandSafetyReview: ClawGatewayShellCommandSafetyReviewSummary?,
        agentTraceReview: ClawAgentTraceReviewSummary?,
        gatewayAccessibilityReview: ClawGatewayAccessibilityReviewSummary?,
        gatewayCapabilityReview: ClawGatewayCapabilityReviewSummary?,
        gatewayTaskReplayGuardReview: ClawGatewayTaskReplayGuardReviewSummary?
    ) -> [ClawMissionRunReviewPriorityItem] {
        var items: [ClawMissionRunReviewPriorityItem] = []

        func add(
            id: String,
            rank: Int,
            severity: ClawMissionRunReviewPrioritySeverity,
            title: String,
            status: String,
            reason: String,
            icon: String,
            reviewKind: String,
            actionHint: String,
            isActionable: Bool,
            hasMetadata: Bool
        ) {
            items.append(
                ClawMissionRunReviewPriorityItem(
                    id: id,
                    rank: rank,
                    severity: severity,
                    title: title,
                    status: status,
                    reason: reason,
                    icon: icon,
                    reviewKind: reviewKind,
                    actionHint: actionHint,
                    isActionable: isActionable,
                    hasMetadata: hasMetadata
                )
            )
        }

        if phase == .waitingForUserApproval || (requiresUserApproval && session == nil) {
            let count = task?.approvalCount ?? phoneAgentPlan.confirmationCount
            add(
                id: "approval",
                rank: 10,
                severity: .critical,
                title: "手机审批",
                status: "\(count) 个审批点待确认",
                reason: "任务尚未发送到桌面 Gateway。",
                icon: "checkmark.seal.fill",
                reviewKind: "approval",
                actionHint: "审批计划后继续",
                isActionable: true,
                hasMetadata: true
            )
        }

        if let session {
            if session.status == .blocked {
                add(
                    id: "gateway-status-blocked",
                    rank: 12,
                    severity: .critical,
                    title: "Gateway 阻断",
                    status: session.status.title,
                    reason: "安全策略阻断任务或重复提交。",
                    icon: "lock.trianglebadge.exclamationmark.fill",
                    reviewKind: "gateway-status",
                    actionHint: "检查白名单或任务约束",
                    isActionable: true,
                    hasMetadata: true
                )
            } else if session.failedCount > 0 || session.retryableCount > 0 {
                add(
                    id: "gateway-status-needs-attention",
                    rank: 18,
                    severity: .high,
                    title: "Gateway 结果",
                    status: "失败 \(session.failedCount) · 可重试 \(session.retryableCount)",
                    reason: "至少一个动作需要人工复核。",
                    icon: "exclamationmark.arrow.triangle.2.circlepath",
                    reviewKind: "gateway-status",
                    actionHint: "查看失败动作和重试条件",
                    isActionable: true,
                    hasMetadata: true
                )
            }
        } else if task?.status == .blocked || phase == .blocked {
            add(
                id: "gateway-status-task-blocked",
                rank: 18,
                severity: .critical,
                title: "任务阻断",
                status: "\(task?.blockedCount ?? phoneAgentPlan.blockedCount) 个动作不可发送",
                reason: "任务需要修改或 Gateway allowlist 未覆盖。",
                icon: "nosign",
                reviewKind: "gateway-status",
                actionHint: "修改任务或白名单",
                isActionable: true,
                hasMetadata: true
            )
        }

        if let review = gatewayTaskReplayGuardReview {
            add(
                id: "replay-guard",
                rank: 20,
                severity: review.hasMetadata ? .critical : .high,
                title: "Replay Guard",
                status: review.compactStatus,
                reason: review.hasMetadata ? "重复任务已由 Gateway 跳过。" : "Replay Guard metadata 待同步。",
                icon: "rectangle.stack.badge.person.crop.fill",
                reviewKind: "replay-guard",
                actionHint: "确认是否需要新 task id",
                isActionable: true,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayDeliverySafetyReview {
            let blocked = review.requiresDesktopPolicyReview
            add(
                id: "delivery-safety",
                rank: blocked ? 30 : 82,
                severity: review.hasMetadata == false ? .high : (blocked ? .high : .info),
                title: "最终提交安全",
                status: review.compactStatus,
                reason: review.hasMetadata ? "草稿或桌面策略诊断需要人工复核。" : "草稿/提交 metadata 待同步。",
                icon: "hand.raised.fill",
                reviewKind: "delivery-safety",
                actionHint: blocked ? "确认桌面策略和提交闸门" : "抽查提交策略",
                isActionable: blocked || review.hasMetadata == false,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayShellCommandSafetyReview {
            let needsReview = review.requiresShellPolicyReview || review.executed == true || review.executionAttempted == true
            add(
                id: "shell-safety",
                rank: needsReview ? 34 : 84,
                severity: review.hasMetadata == false ? .high : (needsReview ? .high : .info),
                title: "Shell 命令安全",
                status: review.compactStatus,
                reason: review.hasMetadata ? "只展示 Shell 策略诊断和安全状态。" : "Shell metadata 待同步。",
                icon: "terminal.fill",
                reviewKind: "shell-safety",
                actionHint: needsReview ? "确认 Shell 策略、allowlist 和执行状态" : "抽查 Shell 复核",
                isActionable: needsReview,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayFileChangeSafetyReview {
            let needsReview = review.requiresFilePolicyReview
            add(
                id: "file-change-safety",
                rank: needsReview ? 38 : 86,
                severity: review.hasMetadata == false ? .high : (needsReview ? .high : .info),
                title: "文件变更安全",
                status: review.compactStatus,
                reason: review.hasMetadata ? "只展示文件变更策略诊断和写入状态。" : "文件变更 metadata 待同步。",
                icon: "folder.fill",
                reviewKind: "file-change-safety",
                actionHint: needsReview ? "确认文件策略、workspace 范围和写入结果" : "抽查文件变更",
                isActionable: needsReview,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayBrowserControlReview {
            let needsReview = review.requiresPolicyReview
            add(
                id: "browser-control",
                rank: needsReview ? 48 : 88,
                severity: review.hasMetadata == false ? .medium : (needsReview ? .medium : .low),
                title: "浏览器控制",
                status: review.compactStatus,
                reason: review.hasMetadata ? "浏览器策略诊断只展示固定枚举和 presence。" : "浏览器 metadata 待同步。",
                icon: "safari.fill",
                reviewKind: "browser-control",
                actionHint: needsReview ? "确认策略诊断和重试原因" : "抽查浏览器计划",
                isActionable: needsReview,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayExtractionCompletenessReview {
            let incomplete = review.requiresExtractionPolicyReview
            add(
                id: "extraction-completeness",
                rank: incomplete ? 52 : 90,
                severity: review.hasMetadata == false ? .medium : (incomplete ? .medium : .low),
                title: "提取完整性",
                status: review.compactStatus,
                reason: review.hasMetadata ? "只展示提取来源完整性诊断。" : "提取 metadata 待同步。",
                icon: "tablecells.fill",
                reviewKind: "extraction-completeness",
                actionHint: incomplete ? "确认提取策略、来源覆盖和完整性" : "抽查提取摘要",
                isActionable: incomplete,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayAccessibilityReview {
            let unavailable = review.requiresSignalReview
            add(
                id: "accessibility",
                rank: unavailable ? 58 : 92,
                severity: review.hasMetadata == false ? .medium : (unavailable ? .medium : .low),
                title: "Accessibility 观察",
                status: review.compactStatus,
                reason: review.hasMetadata ? "只读观察信号质量只展示固定枚举和计数。" : "Accessibility metadata 待同步。",
                icon: "accessibility.fill",
                reviewKind: "accessibility",
                actionHint: unavailable ? "检查观察信号质量和权限状态" : "抽查观察摘要",
                isActionable: unavailable,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = gatewayCapabilityReview {
            let unavailable = review.hasMetadata == false ||
                [review.workspaceState, review.shellState, review.browserControlState, review.desktopControlState, review.accessibilityTreeState]
                .compactMap { $0 }
                .contains { $0.contains("unavailable") || $0.contains("disabled") }
            add(
                id: "gateway-capability",
                rank: unavailable ? 62 : 94,
                severity: review.hasMetadata == false ? .medium : (unavailable ? .medium : .low),
                title: "Gateway 能力",
                status: review.compactStatus,
                reason: review.hasMetadata ? "能力快照决定后续动作可用性。" : "能力 metadata 待同步。",
                icon: "server.rack",
                reviewKind: "gateway-capability",
                actionHint: unavailable ? "检查 Gateway 配置" : "抽查能力快照",
                isActionable: unavailable,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = artifactMetadataReview {
            let coverageGap = review.hasMetadata == false || review.metadataArtifactCount < review.artifactCount
            add(
                id: "artifact-metadata",
                rank: coverageGap ? 66 : 96,
                severity: review.hasMetadata == false ? .medium : (coverageGap ? .low : .info),
                title: "Artifact metadata",
                status: review.compactStatus,
                reason: review.hasMetadata ? "复核 metadata 覆盖和脱敏状态。" : "artifact metadata 待同步。",
                icon: "paperclip.badge.ellipsis",
                reviewKind: "artifact-metadata",
                actionHint: coverageGap ? "确认缺失 metadata 的 artifact" : "抽查 metadata 覆盖",
                isActionable: coverageGap,
                hasMetadata: review.hasMetadata
            )
        }

        if let review = agentTraceReview {
            let needsReview = review.needsHandoffReview || review.readinessCanContinue == false || review.missingSignals.isEmpty == false || review.selectedNextActionRequiresApproval == true
            add(
                id: "agent-trace",
                rank: needsReview ? 70 : 98,
                severity: review.hasMetadata == false ? .medium : (needsReview ? .low : .info),
                title: "AgentTrace",
                status: review.compactStatus,
                reason: review.hasMetadata ? "智能体下一步和证据缺口需要复核。" : "AgentTrace metadata 待同步。",
                icon: "point.topleft.down.curvedto.point.bottomright.up",
                reviewKind: "agent-trace",
                actionHint: needsReview ? "确认下一步、缺口和停止原因" : "抽查 handoff 摘要",
                isActionable: needsReview,
                hasMetadata: review.hasMetadata
            )
        }

        return items.sorted {
            if $0.rank != $1.rank {
                return $0.rank < $1.rank
            }
            return $0.reviewKind < $1.reviewKind
        }
    }

    private func missionRunStageTrack(
        phase: ClawAutonomousLoopPhase,
        session: ClawGatewaySession?
    ) -> [ClawMissionRunStage] {
        let activeIndex: Int
        switch phase {
        case .idle, .planning:
            activeIndex = 0
        case .waitingForUserApproval:
            activeIndex = 1
        case .dispatching:
            activeIndex = 2
        case .observingGateway, .needsAttention:
            activeIndex = 3
        case .completed:
            activeIndex = 4
        case .blocked:
            activeIndex = session == nil ? 1 : 3
        }

        let stages: [(title: String, icon: String)] = [
            ("计划", "list.bullet.rectangle.portrait.fill"),
            ("审批", "checkmark.seal.fill"),
            ("发送", "paperplane.fill"),
            ("观察", "waveform.path.ecg.rectangle.fill"),
            ("交付", "shippingbox.fill")
        ]

        return stages.enumerated().map { index, stage in
            ClawMissionRunStage(
                title: stage.title,
                icon: stage.icon,
                isComplete: phase == .completed || index < activeIndex,
                isActive: index == activeIndex,
                isBlocked: phase == .blocked && index == activeIndex
            )
        }
    }

    func selectSkill(_ skill: ClawSkill) {
        selectedSkill = skill
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query = skill.recommendedInputs.first ?? ""
        }
    }

    func submitCurrentQuery() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return
        }

        let skill = selectedSkill
        messages.append(ChatMessage(role: .user, text: trimmed, skillTitle: skill?.title))
        let response = LocalClawAgentRuntime().generate(
            prompt: trimmed,
            skill: skill,
            model: model,
            validation: validation
        )
        messages.append(ChatMessage(role: .assistant, text: response, skillTitle: skill?.title))
        query = ""
    }

    func scanLocalArtifacts() {
        let result = ModelArtifactStore.validate(
            manifest: model.artifactManifest,
            directoryURL: artifactDirectoryURL
        )
        applyValidation(result)
    }

    func stageManualImportPreview() {
        let result = LocalArtifactValidator.validate(
            manifest: model.artifactManifest,
            presentFiles: Set(model.artifactManifest.requiredFiles)
        )
        applyValidation(result)
    }

    func importArtifacts(from urls: [URL]) throws {
        let result = try ModelArtifactStore.importArtifacts(
            manifest: model.artifactManifest,
            sourceURLs: urls,
            destinationDirectoryURL: artifactDirectoryURL
        )
        applyValidation(result)
    }

    func draftAutomationPayload(for target: AutomationTarget) {
        let prompt = selectedSkill?.promptTemplate ?? "请根据当前任务生成 Claw 电脑接管计划。"
        let cleanGatewayURL = ClawGatewayLiveRequest.safeEndpointDisplay(clawGatewayProfile.endpoint)
        let destination = target.channel == .clawGateway ? cleanGatewayURL : target.endpoint
        lastAutomationDraft = """
        channel: \(target.channel.title)
        destination: \(destination.isEmpty ? "待配置" : destination)
        action: \(target.actionTitle)
        confirmationRequired: \(target.requiresUserConfirmation ? "true" : "false")
        payload:
          capability: \(selectedSkill?.title ?? "未选择")
          model: \(model.name)
          prompt: \(prompt)
          context: \(documents.first?.title ?? "未选择")
        """
    }

    var gatewayHasUnappliedChanges: Bool {
        gatewayURL != clawGatewayProfile.endpoint ||
            gatewayToken != appliedGatewayToken
    }

    var gatewayConfigurationIsReady: Bool {
        !gatewayHasUnappliedChanges &&
            (try? ClawGatewayConfiguration(endpoint: clawGatewayProfile.endpoint, token: appliedGatewayToken)) != nil &&
            ClawMobileBridge.tokenFingerprint(for: appliedGatewayToken) == clawGatewayProfile.tokenFingerprint
    }

    @discardableResult
    func saveGatewayConfiguration() -> Bool {
        let configuration: ClawGatewayConfiguration
        do {
            configuration = try ClawGatewayConfiguration(endpoint: gatewayURL, token: gatewayToken)
        } catch {
            gatewayConfigurationState = .invalidInput((error as? ClawGatewayConfigurationError) ?? .invalidRecord)
            return false
        }
        switch gatewayConfigurationStore.save(configuration) {
        case .saved:
            setGateway(url: configuration.endpoint, token: configuration.token)
            gatewayConfigurationState = .saved
            return true
        case .failed:
            gatewayConfigurationState = .saveFailed
        case .unavailable:
            gatewayConfigurationState = .unavailable
        }
        return false
    }

    func reloadSavedGatewayConfiguration() {
        switch gatewayConfigurationStore.load() {
        case .loaded(let configuration):
            setGateway(url: configuration.endpoint, token: configuration.token)
            gatewayConfigurationState = .restored
        case .none:
            setGateway(url: "", token: "")
            gatewayConfigurationState = .notSaved
        case .invalid:
            gatewayConfigurationState = .invalidRecord
        case .unavailable:
            gatewayConfigurationState = .unavailable
        }
    }

    func discardGatewayConfigurationDraft() {
        gatewayURL = clawGatewayProfile.endpoint
        gatewayToken = appliedGatewayToken
    }

    @discardableResult
    func clearSavedGatewayConfiguration() -> Bool {
        switch gatewayConfigurationStore.clear() {
        case .cleared:
            setGateway(url: "", token: "")
            gatewayConfigurationState = .cleared
            return true
        case .failed:
            gatewayConfigurationState = .clearFailed
        case .unavailable:
            gatewayConfigurationState = .unavailable
        }
        return false
    }

    private func invalidateGatewayConfigurationAuthorization() {
        clearArtifactPreview()
        invalidateModelPlanning()
        ordinaryTaskApprovals.removeAll()
        continuationReceipts.removeAll()
        advanceLiveGatewayPresentationGeneration()
        gatewayTransportProbeGeneration &+= 1
        gatewayReadinessGeneration &+= 1
        cancelGatewayReadinessTransport()
        invalidateContinuationAuthorization(reason: .profileChanged)
    }

    // Apply in memory only; production UI must first use the validated durable save API.
    func setGateway(url: String, token: String) {
        gatewayURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        gatewayToken = token
        appliedGatewayToken = token
        clawGatewayProfile.endpoint = url.trimmingCharacters(in: .whitespacesAndNewlines)
        clawGatewayProfile.tokenFingerprint = ClawMobileBridge.tokenFingerprint(for: token)
        gatewayConfigurationState = .volatile
        continuationReceipts.removeAll()
        invalidateContinuationAuthorization(reason: .profileChanged)
        resetGatewayTransportProbeState()
        resetGatewayReadinessState()
        automationTargets = automationTargets.map { target in
            var updated = target
            if updated.channel == .clawGateway {
                updated.isConfigured = gatewayConfigurationIsReady
            }
            return updated
        }
    }

    func generatePhoneAgentPlan() {
        invalidateModelPlanning()
        let trimmed = phoneAgentCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = trimmed.isEmpty ? "接管电脑，打开浏览器完成资料收集并整理结果" : trimmed
        phoneAgentCommand = command
        phoneAgentPlan = PhoneAgentPlanner.makePlan(
            command: command,
            capabilities: phoneAgentCapabilities
        )
        phoneAgentExecutionLog = "已生成计划，等待用户确认执行。"
        lastClawMobileEnvelope = "Claw 电脑接管计划已更新，可生成 computer-control envelope。"
    }

    @discardableResult
    func requestModelPlan<T: ClawModelPlanningTransport>(
        evidenceSelection: ClawArtifactPreviewSelection? = nil,
        transport: T = URLSessionClawModelPlanningTransport()
    ) async -> UUID? {
        guard modelPlanningTask == nil else { return nil }
        let request: ClawModelPlanningRequest
        let wire: ClawModelPlanningWireRequest
        let previewGeneration = artifactPreviewGeneration
        do {
            guard gatewayConfigurationIsReady else {
                throw ClawModelPlanningError.configuration
            }
            let evidence = try evidenceSelection.map { try planningEvidence(for: $0) }
            request = try ClawModelPlanningRequest(command: phoneAgentCommand, evidence: evidence)
            wire = try ClawModelPlanningWireRequest.make(request, profile: clawGatewayProfile, token: gatewayToken)
        } catch {
            modelPlanningPhase = .failed((error as? ClawModelPlanningError) ?? .configuration)
            return nil
        }
        modelPlanningGeneration &+= 1
        let generation = modelPlanningGeneration
        let binding = modelPlanningBinding()
        modelPlanningPhase = .requesting
        modelPlanningUsage = nil
        acceptedModelPlanID = nil
        acceptedModelPlanProfile = nil
        acceptedModelPlanCommandRevision = nil
        modelPlanningUsesArtifactPreview = evidenceSelection != nil
        let task = Task { try await transport.response(for: wire) }
        modelPlanningTask = task
        defer {
            if modelPlanningGeneration == generation {
                modelPlanningTask = nil
                modelPlanningUsesArtifactPreview = false
            }
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard !task.isCancelled, modelPlanningGeneration == generation else { return nil }
            guard modelPlanningBinding() == binding,
                  planningEvidenceIsCurrent(evidenceSelection, generation: previewGeneration) else {
                modelPlanningPhase = .stale
                return nil
            }
            let response = try ClawModelPlanningResponse.decode(data, nonce: request.nonce)
            phoneAgentPlan = response.proposal.plan(command: request.command)
            acceptedModelPlanID = phoneAgentPlan.id
            acceptedModelPlanProfile = canonicalProfileDigest(clawGatewayProfile)
            acceptedModelPlanCommandRevision = modelPlanningCommandRevision
            modelPlanningUsage = response.usage
            modelPlanningPhase = .ready
            phoneAgentExecutionLog = "自托管模型计划已校验，尚未生成、审批或发送电脑任务。"
            return phoneAgentPlan.id
        } catch {
            guard modelPlanningGeneration == generation else { return nil }
            if Task.isCancelled || task.isCancelled || error is CancellationError {
                modelPlanningPhase = .cancelled
            } else if modelPlanningBinding() != binding || !planningEvidenceIsCurrent(evidenceSelection, generation: previewGeneration) {
                modelPlanningPhase = .stale
            } else {
                modelPlanningPhase = .failed((error as? ClawModelPlanningError) ?? .transport)
            }
            return nil
        }
    }

    func cancelModelPlanning() {
        guard modelPlanningTask != nil else { return }
        invalidateModelPlanning()
        modelPlanningPhase = .cancelled
    }

    func cancelModelPlanning(using selection: ClawArtifactPreviewSelection) {
        guard isPlanning(using: selection) else { return }
        cancelModelPlanning()
    }

    private func invalidateModelPlanning() {
        modelPlanningGeneration &+= 1
        modelPlanningTask?.cancel()
        modelPlanningTask = nil
        modelPlanningUsesArtifactPreview = false
        acceptedModelPlanID = nil
        acceptedModelPlanProfile = nil
        acceptedModelPlanCommandRevision = nil
        modelPlanningUsage = nil
        if modelPlanningPhase != .idle { modelPlanningPhase = .stale }
    }

    private var hasCurrentModelPlan: Bool {
        phoneAgentPlan.source == .configuredModel && acceptedModelPlanID == phoneAgentPlan.id &&
            phoneAgentPlan.command == phoneAgentCommand.trimmingCharacters(in: .whitespacesAndNewlines) &&
            acceptedModelPlanCommandRevision == modelPlanningCommandRevision &&
            acceptedModelPlanProfile == canonicalProfileDigest(clawGatewayProfile) &&
            gatewayConfigurationIsReady
    }

    private func modelPlanningBinding() -> String {
        let task = clawMobileTasks.first
        let session = clawGatewaySessions.first
        return ClawContinuationContract.sha256([
            String(modelPlanningCommandRevision), ClawContinuationContract.sha256(phoneAgentCommand), phoneAgentPlan.id.uuidString,
            canonicalProfileDigest(clawGatewayProfile), task.map(canonicalTaskDigest) ?? "none",
            session?.id.uuidString ?? "none", String(session?.updatedAt.timeIntervalSinceReferenceDate ?? 0),
            String(gatewayEvents.count), autonomousLoop.phase.rawValue, autonomousLoop.taskID?.uuidString ?? "none",
            continuationAuthorizationFingerprint()
        ].joined(separator: "|"))
    }

    var availableArtifactPreviews: [ClawArtifactPreviewSelection] {
        let resolution = missionRunResolution
        guard gatewayConfigurationIsReady, let task = resolution.task, let session = resolution.session,
              session.taskID == task.id, session.channel == "iOS Controller -> Live Gateway",
              !simulatedGatewaySessionIDs.contains(session.id),
              liveGatewaySessionGenerations[session.id] == liveGatewayPresentationGeneration,
              let request = resolution.liveRequest, request.canAttemptLive, request.sessionID == session.id,
              request.endpoint == clawGatewayProfile.endpoint, request.tokenFingerprint == clawGatewayProfile.tokenFingerprint else { return [] }
        let artifacts = session.allArtifacts
        let counts = Dictionary(grouping: artifacts, by: \.id).mapValues(\.count)
        let binding = ClawContinuationContract.sha256("\(liveGatewayPresentationGeneration)|\(canonicalProfileDigest(clawGatewayProfile))")
        return artifacts.suffix(64).filter { artifact in
            ClawArtifactPreviewSelection.supports(artifact.kind) && counts[artifact.id] == 1
        }.map { ClawArtifactPreviewSelection(taskID: task.id, sessionID: session.id, artifact: $0, binding: binding) }
    }

    func canPlan(using selection: ClawArtifactPreviewSelection) -> Bool {
        (try? planningEvidence(for: selection)) != nil
    }

    func isPlanning(using selection: ClawArtifactPreviewSelection) -> Bool {
        modelPlanningTask != nil && modelPlanningUsesArtifactPreview && canPlan(using: selection)
    }

    private func planningEvidence(for selection: ClawArtifactPreviewSelection) throws -> ClawModelPlanningEvidence {
        guard gatewayConfigurationIsReady, availableArtifactPreviews.contains(selection),
              case .ready(let current, let content) = artifactPreviewState,
              current == selection else { throw ClawModelPlanningError.evidenceUnavailable }
        return try ClawModelPlanningEvidence(selection: selection, content: content)
    }

    private func planningEvidenceIsCurrent(_ selection: ClawArtifactPreviewSelection?, generation: Int) -> Bool {
        guard let selection else { return true }
        return artifactPreviewGeneration == generation && canPlan(using: selection)
    }

    func artifactPreviewState(for selection: ClawArtifactPreviewSelection) -> ClawArtifactPreviewState {
        guard availableArtifactPreviews.contains(selection) else { return .failed(selection, .stale) }
        return artifactPreviewState.selection == selection ? artifactPreviewState : .idle
    }

    func requestArtifactPreview<T: ClawArtifactPreviewTransport>(
        _ selection: ClawArtifactPreviewSelection, transport: T = URLSessionClawArtifactPreviewTransport()
    ) async {
        guard artifactPreviewTask == nil else { return }
        guard availableArtifactPreviews.contains(selection) else {
            artifactPreviewState = .failed(selection, .stale)
            return
        }
        clearArtifactPreview()
        let generation = artifactPreviewGeneration
        let request = ClawArtifactPreviewRequest(taskID: selection.taskID, artifactID: selection.artifact.id)
        do {
            let wire = try ClawArtifactPreviewWireRequest.make(request, profile: clawGatewayProfile, token: appliedGatewayToken)
            artifactPreviewState = .loading(selection)
            let task = Task { try await transport.response(for: wire) }
            artifactPreviewTask = task
            defer { if artifactPreviewGeneration == generation { artifactPreviewTask = nil } }
            let data = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard !task.isCancelled, artifactPreviewGeneration == generation else { return }
            guard availableArtifactPreviews.contains(selection) else {
                clearArtifactPreview()
                return
            }
            artifactPreviewState = .ready(selection, try ClawArtifactPreviewContent.decode(data, request: request, kind: selection.artifact.kind))
        } catch {
            guard artifactPreviewGeneration == generation else { return }
            guard availableArtifactPreviews.contains(selection) else {
                clearArtifactPreview()
                return
            }
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            artifactPreviewState = .failed(selection, cancelled ? .cancelled : (error as? ClawArtifactPreviewError) ?? .transport)
        }
    }

    func clearArtifactPreview(matching selection: ClawArtifactPreviewSelection? = nil) {
        if let selection, artifactPreviewState.selection != selection { return }
        if modelPlanningUsesArtifactPreview { cancelModelPlanning() }
        artifactPreviewGeneration &+= 1
        artifactPreviewTask?.cancel()
        artifactPreviewTask = nil
        artifactPreviewState = .idle
    }

    private func reconcileArtifactPreview() {
        if let selection = artifactPreviewState.selection, !availableArtifactPreviews.contains(selection) {
            clearArtifactPreview()
        }
    }

    func startAutonomousComputerTakeover(maxIterations: Int = 3) {
        guard prepareAutonomousComputerTakeover(maxIterations: maxIterations) else { return }
        updateAutonomousLoopAfterTaskQueued()
    }

    func startAutonomousComputerTakeoverOverLiveGateway<T: ClawGatewayTransport>(
        maxIterations: Int = 3, transport: T = URLSessionClawGatewayTransport()
    ) async {
        guard prepareAutonomousComputerTakeover(maxIterations: maxIterations) else { return }
        updateAutonomousLoopAfterTaskQueued(dispatchWhenReady: false)
        guard let task = clawMobileTasks.first, task.status == .queued || task.status == .readyToSend else { return }
        await dispatchAutonomousLoopTaskOverLiveGateway(task, transport: transport)
    }

    private func prepareAutonomousComputerTakeover(maxIterations: Int) -> Bool {
        if phoneAgentPlan.source == .configuredModel && !hasCurrentModelPlan {
            modelPlanningPhase = .stale
            return false
        }
        let trimmed = phoneAgentCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = trimmed.isEmpty ? "接管电脑，打开浏览器完成资料收集并整理结果" : trimmed
        if phoneAgentPlan.source == .rules { phoneAgentCommand = command }
        setAutonomousLoop(
            phase: .planning,
            iteration: 1,
            maxIterations: maxIterations,
            command: command,
            statusLine: "正在把自然语言任务拆成可审批的电脑接管计划。",
            lastDecision: "启动自治循环，先生成计划和 Claw computer-control envelope。",
            requiresUserApproval: false,
            taskID: nil,
            sessionID: nil,
            clearReferences: true,
            appendCheckpoint: "loop.start command=\(command)"
        )

        if phoneAgentPlan.source == .rules { generatePhoneAgentPlan() }
        queueClawMobileTaskFromCurrentPlan()
        return true
    }

    func approveAndContinueAutonomousLoop() {
        guard let task = prepareAutonomousLoopApproval() else { return }
        dispatchAutonomousLoopTask(task)
    }

    func approveAndContinueAutonomousLoopOverLiveGateway<T: ClawGatewayTransport>(
        transport: T = URLSessionClawGatewayTransport()
    ) async {
        guard let task = prepareAutonomousLoopApproval() else { return }
        await dispatchAutonomousLoopTaskOverLiveGateway(task, transport: transport)
    }

    private func prepareAutonomousLoopApproval() -> ClawMobileTask? {
        guard autonomousLoop.phase == .waitingForUserApproval else {
            return nil
        }
        guard let taskID = autonomousLoop.taskID, clawMobileTasks.first?.id == taskID else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "当前任务已变化，请重新生成并复核计划。",
                lastDecision: "审批继续失败：当前任务与 Mission 不匹配。",
                requiresUserApproval: false,
                appendCheckpoint: "loop.approval task_scope_changed"
            )
            return nil
        }
        approveTask(id: taskID)
        guard let task = clawMobileTasks.first, task.id == taskID else { return nil }
        guard task.status != .blocked else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "任务包含平台或策略阻断动作，不能发送到网关。",
                lastDecision: "审批后仍有 \(task.blockedCount) 个阻断动作。",
                requiresUserApproval: false,
                taskID: task.id,
                appendCheckpoint: "loop.blocked approvals=\(task.approvalCount) blocked=\(task.blockedCount)"
            )
            return nil
        }
        guard task.status == .readyToSend || task.status == .queued else { return nil }
        return task
    }

    func continueAutonomousLoopAfterReview() {
        guard autonomousLoop.phase == .needsAttention else {
            return
        }
        guard let latestSession = clawGatewaySessions.first else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "没有可继续观察的 Gateway 会话。",
                lastDecision: "继续失败：会话队列为空。",
                requiresUserApproval: false,
                appendCheckpoint: "loop.continue missing_session"
            )
            return
        }
        guard latestSession.retryableCount > 0 else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "当前会话需要人工处理，且没有可自动重试的动作。",
                lastDecision: "停止循环：Gateway 返回待确认或不可重试结果。",
                requiresUserApproval: true,
                sessionID: latestSession.id,
                appendCheckpoint: "loop.needs_manual_attention retryable=0"
            )
            return
        }
        guard autonomousLoop.iteration < autonomousLoop.maxIterations else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "已达到最大循环次数，停止自动重试。",
                lastDecision: "停止循环：iteration=\(autonomousLoop.iteration)，max=\(autonomousLoop.maxIterations)。",
                requiresUserApproval: true,
                sessionID: latestSession.id,
                appendCheckpoint: "loop.max_iterations"
            )
            return
        }

        let nextIteration = autonomousLoop.iteration + 1
        setAutonomousLoop(
            phase: .observingGateway,
            iteration: nextIteration,
            statusLine: "正在根据 Gateway 失败结果执行一次受控重试。",
            lastDecision: "发现 \(latestSession.retryableCount) 个可重试动作，进入第 \(nextIteration) 轮。",
            requiresUserApproval: false,
            sessionID: latestSession.id,
            appendCheckpoint: "loop.retry iteration=\(nextIteration) retryable=\(latestSession.retryableCount)"
        )
        guard canRetryLatestGatewayFailures else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "真实 Gateway 会话不能由模拟器重试。",
                lastDecision: "请重新审批并发送新的真实任务，保留当前失败证据。",
                requiresUserApproval: true,
                sessionID: latestSession.id,
                appendCheckpoint: "loop.retry refused_live_session"
            )
            return
        }
        retryLatestGatewayFailures()
        updateAutonomousLoopFromLatestGatewaySession()
    }

    func usePhoneAgentExample(_ command: String) {
        phoneAgentCommand = command
        generatePhoneAgentPlan()
    }

    func simulatePhoneAgentExecution() {
        let lines = phoneAgentPlan.steps.enumerated().map { index, step in
            let status: String
            if step.isAllowedOnIOS == false {
                status = "BLOCKED"
            } else if step.requiresUserConfirmation {
                status = "WAIT_CONFIRM"
            } else {
                status = "READY"
            }
            return "\(index + 1). [\(status)] \(step.title) -> \(step.surface.title)"
        }
        phoneAgentExecutionLog = """
        command: \(phoneAgentPlan.command)
        executableSteps: \(phoneAgentPlan.executableStepCount)
        confirmationRequired: \(phoneAgentPlan.confirmationCount)
        blockedOrGateway: \(phoneAgentPlan.blockedCount)
        steps:
        \(lines.joined(separator: "\n"))
        """
    }

    func queueClawMobileTaskFromCurrentPlan() {
        if phoneAgentPlan.source == .configuredModel && !hasCurrentModelPlan {
            modelPlanningPhase = .stale
            return
        }
        if modelPlanningTask != nil { cancelModelPlanning() }
        let task = ClawMobileBridge.makeTask(
            from: phoneAgentPlan,
            profile: clawGatewayProfile,
            selectedSkill: selectedSkill,
            documents: documents
        )
        clawMobileTasks.insert(task, at: 0)
        if phoneAgentPlan.source == .configuredModel {
            modelParameterReviewsRequired[task.id] = Set(task.actions.filter { ClawTaskArguments.isEditable($0.kind) }.map(\.id))
        }
        lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(task: task, profile: clawGatewayProfile)
        resetGatewayTransportProbeState()
        resetGatewayReadinessState()
        persistMissionRunCheckpointIfNeeded()
    }

    func canEditTaskArguments(_ context: ClawTaskArgumentEditorContext) -> Bool {
        guard let current = clawMobileTasks.first,
              current == context.task, current.continuationLineage == nil,
              current.status == .queued || current.status == .waitingForApproval || current.status == .readyToSend,
              current.actions.contains(context.action), context.action.approval != .blocked,
              ClawTaskArguments.isEditable(context.action.kind),
              !clawGatewaySessions.contains(where: { $0.taskID == current.id }) else { return false }
        return true
    }

    func requiresModelParameterReview(taskID: UUID, actionID: UUID) -> Bool {
        modelParameterReviewsRequired[taskID]?.contains(actionID) == true
    }

    func pendingModelParameterReviewCount(for task: ClawMobileTask) -> Int {
        task.actions.filter { requiresModelParameterReview(taskID: task.id, actionID: $0.id) }.count
    }

    @discardableResult
    func applyTaskArgumentInput(_ input: ClawTaskArgumentInput, context: ClawTaskArgumentEditorContext) -> Bool {
        guard canEditTaskArguments(context),
              let index = clawMobileTasks[0].actions.firstIndex(where: { $0.id == context.action.id }) else { return false }
        var action = context.action
        action.toolArguments = input.arguments(for: action.kind)
        guard ClawTaskArguments.issue(in: action) == nil else { return false }
        var updated = clawMobileTasks[0]
        updated.actions[index] = action
        updated.status = .waitingForApproval
        ordinaryTaskApprovals.removeValue(forKey: updated.id)
        clawMobileTasks[0] = updated
        modelParameterReviewsRequired[updated.id]?.remove(action.id)
        lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(task: updated, profile: clawGatewayProfile)
        lastGatewayEvent = "最终参数已更新，旧审批已撤销；请复核后重新审批，不会自动发送。"
        resetGatewayTransportProbeState()
        resetGatewayReadinessState()
        if autonomousLoop.taskID == updated.id {
            setAutonomousLoop(
                phase: .waitingForUserApproval,
                statusLine: "最终执行参数已更新，需要重新审批。",
                lastDecision: "旧审批已撤销；不会自动发送。",
                requiresUserApproval: true,
                appendCheckpoint: "loop.arguments updated"
            )
        }
        persistMissionRunCheckpointIfNeeded()
        return true
    }

    func ingestGatewayWireEvents(_ wireEvents: [ClawGatewayWireEvent]) {
        for wireEvent in wireEvents {
            guard canAcceptGatewayEvent(wireEvent.event) else { continue }
            ingestGatewayEvents([wireEvent.event])
            if canPresentGatewayEvent(wireEvent.event) {
                captureContinuationOffer(wireEvent.continuationOffer, for: wireEvent.event)
            }
        }
    }

    func prepareContinuationDraft(sourceTaskID: UUID, sourceSessionID: UUID) {
        guard let task = clawMobileTasks.first(where: { $0.id == sourceTaskID }),
              let session = clawGatewaySessions.first(where: {
                  $0.id == sourceSessionID && $0.taskID == sourceTaskID
              }),
              let review = ClawAgentTraceReviewSummary.latest(from: session),
              let artifactID = review.latestArtifactID else {
            continuationDraft = nil
            return
        }

        let sourceRound = task.continuationLineage?.childRound ?? 0
        let decisionDigest = review.continuationDecisionDigest(
            taskID: task.id,
            sessionID: session.id,
            artifactID: artifactID,
            round: sourceRound
        )
        let eligibility = review.continuationEligibility
        let selectedKind: ClawMobileActionKind
        let sourceRequiresApproval: Bool
        switch eligibility {
        case .ready(let kind):
            selectedKind = kind
            sourceRequiresApproval = false
        case .needsApproval(let kind):
            selectedKind = kind
            sourceRequiresApproval = true
        case .invalid:
            continuationDraft = nil
            return
        }

        let proposal = ClawContinuationActionArguments.makeAction(
            kind: selectedKind,
            objective: task.command,
            sourceTask: task
        )
        let loopAction = ClawContinuationActionArguments.makeLoopAction(objective: task.command)
        let receiptEntry = matchingReceipt(
            taskID: task.id,
            sessionID: session.id,
            artifactID: artifactID,
            decisionDigest: decisionDigest,
            round: sourceRound,
            selectedKind: selectedKind
        )
        let state: ClawContinuationDraftState
        let parameterIssues = proposal.issues
        var issues = parameterIssues
        if sourceRequiresApproval {
            issues.append(.approvalRequired)
        }
        if parameterIssues.isEmpty == false {
            state = .readyForInput
        } else if sourceRequiresApproval {
            state = .needsApproval
        } else if receiptEntry == nil {
            state = .stale
            issues.append(.missingReceipt)
        } else {
            state = .readyForApproval
        }

        continuationDraft = ClawContinuationDraft(
            sourceTaskID: task.id,
            sourceSessionID: session.id,
            sourceAgentTraceArtifactID: artifactID,
            sourceSessionUpdatedAt: session.updatedAt,
            sourceDecisionDigest: decisionDigest,
            sourceDecisionPolicy: review.selectedActionDecisionPolicy ?? "",
            sourceDecisionReason: review.selectedActionDecisionReason ?? "",
            sourceSelectedActionKind: selectedKind,
            sourceSelectedActionRequiresApproval: sourceRequiresApproval,
            sourceRound: sourceRound,
            proposedAction: proposal.action,
            proposedLoopAction: loopAction,
            receiptHandle: receiptEntry?.handle,
            receiptExpiresAt: receiptEntry?.offer.expiresAt,
            state: state,
            validationIssues: Array(Set(issues)).sorted { $0.rawValue < $1.rawValue }
        )
        persistMissionRunCheckpointIfNeeded()
    }

    @discardableResult
    func updateContinuationFileArguments(writePath: String, writeText: String) -> Bool {
        guard var draft = continuationDraft,
              draft.childTaskID == nil,
              draft.sourceSelectedActionKind == .manageFiles,
              draft.state == .readyForInput || draft.state == .readyForApproval || draft.state == .needsApproval else {
            return false
        }
        guard validateContinuationSource(draft) else {
            invalidateContinuationAuthorization(reason: .sourceTraceChanged)
            return false
        }
        if let handle = draft.receiptHandle {
            guard let receipt = continuationReceipts[handle] else {
                invalidateContinuationAuthorization(reason: .missingReceipt)
                return false
            }
            guard receipt.offer.expiresAt > Date.now else {
                invalidateContinuationAuthorization(reason: .receiptExpired)
                return false
            }
        } else if draft.sourceSelectedActionRequiresApproval == false {
            invalidateContinuationAuthorization(reason: .missingReceipt)
            return false
        }

        let arguments = ClawContinuationActionArguments.makeManageFilesArguments(
            writePath: writePath,
            writeText: writeText
        )
        draft.proposedAction.toolArguments = arguments
        let parameterIssues = ClawContinuationActionArguments.validate(
            kind: .manageFiles,
            arguments: arguments
        )
        if draft.sourceSelectedActionRequiresApproval {
            draft.validationIssues = Array(Set(parameterIssues + [.approvalRequired])).sorted { $0.rawValue < $1.rawValue }
            draft.state = parameterIssues.isEmpty ? .needsApproval : .readyForInput
        } else {
            draft.validationIssues = parameterIssues
            draft.state = parameterIssues.isEmpty ? .readyForApproval : .readyForInput
        }
        draft.updatedAt = Date.now
        continuationDraft = draft
        persistMissionRunCheckpointIfNeeded()
        return parameterIssues.isEmpty
    }

    @discardableResult
    func updateContinuationExtractionArguments(extractionGoal: String, outputPath: String) -> Bool {
        guard var draft = continuationDraft,
              draft.childTaskID == nil,
              draft.sourceSelectedActionKind == .extractData,
              draft.state == .readyForInput || draft.state == .readyForApproval || draft.state == .needsApproval else {
            return false
        }
        guard validateContinuationSource(draft) else {
            invalidateContinuationAuthorization(reason: .sourceTraceChanged)
            return false
        }
        guard clawGatewayProfile.allowedActionKinds.contains(.extractData) else {
            invalidateContinuationAuthorization(reason: .actionNotAllowed)
            return false
        }
        if let issue = continuationEditingAuthorizationIssue(for: draft) {
            invalidateContinuationAuthorization(reason: issue)
            return false
        }

        let arguments = ClawContinuationActionArguments.makeExtractDataArguments(
            extractionGoal: extractionGoal,
            outputPath: outputPath
        )
        draft.proposedAction.toolArguments = arguments
        let parameterIssues = ClawContinuationActionArguments.validate(
            kind: .extractData,
            arguments: arguments
        )
        if draft.sourceSelectedActionRequiresApproval {
            draft.validationIssues = Array(Set(parameterIssues + [.approvalRequired])).sorted { $0.rawValue < $1.rawValue }
            draft.state = parameterIssues.isEmpty ? .needsApproval : .readyForInput
        } else {
            draft.validationIssues = parameterIssues
            draft.state = parameterIssues.isEmpty ? .readyForApproval : .readyForInput
        }
        draft.updatedAt = Date.now
        continuationDraft = draft
        persistMissionRunCheckpointIfNeeded()
        return parameterIssues.isEmpty
    }

    @discardableResult
    func queueContinuationDraft(id: UUID) -> UUID? {
        guard var draft = continuationDraft,
              draft.id == id else {
            return nil
        }
        // Approval-gated parent decisions have no receipt-backed dispatch path.
        // Keep the editable draft visible instead of invalidating it as stale.
        guard draft.sourceSelectedActionRequiresApproval == false else {
            return nil
        }
        guard draft.state == .readyForApproval,
              draft.validationIssues.isEmpty,
              let handle = draft.receiptHandle,
              let receipt = continuationReceipts[handle],
              receipt.offer.expiresAt > Date(),
              validateContinuationSource(draft),
              clawGatewayProfile.allowedActionKinds.contains(draft.sourceSelectedActionKind) else {
            invalidateContinuationAuthorization(reason: .sourceScopeMismatch)
            return nil
        }

        guard draft.proposedAction.kind == draft.sourceSelectedActionKind,
              draft.proposedAction.approval == .userConfirmation,
              draft.proposedLoopAction.kind == .runAgentLoop,
              draft.proposedLoopAction.approval == .userConfirmation,
              ClawContinuationActionArguments.validate(
                  kind: draft.proposedAction.kind,
                  arguments: draft.proposedAction.toolArguments
              ).isEmpty,
              ClawContinuationActionArguments.validateLoop(draft.proposedLoopAction.toolArguments).isEmpty else {
            invalidateContinuationAuthorization(reason: .invalidArguments)
            return nil
        }

        let lineage = ClawContinuationLineage(
            contract: ClawContinuationLineage.contractVersion,
            parentTaskID: draft.sourceTaskID,
            parentSessionID: receipt.offer.parentSessionID,
            parentAgentTraceArtifactID: draft.sourceAgentTraceArtifactID,
            parentDecisionDigest: draft.sourceDecisionDigest,
            parentRound: draft.sourceRound,
            childRound: draft.sourceRound + 1,
            selectedActionKind: draft.sourceSelectedActionKind,
            decisionPolicy: draft.sourceDecisionPolicy,
            decisionReason: draft.sourceDecisionReason,
            receipt: handle
        )
        guard lineage.hasValidShape else {
            invalidateContinuationAuthorization(reason: .invalidDecision)
            return nil
        }

        let childTask = ClawMobileTask(
            command: "继续：\(clawMobileTasks.first(where: { $0.id == draft.sourceTaskID })?.command ?? "电脑任务")",
            summary: "可信续接草稿包含选中动作和新一轮 Agent Loop；必须重新审批后发送。",
            sourceDevice: clawGatewayProfile.deviceName,
            destinationGateway: clawGatewayProfile.endpoint.isEmpty ? "未配置" : clawGatewayProfile.endpoint,
            actions: [draft.proposedAction, draft.proposedLoopAction],
            status: .waitingForApproval,
            riskScore: 64,
            continuationLineage: lineage
        )
        clawMobileTasks.insert(childTask, at: 0)
        draft.state = .queued
        draft.childTaskID = childTask.id
        draft.updatedAt = Date()
        continuationDraft = draft
        lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(
            task: childTask,
            profile: clawGatewayProfile,
            redactingContinuationReceipt: true
        )
        persistMissionRunCheckpointIfNeeded()
        return childTask.id
    }

    func approveTask(id taskID: UUID) {
        guard let index = clawMobileTasks.firstIndex(where: { $0.id == taskID }) else {
            return
        }
        let task = clawMobileTasks[index]
        if gatewayHasUnappliedChanges && (gatewayDispatchMode == .liveGateway || task.continuationLineage != nil) {
            lastGatewayEvent = "Live Gateway 未审批：连接草稿尚未保存，请先保存连接并重新审批。"
            return
        }
        guard task.blockedCount == 0 else {
            clawMobileTasks[index].status = .blocked
            persistMissionRunCheckpointIfNeeded()
            return
        }
        guard let lineage = task.continuationLineage else {
            guard task.status == .queued || task.status == .waitingForApproval || task.status == .readyToSend else {
                return
            }
            let inputIssue = ClawTaskArguments.issue(in: task)?.message ??
                (pendingModelParameterReviewCount(for: task) > 0 ? "模型建议参数尚未逐项打开并应用确认。" : nil)
            if gatewayDispatchMode == .liveGateway, let issue = inputIssue {
                ordinaryTaskApprovals.removeValue(forKey: taskID)
                clawMobileTasks[index].status = .waitingForApproval
                if clawMobileTasks.first?.id == taskID {
                    let message = "Live Gateway 未发送：\(issue) 请先复核最终参数再审批。"
                    lastGatewayEvent = message
                    if autonomousLoop.taskID == taskID {
                        setAutonomousLoop(
                            phase: .waitingForUserApproval, statusLine: message,
                            lastDecision: "参数不完整，尚未审批或发送。", requiresUserApproval: true,
                            appendCheckpoint: "loop.approval arguments_required"
                        )
                    }
                }
                persistMissionRunCheckpointIfNeeded()
                return
            }
            var approved = task
            approved.status = .readyToSend
            approved.destinationGateway = clawGatewayProfile.endpoint
            ordinaryTaskApprovals[taskID] = OrdinaryTaskApproval(
                taskDigest: canonicalTaskDigest(approved),
                profileDigest: canonicalProfileDigest(clawGatewayProfile)
            )
            clawMobileTasks[index] = approved
            lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(
                task: clawMobileTasks[index],
                profile: clawGatewayProfile
            )
            persistMissionRunCheckpointIfNeeded()
            return
        }
        if task.status == .readyToSend, validateContinuationApproval(for: task) {
            return
        }
        guard task.status == .waitingForApproval,
              validateContinuationTask(task),
              let receiptEntry = continuationReceipts[lineage.receipt],
              receiptEntry.offer.expiresAt > Date(),
              receiptEntry.offer.parentTaskID == lineage.parentTaskID,
              receiptEntry.offer.parentSessionID == lineage.parentSessionID,
              receiptEntry.offer.parentDecisionDigest == lineage.parentDecisionDigest,
              receiptEntry.offer.selectedActionKind == lineage.selectedActionKind else {
            invalidateContinuationAuthorization(reason: .approvalInvalidated)
            return
        }

        var approvedTask = task
        approvedTask.status = .readyToSend
        let rawEnvelope = ClawMobileBridge.makeEnvelopeString(
            task: approvedTask,
            profile: clawGatewayProfile,
            continuationReceipt: receiptEntry.offer.receipt
        )
        let taskDigest = canonicalTaskDigest(approvedTask)
        let profileDigest = canonicalProfileDigest(clawGatewayProfile)
        let lineageDigest = ClawContinuationContract.sha256(
            lineage.parentDecisionDigest + "|" + ClawContinuationContract.sha256(receiptEntry.offer.receipt)
        )
        continuationApprovalRecords[taskID] = ClawContinuationApprovalRecord(
            taskID: taskID,
            canonicalTaskDigest: taskDigest,
            canonicalProfileDigest: profileDigest,
            lineageDigest: lineageDigest,
            approvedAt: Date()
        )
        frozenContinuationEnvelopes[taskID] = rawEnvelope
        clawMobileTasks[index] = approvedTask
        lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(
            task: clawMobileTasks[index],
            profile: clawGatewayProfile,
            redactingContinuationReceipt: true
        )
        if var draft = continuationDraft, draft.childTaskID == taskID {
            draft.state = .approvedFrozen
            draft.updatedAt = Date()
            continuationDraft = draft
        }
        persistMissionRunCheckpointIfNeeded()
    }

    func approveLatestClawMobileTask() {
        guard let taskID = clawMobileTasks.first?.id else { return }
        approveTask(id: taskID)
    }

    func simulateSendLatestClawMobileTask() {
        guard let taskID = clawMobileTasks.first?.id else { return }
        sendTask(id: taskID, mode: .simulatedEventStream)
    }

    func sendLatestClawMobileTask() {
        guard let taskID = clawMobileTasks.first?.id else { return }
        sendTask(id: taskID)
    }

    func sendTask(id taskID: UUID) {
        sendTask(id: taskID, mode: gatewayDispatchMode)
    }

    private func sendTask(id taskID: UUID, mode: ClawGatewayDispatchMode) {
        guard clawMobileTasks.first(where: { $0.id == taskID })?.continuationLineage == nil else {
            lastGatewayEvent = "可信续接必须通过 live transport 显式发送；同步入口不会消费 receipt。"
            return
        }
        guard let dispatch = beginGatewaySession(taskID: taskID, mode: mode) else {
            return
        }

        switch dispatch.mode {
        case .simulatedEventStream:
            gatewayConnectionSessionID = dispatch.sessionID
            gatewayConnectionState = .simulated
            let events = ClawGatewayEventStream.simulatedEvents(
                task: dispatch.task,
                profile: clawGatewayProfile,
                sessionID: dispatch.sessionID,
                startingSequence: 1
            )
            ingestGatewayEvents(events)
        case .liveGateway:
            prepareLiveGatewayRequest(
                task: dispatch.task,
                sessionID: dispatch.sessionID,
                envelopeJSON: dispatch.envelopeJSON
            )
        }
    }

    func sendLatestClawMobileTaskOverLiveGateway<T: ClawGatewayTransport>(
        transport: T = URLSessionClawGatewayTransport()
    ) async {
        guard let taskID = clawMobileTasks.first?.id else { return }
        await sendTaskOverLiveGateway(id: taskID, transport: transport)
    }

    func sendTaskOverLiveGateway<T: ClawGatewayTransport>(
        id taskID: UUID,
        transport: T = URLSessionClawGatewayTransport()
    ) async {
        if let task = clawMobileTasks.first(where: { $0.id == taskID }),
           task.continuationLineage != nil {
            guard task.status == .readyToSend,
                  validateContinuationApproval(for: task),
                  let frozenEnvelope = frozenContinuationEnvelopes[taskID] else { return }
            let preflight = ClawGatewayLiveClient.makeRequest(
                task: task,
                profile: clawGatewayProfile,
                envelopeJSON: frozenEnvelope,
                rawToken: gatewayToken,
                sessionID: UUID()
            )
            guard preflight.canAttemptLive else {
                if clawMobileTasks.first?.id == taskID {
                    gatewayConnectionState = .notConfigured
                    lastGatewayEvent = "可信续接 live preflight 未通过；receipt 保持冻结且未发送。"
                }
                return
            }
        }
        guard let dispatch = beginGatewaySession(taskID: taskID, mode: .liveGateway),
              let request = prepareLiveGatewayRequest(
                task: dispatch.task,
                sessionID: dispatch.sessionID,
                envelopeJSON: dispatch.envelopeJSON
              ), request.canAttemptLive else { return }

        do {
            try Task.checkCancellation()
            if ownsLiveGatewayPresentation(taskID: taskID, sessionID: dispatch.sessionID) {
                gatewayConnectionState = .streaming
            }
            let stream = transport.streamEvents(
                request: request,
                envelopeJSON: dispatch.envelopeJSON,
                sessionID: dispatch.sessionID,
                taskID: taskID
            )
            for try await wireEvent in stream {
                try Task.checkCancellation()
                let event = wireEvent.event
                guard event.taskID == taskID, event.sessionID == dispatch.sessionID,
                      canAcceptGatewayEvent(event) else { continue }
                ingestGatewayWireEvents([wireEvent])
                if event.kind == .sessionCompleted {
                    if dispatch.task.continuationLineage != nil {
                        let failed = clawGatewaySessions.first { $0.id == dispatch.sessionID }?.status != .completed
                        if failed {
                            markContinuationTransportFailed(taskID: taskID)
                        } else if ownsLiveGatewayPresentation(taskID: taskID, sessionID: dispatch.sessionID) {
                            markContinuationTransportSucceeded(taskID: taskID)
                        }
                    }
                    // The first accepted terminal owns the outcome, not trailing frames or socket errors.
                    return
                }
            }
            finishLiveGatewayLocally(
                task: dispatch.task, sessionID: dispatch.sessionID,
                failure: Task.isCancelled ? .cancelled : .incomplete
            )
        } catch {
            finishLiveGatewayLocally(
                task: dispatch.task, sessionID: dispatch.sessionID,
                failure: Task.isCancelled || error is CancellationError ? .cancelled : .transport
            )
        }
    }

    private enum LiveGatewayFailure: String {
        case preflight = "live_preflight_failed"
        case transport = "live_transport_failed"
        case incomplete = "live_transport_incomplete"
        case cancelled = "live_transport_cancelled"
    }

    private func ownsLiveGatewayPresentation(taskID: UUID, sessionID: UUID) -> Bool {
        clawMobileTasks.first?.id == taskID && gatewayConnectionSessionID == sessionID &&
            liveGatewaySessionGenerations[sessionID] == liveGatewayPresentationGeneration
    }

    private func advanceLiveGatewayPresentationGeneration() {
        clearArtifactPreview()
        if let sessionID = gatewayConnectionSessionID,
           liveGatewaySessionGenerations[sessionID] == liveGatewayPresentationGeneration,
           let session = clawGatewaySessions.first(where: { $0.id == sessionID }) {
            // Preserve facts already presented; detached transports may update history, not this projection.
            detachedLivePresentations[sessionID] = DetachedLivePresentation(
                session: session,
                request: lastGatewayLiveRequest?.sessionID == sessionID ? lastGatewayLiveRequest : nil,
                events: gatewayEvents.filter { $0.sessionID == sessionID && $0.taskID == session.taskID },
                connectionState: gatewayConnectionState
            )
        }
        liveGatewayPresentationGeneration += 1
    }

    private func canAcceptGatewayEvent(_ event: ClawGatewayEvent) -> Bool {
        guard clawGatewaySessions.contains(where: {
            $0.id == event.sessionID && $0.taskID == event.taskID
        }) else { return false }
        // Simulated sessions retain their explicit retry contract; live terminals are immutable.
        return liveGatewaySessionGenerations[event.sessionID] == nil || !gatewayEvents.contains {
            $0.sessionID == event.sessionID && $0.taskID == event.taskID && $0.kind == .sessionCompleted
        }
    }

    private func canPresentGatewayEvent(_ event: ClawGatewayEvent) -> Bool {
        guard clawMobileTasks.first?.id == event.taskID else { return false }
        if liveGatewaySessionGenerations[event.sessionID] != nil {
            return ownsLiveGatewayPresentation(taskID: event.taskID, sessionID: event.sessionID)
        }
        return true
    }

    private func finishLiveGatewayLocally(
        task: ClawMobileTask, sessionID: UUID, failure: LiveGatewayFailure
    ) {
        let nextSequence = (gatewayEvents.filter {
            $0.taskID == task.id && $0.sessionID == sessionID
        }.map(\.sequence).max() ?? 0) + 1
        let summary: String
        if failure == .preflight {
            summary = "Live Gateway 未发送，配置待修正（\(failure.rawValue)）；未尝试 transport，不会模拟执行。"
        } else {
            summary = "Live Gateway 结果未确认；已收到的真实证据保留，不会模拟执行或自动重发。transportError=\(failure.rawValue) 结束本地等待不代表撤销远端执行。"
        }
        let event = ClawGatewayEvent(
            sessionID: sessionID, taskID: task.id, sequence: nextSequence,
            kind: .sessionCompleted, resultStatus: .failed,
            summary: summary, isRetryable: false
        )
        guard canAcceptGatewayEvent(event) else { return }
        let ownsPresentation = ownsLiveGatewayPresentation(taskID: task.id, sessionID: sessionID)
        ingestGatewayEvents([event])
        if failure == .preflight, ownsPresentation {
            gatewayConnectionState = .notConfigured
            persistMissionRunCheckpointIfNeeded()
        }
        if task.continuationLineage != nil {
            markContinuationTransportFailed(taskID: task.id)
        }
    }

    private func markContinuationTransportFailed(taskID: UUID) {
        let ownsPresentation = clawGatewaySessions.first(where: { $0.taskID == taskID }).map {
            ownsLiveGatewayPresentation(taskID: taskID, sessionID: $0.id)
        } ?? false
        if ownsPresentation {
            gatewayConnectionState = .failed
        }
        if (ownsPresentation || clawMobileTasks.first?.id != taskID),
           let index = clawMobileTasks.firstIndex(where: { $0.id == taskID }) {
            clawMobileTasks[index].status = .blocked
        }
        if ownsPresentation,
           var draft = continuationDraft, draft.childTaskID == taskID {
            draft.state = .blocked
            draft.updatedAt = Date()
            continuationDraft = draft
        }
        if ownsPresentation {
            persistMissionRunCheckpointIfNeeded()
        }
    }

    private func markContinuationTransportSucceeded(taskID: UUID) {
        guard var draft = continuationDraft, draft.childTaskID == taskID else {
            return
        }
        draft.state = .sent
        draft.updatedAt = Date()
        continuationDraft = draft
        persistMissionRunCheckpointIfNeeded()
    }

    private func beginGatewaySession(
        taskID: UUID,
        mode: ClawGatewayDispatchMode
    ) -> (task: ClawMobileTask, sessionID: UUID, mode: ClawGatewayDispatchMode, envelopeJSON: String)? {
        guard let index = clawMobileTasks.firstIndex(where: { $0.id == taskID }) else {
            return nil
        }
        let candidate = clawMobileTasks[index]
        if mode == .liveGateway && gatewayHasUnappliedChanges {
            lastGatewayEvent = "Live Gateway 未发送：连接草稿尚未保存，不会把新凭据发送到旧地址。"
            return nil
        }
        let envelopeJSON: String
        if candidate.continuationLineage != nil {
            if candidate.status == .sent {
                return nil
            }
            guard mode == .liveGateway,
                  candidate.status == .readyToSend,
                  validateContinuationApproval(for: candidate),
                  let frozen = frozenContinuationEnvelopes[candidate.id] else {
                invalidateContinuationAuthorization(reason: .approvalInvalidated)
                return nil
            }
            envelopeJSON = frozen
        } else {
            guard candidate.status == .readyToSend || candidate.status == .queued else {
                lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(task: candidate, profile: clawGatewayProfile)
                return nil
            }
            if mode == .liveGateway, let issue = ordinaryLiveDispatchIssue(candidate) {
                lastGatewayEvent = issue
                return nil
            }
            // Ordinary Gateway preflight accepts only sent; continuation retains its frozen readyToSend envelope.
            var wireTask = candidate
            wireTask.status = .sent
            envelopeJSON = ClawMobileBridge.makeEnvelopeString(task: wireTask, profile: clawGatewayProfile)
        }
        if candidate.status == .readyToSend || candidate.status == .queued {
            ordinaryTaskApprovals.removeValue(forKey: candidate.id)
            modelParameterReviewsRequired.removeValue(forKey: candidate.id)
            clawMobileTasks[index].status = .sent
            let task = clawMobileTasks[index]
            let session = ClawGatewayEventStream.makePreparedSession(
                task: task,
                profile: clawGatewayProfile,
                mode: mode
            )
            let preparedEvent = ClawGatewayEventStream.sessionPreparedEvent(
                task: task,
                sessionID: session.id,
                mode: mode
            )
            clawGatewaySessions.insert(session, at: 0)
            if mode == .simulatedEventStream {
                simulatedGatewaySessionIDs.insert(session.id)
            }
            resetGatewayTransportProbeState()
            ingestGatewayEvents([preparedEvent])
            lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(
                task: task,
                profile: clawGatewayProfile,
                redactingContinuationReceipt: task.continuationLineage != nil
            )
            if let handle = task.continuationLineage?.receipt {
                continuationReceipts.removeValue(forKey: handle)
                frozenContinuationEnvelopes.removeValue(forKey: task.id)
                continuationApprovalRecords.removeValue(forKey: task.id)
            }
            return (task, session.id, mode, envelopeJSON)
        }
        return nil
    }

    private func ordinaryLiveDispatchIssue(_ task: ClawMobileTask) -> String? {
        guard !gatewayHasUnappliedChanges else {
            return "Live Gateway 未发送：连接草稿尚未保存，请先保存连接并重新审批。"
        }
        if let issue = ClawTaskArguments.issue(in: task) {
            return "Live Gateway 未发送：\(issue.message) 请在计划与审批中复核最终参数。"
        }
        guard pendingModelParameterReviewCount(for: task) == 0 else {
            return "Live Gateway 未发送：模型建议参数尚未逐项打开并应用确认，请先复核再审批。"
        }
        guard ClawMobileBridge.tokenFingerprint(for: gatewayToken) == clawGatewayProfile.tokenFingerprint else {
            return "Live Gateway 未发送：运行时凭据已变化，请先保存连接配置并重新审批。"
        }
        guard task.blockedCount == 0, task.status == .readyToSend,
              let approval = ordinaryTaskApprovals[task.id],
              approval.taskDigest == canonicalTaskDigest(task),
              approval.profileDigest == canonicalProfileDigest(clawGatewayProfile) else {
            return "Live Gateway 未发送：最终任务或 Gateway 配置尚未获当前审批，请重新审批。"
        }
        return nil
    }

    @discardableResult
    private func prepareLiveGatewayRequest(
        task: ClawMobileTask,
        sessionID: UUID,
        envelopeJSON: String? = nil
    ) -> ClawGatewayLiveRequest? {
        let envelope = envelopeJSON ?? ClawMobileBridge.makeEnvelopeString(task: task, profile: clawGatewayProfile)
        lastClawMobileEnvelope = ClawMobileBridge.makeEnvelopeString(
            task: task,
            profile: clawGatewayProfile,
            redactingContinuationReceipt: task.continuationLineage != nil
        )
        let request = ClawGatewayLiveClient.makeRequest(
            task: task,
            profile: clawGatewayProfile,
            envelopeJSON: envelope,
            rawToken: gatewayToken,
            sessionID: sessionID
        )
        lastGatewayLiveRequest = request
        gatewayConnectionSessionID = sessionID
        liveGatewaySessionGenerations[sessionID] = liveGatewayPresentationGeneration
        gatewayConnectionState = request.canAttemptLive ? .awaitingGateway : .notConfigured
        let liveEvent = ClawGatewayLiveClient.liveRequestPreparedEvent(
            task: task,
            sessionID: sessionID,
            request: request,
            sequence: 1
        )
        ingestGatewayEvents([liveEvent])

        if !request.canAttemptLive {
            finishLiveGatewayLocally(task: task, sessionID: sessionID, failure: .preflight)
        } else if let session = clawGatewaySessions.first(where: { $0.id == sessionID && $0.taskID == task.id }) {
            lastGatewayEvent = ClawGatewayLiveClient.requestSummary(request, session: session)
        }
        return request
    }

    func ingestGatewayEvents(_ events: [ClawGatewayEvent]) {
        let orderedEvents = events.sorted {
            if $0.sequence == $1.sequence {
                return $0.createdAt < $1.createdAt
            }
            return $0.sequence < $1.sequence
        }
        var acceptedEvents: [ClawGatewayEvent] = []

        for event in orderedEvents {
            if liveGatewaySessionGenerations[event.sessionID] != nil,
               acceptedEvents.contains(where: { $0.sessionID == event.sessionID && $0.kind == .sessionCompleted }) {
                continue
            }
            guard canAcceptGatewayEvent(event), let sessionIndex = clawGatewaySessions.firstIndex(where: {
                $0.id == event.sessionID && $0.taskID == event.taskID
            }) else {
                continue
            }
            clawGatewaySessions[sessionIndex] = ClawGatewayEventStream.apply(
                event: event,
                to: clawGatewaySessions[sessionIndex]
            )
            acceptedEvents.append(event)
        }

        guard acceptedEvents.isEmpty == false else {
            return
        }

        gatewayEvents.append(contentsOf: acceptedEvents)
        gatewayEvents.sort {
            if $0.createdAt == $1.createdAt {
                return $0.sequence < $1.sequence
            }
            return $0.createdAt < $1.createdAt
        }

        if let event = acceptedEvents.last(where: canPresentGatewayEvent),
           let eventSession = clawGatewaySessions.first(where: { $0.id == event.sessionID }) {
            if event.sessionID == gatewayConnectionSessionID {
                if event.kind == .sessionCompleted {
                    gatewayConnectionState = eventSession.status == .completed ? .completed : .failed
                } else if event.kind == .fallbackUsed {
                    gatewayConnectionState = .fallbackSimulated
                } else if liveGatewaySessionGenerations[event.sessionID] != nil,
                          isLiveGatewayProgressEvent(event),
                          gatewayConnectionState != .fallbackSimulated,
                          gatewayConnectionState != .failed {
                    gatewayConnectionState = .streaming
                }
            }
            if event.sessionID == gatewayConnectionSessionID {
                lastGatewayEvent = ClawGatewayEventStream.eventSummary(for: eventSession, latestEvent: event)
            }
        }

        let currentTaskID = clawMobileTasks.first?.id
        if acceptedEvents.contains(where: { $0.taskID == currentTaskID && canPresentGatewayEvent($0) }) {
            persistMissionRunCheckpointIfNeeded()
        }
    }

    private func isLiveGatewayProgressEvent(_ event: ClawGatewayEvent) -> Bool {
        switch event.kind {
        case .gatewayConnected,
             .actionStarted,
             .artifactStored,
             .actionCompleted,
             .actionFailed,
             .approvalRequested,
             .actionSkipped:
            return true
        case .sessionPrepared, .liveRequestPrepared, .sessionCompleted, .fallbackUsed:
            return false
        }
    }

    private func captureContinuationOffer(
        _ offer: ClawGatewayContinuationOffer?,
        for event: ClawGatewayEvent
    ) {
        guard let offer,
              event.kind == .sessionCompleted,
              event.resultStatus != .failed,
              offer.hasValidShape,
              offer.expiresAt > Date(),
              offer.expiresAt.timeIntervalSinceNow <= 600,
              offer.parentTaskID == event.taskID,
              let task = clawMobileTasks.first(where: { $0.id == offer.parentTaskID }),
              let session = clawGatewaySessions.first(where: {
                  $0.id == event.sessionID && $0.taskID == offer.parentTaskID
              }),
              session.status == .completed,
              let review = ClawAgentTraceReviewSummary.latest(from: session),
              review.latestArtifactID == offer.parentAgentTraceArtifactID,
              review.continuationEligibility == .ready(offer.selectedActionKind) else {
            return
        }
        let round = task.continuationLineage?.childRound ?? 0
        let digest = review.continuationDecisionDigest(
            taskID: task.id,
            sessionID: session.id,
            artifactID: offer.parentAgentTraceArtifactID,
            round: round
        )
        guard digest == offer.parentDecisionDigest, round == offer.parentRound else {
            return
        }

        pruneContinuationReceipts()
        if continuationReceipts.count >= 128,
           let oldest = continuationReceipts.values.min(by: {
               $0.offer.expiresAt < $1.offer.expiresAt
           }) {
            continuationReceipts.removeValue(forKey: oldest.handle)
        }
        let handle = UUID().uuidString.lowercased()
        continuationReceipts[handle] = ContinuationReceiptEntry(
            handle: handle,
            localSessionID: event.sessionID,
            offer: offer
        )
    }

    private func pruneContinuationReceipts(now: Date = Date()) {
        continuationReceipts = continuationReceipts.filter { $0.value.offer.expiresAt > now }
    }

    private func matchingReceipt(
        taskID: UUID,
        sessionID: UUID,
        artifactID: UUID,
        decisionDigest: String,
        round: Int,
        selectedKind: ClawMobileActionKind
    ) -> ContinuationReceiptEntry? {
        continuationReceipts.values.first { entry in
            let offer = entry.offer
            return offer.expiresAt > Date() &&
                offer.parentTaskID == taskID &&
                entry.localSessionID == sessionID &&
                offer.parentAgentTraceArtifactID == artifactID &&
                offer.parentDecisionDigest == decisionDigest &&
                offer.parentRound == round &&
                offer.selectedActionKind == selectedKind
        }
    }

    private func continuationEditingAuthorizationIssue(
        for draft: ClawContinuationDraft
    ) -> ClawContinuationValidationIssue? {
        guard draft.proposedAction.kind == draft.sourceSelectedActionKind,
              draft.proposedAction.approval == .userConfirmation else {
            return .sourceScopeMismatch
        }
        if let handle = draft.receiptHandle {
            guard let entry = continuationReceipts[handle] else {
                return .missingReceipt
            }
            guard entry.offer.expiresAt > Date.now else {
                return .receiptExpired
            }
            let offer = entry.offer
            guard offer.hasValidShape,
                  offer.parentTaskID == draft.sourceTaskID,
                  entry.localSessionID == draft.sourceSessionID,
                  offer.parentAgentTraceArtifactID == draft.sourceAgentTraceArtifactID,
                  offer.parentDecisionDigest == draft.sourceDecisionDigest,
                  offer.parentRound == draft.sourceRound,
                  offer.selectedActionKind == draft.sourceSelectedActionKind,
                  draft.receiptExpiresAt == offer.expiresAt else {
                return .sourceScopeMismatch
            }
        } else if draft.sourceSelectedActionRequiresApproval == false {
            return .missingReceipt
        }
        return nil
    }

    private func validateContinuationSource(_ draft: ClawContinuationDraft) -> Bool {
        guard let task = clawMobileTasks.first(where: { $0.id == draft.sourceTaskID }),
              let session = clawGatewaySessions.first(where: {
                  $0.id == draft.sourceSessionID && $0.taskID == draft.sourceTaskID
              }),
              session.updatedAt == draft.sourceSessionUpdatedAt,
              let review = ClawAgentTraceReviewSummary.latest(from: session),
              review.latestArtifactID == draft.sourceAgentTraceArtifactID else {
            return false
        }
        let expectedEligibility: ClawContinuationEligibility = draft.sourceSelectedActionRequiresApproval
            ? .needsApproval(draft.sourceSelectedActionKind)
            : .ready(draft.sourceSelectedActionKind)
        guard review.continuationEligibility == expectedEligibility else {
            return false
        }
        let round = task.continuationLineage?.childRound ?? 0
        return review.continuationDecisionDigest(
            taskID: task.id,
            sessionID: session.id,
            artifactID: draft.sourceAgentTraceArtifactID,
            round: round
        ) == draft.sourceDecisionDigest
    }

    private func validateContinuationTask(_ task: ClawMobileTask) -> Bool {
        guard let lineage = task.continuationLineage,
              lineage.hasValidShape,
              task.id != lineage.parentTaskID,
              task.actions.count == 2,
              task.actions[0].kind == lineage.selectedActionKind,
              task.actions[1].kind == .runAgentLoop,
              task.actions[0].id != task.actions[1].id,
              task.actions.allSatisfy({ $0.approval == .userConfirmation }),
              task.actions.allSatisfy({ clawGatewayProfile.allowedActionKinds.contains($0.kind) }),
              ClawContinuationActionArguments.validate(
                  kind: task.actions[0].kind,
                  arguments: task.actions[0].toolArguments
              ).isEmpty,
              ClawContinuationActionArguments.validateLoop(task.actions[1].toolArguments).isEmpty else {
            return false
        }
        return true
    }

    private func validateContinuationApproval(for task: ClawMobileTask) -> Bool {
        guard let lineage = task.continuationLineage,
              let record = continuationApprovalRecords[task.id],
              let receipt = continuationReceipts[lineage.receipt],
              receipt.offer.expiresAt > Date(),
              record.canonicalTaskDigest == canonicalTaskDigest(task),
              record.canonicalProfileDigest == canonicalProfileDigest(clawGatewayProfile) else {
            return false
        }
        let expectedLineageDigest = ClawContinuationContract.sha256(
            lineage.parentDecisionDigest + "|" + ClawContinuationContract.sha256(receipt.offer.receipt)
        )
        return record.lineageDigest == expectedLineageDigest && validateContinuationTask(task)
    }

    private func canonicalTaskDigest(_ task: ClawMobileTask) -> String {
        var sanitized = task
        if let lineage = sanitized.continuationLineage {
            sanitized.continuationLineage = lineage.replacingReceipt(with: "vault-handle-omitted")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(sanitized)) ?? Data()
        return ClawContinuationContract.sha256(String(decoding: data, as: UTF8.self))
    }

    private func canonicalProfileDigest(_ profile: ClawGatewayProfile) -> String {
        let allowed = profile.allowedActionKinds.map(\.rawValue).sorted().joined(separator: ",")
        let value = [
            profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            profile.deviceName,
            profile.securityMode.rawValue,
            profile.tokenFingerprint,
            allowed,
            String(profile.requiresApprovalForSensitiveData),
            String(profile.auditEnabled)
        ].joined(separator: "|")
        return ClawContinuationContract.sha256(value)
    }

    private func invalidateContinuationAuthorization(reason: ClawContinuationValidationIssue) {
        continuationApprovalRecords.removeAll()
        frozenContinuationEnvelopes.removeAll()
        guard var draft = continuationDraft else { return }
        draft.state = .stale
        if draft.validationIssues.contains(reason) == false {
            draft.validationIssues.append(reason)
        }
        draft.updatedAt = Date()
        continuationDraft = draft
        if let childTaskID = draft.childTaskID,
           let index = clawMobileTasks.firstIndex(where: { $0.id == childTaskID }),
           clawMobileTasks[index].status != .sent {
            clawMobileTasks[index].status = .waitingForApproval
        }
        persistMissionRunCheckpointIfNeeded()
    }

    private func continuationFileArgumentsPresentation(
        draft: ClawContinuationDraft,
        state: ClawContinuationDraftState
    ) -> ClawContinuationFileArgumentsPresentationSummary {
        guard draft.sourceSelectedActionKind == .manageFiles else {
            return .unavailable
        }
        let isEditable = draft.childTaskID == nil &&
            (state == .readyForInput || state == .readyForApproval || state == .needsApproval)
        guard isEditable else {
            return .unavailable
        }
        let arguments = draft.proposedAction.toolArguments
        let validationMessage = ClawContinuationActionArguments.validationMessage(
            kind: .manageFiles,
            arguments: arguments
        )
        return ClawContinuationFileArgumentsPresentationSummary(
            writePath: arguments["writePath"] ?? "",
            writeText: arguments["writeText"] ?? "",
            validationMessage: validationMessage,
            isValid: validationMessage == nil && ClawContinuationActionArguments.validate(
                kind: .manageFiles,
                arguments: arguments
            ).isEmpty,
            isEditable: isEditable,
            isVisible: isEditable
        )
    }

    private func continuationExtractionArgumentsPresentation(
        draft: ClawContinuationDraft,
        state: ClawContinuationDraftState
    ) -> ClawContinuationExtractionArgumentsPresentationSummary {
        guard draft.sourceSelectedActionKind == .extractData else {
            return .unavailable
        }
        let isEditable = draft.childTaskID == nil &&
            (state == .readyForInput || state == .readyForApproval || state == .needsApproval)
        guard isEditable else {
            return .unavailable
        }
        let arguments = draft.proposedAction.toolArguments
        let validationMessage = ClawContinuationActionArguments.validationMessage(
            kind: .extractData,
            arguments: arguments
        )
        return ClawContinuationExtractionArgumentsPresentationSummary(
            extractionGoal: arguments["extractionGoal"] ?? "",
            outputPath: arguments["outputPath"] ?? "",
            validationMessage: validationMessage,
            isValid: validationMessage == nil && ClawContinuationActionArguments.validate(
                kind: .extractData,
                arguments: arguments
            ).isEmpty,
            isEditable: isEditable,
            isVisible: isEditable
        )
    }

    private func continuationDraftPresentation(
        task: ClawMobileTask?,
        session: ClawGatewaySession?,
        agentTraceReview: ClawAgentTraceReviewSummary?
    ) -> ClawContinuationDraftPresentationSummary {
        if let draft = continuationDraft {
            let matchesCurrentScope: Bool
            if let childTaskID = draft.childTaskID {
                matchesCurrentScope = task?.id == childTaskID
            } else {
                matchesCurrentScope = task?.id == draft.sourceTaskID && session?.id == draft.sourceSessionID
            }
            guard matchesCurrentScope else {
                return .unavailable
            }
            let state: ClawContinuationDraftState = if let expiresAt = draft.receiptExpiresAt,
                                                       expiresAt <= Date.now,
                                                       draft.state != .sent,
                                                       draft.state != .blocked {
                .stale
            } else {
                draft.state
            }
            let action: (ClawContinuationDraftActionKind?, String?, Bool)
            switch state {
            case .readyForApproval:
                action = (.queue, "加入任务队列", true)
            case .queued:
                action = (.approve, "审批新任务", draft.childTaskID != nil)
            case .approvedFrozen:
                action = (.send, "发送新任务", draft.childTaskID != nil)
            case .readyForInput, .needsApproval, .stale, .sent, .blocked:
                action = (nil, nil, false)
            }
            let fileArguments = continuationFileArgumentsPresentation(draft: draft, state: state)
            let extractionArguments = continuationExtractionArgumentsPresentation(draft: draft, state: state)
            let status: String
            let guidance: String
            switch state {
            case .readyForInput:
                status = "结构化参数待补齐"
                guidance = "草稿不会发送；补齐并复核参数后才能加入任务队列。"
            case .readyForApproval:
                status = "可信凭据与参数已就绪"
                guidance = "加入队列后仍需单独审批和发送，不继承父任务授权。"
            case .needsApproval:
                status = "下一步需要审批"
                guidance = "v0.66 只保留 needsApproval 草稿，不允许 continuation dispatch。"
            case .stale:
                status = "续接凭据已失效"
                guidance = "父证据、profile 或 10 分钟凭据已变化，请重新运行可信父回合。"
            case .queued:
                status = "新任务等待审批"
                guidance = "审批只冻结当前 task 内容，不会自动发送。"
            case .approvedFrozen:
                status = "新任务已审批并冻结"
                guidance = "发送将使用该 task 的私有冻结 envelope，不读取全局展示内容。"
            case .sent:
                status = "续接任务已发送"
                guidance = "Gateway 将先执行选中动作，再运行新一轮 Agent Loop。"
            case .blocked:
                status = "续接发送失败"
                guidance = "本次发送尝试已消费 receipt；不会自动重连、重发或模拟执行，请重新运行可信父回合。"
            }
            return ClawContinuationDraftPresentationSummary(
                title: "可信多轮续接",
                status: status,
                guidance: guidance,
                icon: "arrow.triangle.branch",
                selectedActionTitle: draft.sourceSelectedActionKind.title,
                state: state,
                actionKind: action.0,
                actionTitle: action.1,
                sourceTaskID: draft.sourceTaskID,
                sourceSessionID: draft.sourceSessionID,
                draftID: draft.id,
                childTaskID: draft.childTaskID,
                canPerformAction: action.2,
                requiresHumanAction: state != .sent,
                hasMetadataGap: draft.validationIssues.contains(.invalidDecision),
                isVisible: true,
                fileArguments: fileArguments,
                extractionArguments: extractionArguments
            )
        }

        guard let task, let session, let review = agentTraceReview else {
            return .unavailable
        }
        let eligibility = review.continuationEligibility
        guard eligibility != .invalid else { return .unavailable }
        let kind: ClawMobileActionKind
        let hasReceipt: Bool
        switch eligibility {
        case .ready(let selected):
            kind = selected
            if let artifactID = review.latestArtifactID {
                let round = task.continuationLineage?.childRound ?? 0
                let digest = review.continuationDecisionDigest(
                    taskID: task.id,
                    sessionID: session.id,
                    artifactID: artifactID,
                    round: round
                )
                hasReceipt = matchingReceipt(
                    taskID: task.id,
                    sessionID: session.id,
                    artifactID: artifactID,
                    decisionDigest: digest,
                    round: round,
                    selectedKind: selected
                ) != nil
            } else {
                hasReceipt = false
            }
        case .needsApproval(let selected):
            kind = selected
            hasReceipt = true
        case .invalid:
            return .unavailable
        }
        return ClawContinuationDraftPresentationSummary(
            title: "可信多轮续接",
            status: hasReceipt ? "可生成下一步草稿" : "等待 Gateway 续接凭据",
            guidance: hasReceipt
                ? "只生成独立草稿，不改变当前 Mission scope，也不会自动审批或发送。"
                : "只有短时、单次 Gateway receipt 到达后才能生成可派发草稿。",
            icon: "arrow.triangle.branch",
            selectedActionTitle: kind.title,
            state: nil,
            actionKind: hasReceipt ? .prepare : nil,
            actionTitle: hasReceipt ? "生成下一步草稿" : nil,
            sourceTaskID: task.id,
            sourceSessionID: session.id,
            draftID: nil,
            childTaskID: nil,
            canPerformAction: hasReceipt,
            requiresHumanAction: true,
            hasMetadataGap: false,
            isVisible: true
        )
    }

    func retryLatestGatewayFailures() {
        guard clawGatewaySessions.isEmpty == false else {
            return
        }
        guard canRetryLatestGatewayFailures else {
            lastGatewayEvent = "真实 Gateway 会话不能由模拟器重试；请重新审批并发送新任务。"
            return
        }
        clawGatewaySessions[0] = ClawGatewaySimulator.retryFailures(in: clawGatewaySessions[0])
        lastGatewayEvent = ClawGatewaySimulator.eventSummary(for: clawGatewaySessions[0])
        persistMissionRunCheckpointIfNeeded()
    }

    @discardableResult
    func prepareExplicitResumeIntent(
        for renderedSummary: ClawGatewayResumeIntentPresentationSummary
    ) -> Bool {
        let currentSummary = gatewayResumeIntentPresentationSummary
        guard renderedSummary == currentSummary,
              renderedSummary.state == .reviewBeforeResume,
              renderedSummary.canPrepare,
              let context = explicitResumeContext() else {
            return false
        }

        explicitResumeIntent = ExplicitResumeIntent(
            taskID: context.taskID,
            sessionID: context.sessionID,
            requestID: context.requestID,
            profileDigest: context.profileDigest,
            sessionUpdatedAt: context.sessionUpdatedAt,
            continuationFingerprint: context.continuationFingerprint,
            createdAt: Date()
        )
        return true
    }

    private func makeGatewayPairingDiagnosticsSummary() -> ClawGatewayPairingDiagnosticsSummary {
        let resolution = missionRunResolution
        guard let task = resolution.task else {
            return .unavailable
        }

        let profileEndpoint = clawGatewayProfile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeEndpoint = ClawGatewayLiveRequest.safeEndpointDisplay(profileEndpoint)
        let profileTokenFingerprint = clawGatewayProfile.tokenFingerprint == "unset"
            ? "unset"
            : clawGatewayProfile.tokenFingerprint
        let tokenConfigured = profileTokenFingerprint != "unset" && gatewayConfigurationIsReady
        let isWebSocket = ClawGatewayConfiguration.validatedEndpoint(profileEndpoint) != nil
        let health = gatewayLiveHealthSummary
        let request = lastGatewayLiveRequest
        let requestMatchesTask = request?.taskID == task.id
        let requestMatchesSession = request?.sessionID == nil || request?.sessionID == resolution.session?.id
        let requestMatchesProfile = request == nil || (
            request?.endpoint == profileEndpoint &&
                request?.tokenFingerprint == clawGatewayProfile.tokenFingerprint
        )
        let connectionMatchesSession = gatewayConnectionSessionID == nil ||
            gatewayConnectionSessionID == resolution.session?.id
        let presentationMatchesRevision = resolution.session.map {
            liveGatewaySessionGenerations[$0.id] == nil ||
                liveGatewaySessionGenerations[$0.id] == liveGatewayPresentationGeneration
        } ?? true
        let isCurrentScope = requestMatchesTask && requestMatchesSession &&
            requestMatchesProfile && connectionMatchesSession && presentationMatchesRevision
        let hasStaleRequest = request != nil && isCurrentScope == false
        let hasStaleConnection = gatewayConnectionSessionID != nil &&
            gatewayConnectionSessionID != resolution.session?.id
        let hasStaleScope = hasStaleRequest || hasStaleConnection
        let hasSessionScope = resolution.session?.taskID == task.id
        let hasLiveGatewayAck = health.hasGatewayAck &&
            resolution.liveRequest != nil &&
            resolution.connectionState != .simulated &&
            resolution.connectionState != .fallbackSimulated &&
            isCurrentScope &&
            hasSessionScope
        let configuredCanAttemptLive = profileEndpoint.isEmpty == false &&
            isWebSocket &&
            tokenConfigured

        let state: ClawGatewayPairingDiagnosticsState
        let status: String
        let guidance: String
        if profileEndpoint.isEmpty {
            state = .endpointNotConfigured
            status = "未配置桌面 Gateway endpoint。"
            guidance = "先配置 ws:// 或 wss:// endpoint；本地 token 指纹不能单独证明已配对。"
        } else if isWebSocket == false {
            state = .endpointInvalid
            status = "Gateway endpoint 不是 ws:// 或 wss://。"
            guidance = "当前只允许 WebSocket endpoint；不会因为地址存在就尝试恢复。"
        } else if tokenConfigured == false {
            state = .tokenMissing
            status = gatewayHasUnappliedChanges ? "连接草稿尚未保存，不能发起真实请求。" : "endpoint 已配置，但缺少合法运行时 token。"
            guidance = "请先保存或还原连接草稿；完整已应用配置与凭据不匹配时不能发送或恢复。"
        } else if hasStaleScope {
            state = requestMatchesTask ? .stale : .mismatched
            status = requestMatchesTask ? "旧 live request 与当前配置或 session 不一致。" : "live request 属于其他 task。"
            guidance = "当前 Mission 不继承旧 Gateway 健康；请重新准备当前任务。"
        } else if health.hasFallback || resolution.connectionState == .fallbackSimulated {
            state = .fallbackSimulated
            status = "Live Gateway 未确认，当前结果来自模拟回退。"
            guidance = "模拟结果不能作为配对或恢复证明；需要用户重新复核当前任务。"
        } else if health.hasError || resolution.connectionState == .failed {
            state = .failed
            status = "当前 task/session 的 Live Gateway 需要复核。"
            guidance = "可以先记录显式恢复意图，但不会自动重试、发送或刷新 receipt。"
        } else if health.isCompleted || resolution.connectionState == .completed {
            state = .completed
            status = "当前 task/session 已完成。"
            guidance = "完成状态只支持查看证据；不会把已完成任务静默恢复。"
        } else if hasLiveGatewayAck {
            state = .confirmed
            status = "已收到匹配当前 task/session 的 Gateway 连接事件。"
            guidance = "这是当前 live session 的确认信号，不代表后台保活或自动恢复授权。"
        } else if configuredCanAttemptLive {
            state = .configuredUnconfirmed
            status = "本地配置允许尝试 live，但尚无当前 Gateway 确认。"
            guidance = "可尝试 live 与已真实确认是两个状态；不会以 token 指纹冒充配对。"
        } else {
            state = .unavailable
            status = "当前 Gateway 尚未具备可尝试条件。"
            guidance = "请先完成 endpoint、运行时 token 和当前 task/session 的安全 preflight。"
        }

        return ClawGatewayPairingDiagnosticsSummary(
            state: state,
            title: state.title,
            status: status,
            guidance: guidance,
            icon: state.icon,
            endpoint: safeEndpoint,
            tokenFingerprint: profileTokenFingerprint,
            canAttemptLive: configuredCanAttemptLive,
            hasGatewayAck: hasLiveGatewayAck,
            isCurrentScope: isCurrentScope,
            isStale: state == .stale || state == .mismatched,
            eventCount: resolution.events.count,
            retryableCount: resolution.session?.retryableCount ?? 0,
            requiresHumanAction: state != .confirmed,
            isVisible: true
        )
    }

    private func makeGatewayResumeIntentPresentationSummary() -> ClawGatewayResumeIntentPresentationSummary {
        let pairing = gatewayPairingDiagnosticsSummary
        guard let context = explicitResumeContext() else {
            guard pairing.isVisible else {
                return .unavailable
            }
            let state: ClawGatewayResumeIntentState = pairing.isStale ? .stale : .blocked
            return ClawGatewayResumeIntentPresentationSummary(
                state: state,
                title: state.title,
                status: pairing.isStale ? "当前恢复 scope 已失效。" : "当前 task/session 没有可安全恢复的 live 失败。",
                guidance: pairing.isStale
                    ? "任务、会话或 Gateway 配置已变化；旧恢复意图不能继续使用。"
                    : "恢复意图不是重试按钮；需要当前 live failure、完整 scope 和既有审批闸门。",
                icon: state.icon,
                actionTitle: nil,
                canPrepare: false,
                requiresHumanAction: true,
                isVisible: true,
                bindingDigest: nil
            )
        }

        if let intent = explicitResumeIntent {
            let matches = intent.taskID == context.taskID &&
                intent.sessionID == context.sessionID &&
                intent.requestID == context.requestID &&
                intent.profileDigest == context.profileDigest &&
                intent.sessionUpdatedAt == context.sessionUpdatedAt &&
                intent.continuationFingerprint == context.continuationFingerprint
            let isFresh = Date().timeIntervalSince(intent.createdAt) <= 300
            if matches && isFresh {
                return ClawGatewayResumeIntentPresentationSummary(
                    state: .readyForExplicitResume,
                    title: ClawGatewayResumeIntentState.readyForExplicitResume.title,
                    status: "已记录当前 task/session 的恢复意图。",
                    guidance: "这只是内存中的人工意图；仍需用户按既有审批和 live send 闸门继续，不会自动发送。",
                    icon: ClawGatewayResumeIntentState.readyForExplicitResume.icon,
                    actionTitle: nil,
                    canPrepare: false,
                    requiresHumanAction: true,
                    isVisible: true,
                    bindingDigest: context.bindingDigest
                )
            }

            return ClawGatewayResumeIntentPresentationSummary(
                state: .stale,
                title: ClawGatewayResumeIntentState.stale.title,
                status: "旧恢复意图与当前 task/session 或 Gateway 配置不一致。",
                guidance: "旧意图不会触发网络或重试；请重新复核当前 Mission。",
                icon: ClawGatewayResumeIntentState.stale.icon,
                actionTitle: nil,
                canPrepare: false,
                requiresHumanAction: true,
                isVisible: true,
                bindingDigest: context.bindingDigest
            )
        }

        return ClawGatewayResumeIntentPresentationSummary(
            state: .reviewBeforeResume,
            title: ClawGatewayResumeIntentState.reviewBeforeResume.title,
            status: "当前 live 失败或可重试结果需要人工确认。",
            guidance: "点击只记录当前 scope 的恢复意图，不会自动重试、发送、审批、消费或刷新 receipt。",
            icon: ClawGatewayResumeIntentState.reviewBeforeResume.icon,
            actionTitle: "记录恢复意图",
            canPrepare: true,
            requiresHumanAction: true,
            isVisible: true,
            bindingDigest: context.bindingDigest
        )
    }

    private func explicitResumeContext() -> ExplicitResumeContext? {
        let resolution = missionRunResolution
        guard let task = resolution.task,
              let session = resolution.session,
              session.taskID == task.id,
              let request = resolution.liveRequest,
              request.taskID == task.id,
              request.sessionID == session.id,
              request.endpoint == clawGatewayProfile.endpoint,
              request.tokenFingerprint == clawGatewayProfile.tokenFingerprint,
              task.continuationLineage == nil,
              task.status == .sent,
              session.status == .needsAttention,
              resolution.connectionState == .failed || gatewayLiveHealthSummary.hasError,
              gatewayLiveHealthSummary.hasFallback == false,
              session.retryableCount > 0 || gatewayLiveHealthSummary.hasError else {
            return nil
        }

        let profileDigest = liveGatewayProfileDigest()
        let continuationFingerprint = continuationAuthorizationFingerprint()
        let bindingDigest = ClawContinuationContract.sha256([
            task.id.uuidString,
            session.id.uuidString,
            request.id.uuidString,
            profileDigest,
            String(session.updatedAt.timeIntervalSinceReferenceDate),
            continuationFingerprint,
            resolution.connectionState.rawValue
        ].joined(separator: "|"))
        return ExplicitResumeContext(
            taskID: task.id,
            sessionID: session.id,
            requestID: request.id,
            profileDigest: profileDigest,
            sessionUpdatedAt: session.updatedAt,
            continuationFingerprint: continuationFingerprint,
            bindingDigest: bindingDigest
        )
    }

    private func liveGatewayProfileDigest() -> String {
        ClawContinuationContract.sha256([
            clawGatewayProfile.endpoint,
            ClawContinuationContract.sha256(gatewayURL),
            clawGatewayProfile.tokenFingerprint,
            ClawMobileBridge.tokenFingerprint(for: gatewayToken),
            clawGatewayProfile.deviceName,
            clawGatewayProfile.securityMode.rawValue,
            clawGatewayProfile.allowedActionKinds.map(\.rawValue).joined(separator: ","),
            String(clawGatewayProfile.requiresApprovalForSensitiveData),
            String(clawGatewayProfile.auditEnabled)
        ].joined(separator: "|"))
    }

    private func continuationAuthorizationFingerprint() -> String {
        var parts = ["draft=none", "lineage=none"]
        if let draft = continuationDraft {
            let receiptHandleDigest = draft.receiptHandle.map { ClawContinuationContract.sha256($0) } ?? "none"
            let receiptPresent = draft.receiptHandle.map { continuationReceipts[$0] != nil } ?? false
            parts = [
                "draft",
                draft.id.uuidString,
                draft.sourceTaskID.uuidString,
                draft.sourceSessionID.uuidString,
                draft.sourceAgentTraceArtifactID.uuidString,
                ClawContinuationContract.sha256(draft.sourceDecisionDigest),
                ClawContinuationContract.sha256(draft.sourceDecisionPolicy),
                ClawContinuationContract.sha256(draft.sourceDecisionReason),
                draft.sourceSelectedActionKind.rawValue,
                String(draft.sourceSelectedActionRequiresApproval),
                String(draft.sourceRound),
                ClawContinuationContract.sha256(continuationActionBindingDigest(draft.proposedAction)),
                ClawContinuationContract.sha256(continuationActionBindingDigest(draft.proposedLoopAction)),
                draft.state.rawValue,
                draft.childTaskID?.uuidString ?? "none",
                receiptHandleDigest,
                String(draft.receiptExpiresAt?.timeIntervalSinceReferenceDate ?? 0),
                String(receiptPresent),
                draft.validationIssues.map(\.rawValue).sorted().joined(separator: ",")
            ]
        }
        if let lineage = missionRunResolution.task?.continuationLineage {
            parts += [
                "lineage",
                lineage.contract,
                lineage.parentTaskID.uuidString,
                lineage.parentSessionID.uuidString,
                lineage.parentAgentTraceArtifactID.uuidString,
                ClawContinuationContract.sha256(lineage.parentDecisionDigest),
                String(lineage.parentRound),
                String(lineage.childRound),
                lineage.selectedActionKind.rawValue,
                ClawContinuationContract.sha256(lineage.decisionPolicy),
                ClawContinuationContract.sha256(lineage.decisionReason),
                ClawContinuationContract.sha256(lineage.receipt)
            ]
        }
        return ClawContinuationContract.sha256(parts.joined(separator: "|"))
    }

    private func continuationActionBindingDigest(_ action: ClawMobileAction) -> String {
        let argumentDigest = action.toolArguments.keys.sorted().map { key in
            "\(ClawContinuationContract.sha256(key))=\(ClawContinuationContract.sha256(action.toolArguments[key] ?? ""))"
        }.joined(separator: ",")
        return [
            action.id.uuidString,
            action.kind.rawValue,
            ClawContinuationContract.sha256(action.title),
            ClawContinuationContract.sha256(action.target),
            ClawContinuationContract.sha256(action.instruction),
            action.approval.rawValue,
            action.sourceSurface.rawValue,
            String(action.handlesSensitiveData),
            ClawContinuationContract.sha256(action.inputPreview),
            argumentDigest
        ].joined(separator: "|")
    }

    private func updateAutonomousLoopAfterTaskQueued(dispatchWhenReady: Bool = true) {
        guard let task = clawMobileTasks.first else {
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "任务生成失败，没有可发送的 Claw 电脑任务。",
                lastDecision: "规划器没有产出任务。",
                requiresUserApproval: false,
                appendCheckpoint: "loop.queue failed"
            )
            return
        }

        switch task.status {
        case .blocked:
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "任务包含平台或策略阻断动作，不能进入自动发送。",
                lastDecision: "阻断动作 \(task.blockedCount) 个；请修改任务或网关白名单。",
                requiresUserApproval: false,
                taskID: task.id,
                sessionID: nil,
                clearReferences: true,
                appendCheckpoint: "loop.blocked task=\(task.id.uuidString)"
            )
        case .waitingForApproval:
            setAutonomousLoop(
                phase: .waitingForUserApproval,
                statusLine: "计划已生成，需要用户审批后才会发送到桌面网关。",
                lastDecision: "检测到 \(task.approvalCount) 个审批点和风险分 \(task.riskScore)。",
                requiresUserApproval: true,
                taskID: task.id,
                sessionID: nil,
                clearReferences: true,
                appendCheckpoint: "loop.waiting_approval approvals=\(task.approvalCount) risk=\(task.riskScore)"
            )
        case .queued, .readyToSend, .sent:
            if dispatchWhenReady { dispatchAutonomousLoopTask(task) }
        }
    }

    private func dispatchAutonomousLoopTask(_ task: ClawMobileTask) {
        guard prepareAutonomousLoopDispatch(task, mode: gatewayDispatchMode) else { return }
        sendTask(id: task.id)
        updateAutonomousLoopFromLatestGatewaySession()
    }

    private func dispatchAutonomousLoopTaskOverLiveGateway<T: ClawGatewayTransport>(
        _ task: ClawMobileTask, transport: T
    ) async {
        guard prepareAutonomousLoopDispatch(task, mode: .liveGateway) else { return }
        await sendTaskOverLiveGateway(id: task.id, transport: transport)
        guard autonomousLoop.taskID == task.id, clawMobileTasks.first?.id == task.id,
              let session = clawGatewaySessions.first, session.taskID == task.id,
              ownsLiveGatewayPresentation(taskID: task.id, sessionID: session.id) else { return }
        updateAutonomousLoopFromLatestGatewaySession()
    }

    private func prepareAutonomousLoopDispatch(_ task: ClawMobileTask, mode: ClawGatewayDispatchMode) -> Bool {
        if mode == .liveGateway, task.continuationLineage == nil,
           let issue = ordinaryLiveDispatchIssue(task) {
            lastGatewayEvent = issue
            setAutonomousLoop(
                phase: .waitingForUserApproval,
                statusLine: issue,
                lastDecision: "未创建会话，请填写最终参数并重新审批。",
                requiresUserApproval: true,
                appendCheckpoint: "loop.dispatch arguments_or_approval_required"
            )
            return false
        }
        setAutonomousLoop(
            phase: .dispatching,
            runMode: mode,
            statusLine: "正在把 Claw 电脑任务发送到 \(mode.title)。",
            lastDecision: "发送 \(task.actions.count) 个动作；风险分 \(task.riskScore)。",
            requiresUserApproval: false,
            taskID: task.id,
            appendCheckpoint: "loop.dispatch mode=\(mode.rawValue) actions=\(task.actions.count)"
        )
        return true
    }

    private func updateAutonomousLoopFromLatestGatewaySession() {
        guard let session = clawGatewaySessions.first else {
            setAutonomousLoop(
                phase: .observingGateway,
                statusLine: "任务已发送，正在等待 Gateway 会话事件。",
                lastDecision: "尚未收到 Gateway session。",
                requiresUserApproval: false,
                appendCheckpoint: "loop.waiting_session"
            )
            return
        }

        switch session.status {
        case .completed:
            setAutonomousLoop(
                phase: .completed,
                statusLine: "Gateway 会话已完成，结果和 artifact 已汇总。",
                lastDecision: "成功 \(session.succeededCount) 个动作，artifact \(session.artifactCount) 个。",
                requiresUserApproval: false,
                taskID: session.taskID,
                sessionID: session.id,
                appendCheckpoint: "loop.completed succeeded=\(session.succeededCount) artifacts=\(session.artifactCount)"
            )
        case .needsAttention:
            let liveUnconfirmed = liveGatewaySessionGenerations[session.id] != nil
            let notSent = liveUnconfirmed && lastGatewayLiveRequest?.sessionID == session.id &&
                lastGatewayLiveRequest?.canAttemptLive == false
            setAutonomousLoop(
                phase: .needsAttention,
                statusLine: notSent ? "Live Gateway 未发送，先修正连接配置。" :
                    (liveUnconfirmed ? "Live Gateway 结果需复核；保留已收到的真实证据，不会模拟执行或自动重发。" : "Gateway 返回失败或待确认结果，需要复核后再继续。"),
                lastDecision: liveUnconfirmed ? "结束本地等待不代表撤销远端执行；请核对 Gateway 与已有证据。" : "失败 \(session.failedCount) 个，可重试 \(session.retryableCount) 个。",
                requiresUserApproval: true,
                taskID: session.taskID,
                sessionID: session.id,
                appendCheckpoint: "loop.needs_attention failed=\(session.failedCount) retryable=\(session.retryableCount)"
            )
        case .blocked:
            setAutonomousLoop(
                phase: .blocked,
                statusLine: "Gateway 会话被策略阻断。",
                lastDecision: "结果中包含跳过或阻断动作，循环停止。",
                requiresUserApproval: false,
                taskID: session.taskID,
                sessionID: session.id,
                appendCheckpoint: "loop.gateway_blocked"
            )
        case .prepared, .running:
            setAutonomousLoop(
                phase: .observingGateway,
                statusLine: "Gateway 会话运行中，正在等待下一批事件。",
                lastDecision: "当前状态：\(session.status.title)。",
                requiresUserApproval: false,
                taskID: session.taskID,
                sessionID: session.id,
                appendCheckpoint: "loop.observing status=\(session.status.rawValue)"
            )
        }
    }

    private func setAutonomousLoop(
        phase: ClawAutonomousLoopPhase,
        runMode: ClawGatewayDispatchMode? = nil,
        iteration: Int? = nil,
        maxIterations: Int? = nil,
        command: String? = nil,
        statusLine: String,
        lastDecision: String,
        requiresUserApproval: Bool,
        taskID: UUID? = nil,
        sessionID: UUID? = nil,
        clearReferences: Bool = false,
        appendCheckpoint: String
    ) {
        var checkpoints = autonomousLoop.checkpoints
        checkpoints.append(appendCheckpoint)
        if checkpoints.count > 8 {
            checkpoints = Array(checkpoints.suffix(8))
        }
        autonomousLoop = ClawAutonomousLoopState(
            id: autonomousLoop.id,
            phase: phase,
            runMode: runMode ?? autonomousLoop.runMode,
            iteration: iteration ?? autonomousLoop.iteration,
            maxIterations: maxIterations ?? autonomousLoop.maxIterations,
            command: command ?? autonomousLoop.command,
            statusLine: statusLine,
            lastDecision: lastDecision,
            requiresUserApproval: requiresUserApproval,
            taskID: clearReferences ? taskID : (taskID ?? autonomousLoop.taskID),
            sessionID: clearReferences ? sessionID : (sessionID ?? autonomousLoop.sessionID),
            checkpoints: checkpoints
        )
        phoneAgentExecutionLog = """
        autonomousLoop: \(autonomousLoop.phase.title)
        command: \(autonomousLoop.command)
        iteration: \(autonomousLoop.iteration)/\(autonomousLoop.maxIterations)
        decision: \(autonomousLoop.lastDecision)
        approvalRequired: \(autonomousLoop.requiresUserApproval)
        gateway: \(gatewayConnectionText)
        """
        persistMissionRunCheckpointIfNeeded()
    }

    private func applyValidation(_ result: ArtifactValidationResult) {
        validation = result
        switch result.availability {
        case .missing:
            model.installState = .placeholder
            model.summary = "本地 Agent 权重暂未导入；当前启用 UI、规划器、网关 payload 和模拟电脑操作推理。"
        case .staged:
            model.installState = .staged
            model.summary = "Agent artifact 已放入本地目录，但没有通过 SHA-256 校验，真实推理仍关闭。"
        case .verified:
            model.installState = .verified
            model.summary = "Agent artifact 已通过本地校验，可替换 runtime 接入真实端侧规划。"
        }
    }
}

enum PhoneAgentPlanner {
    static func makePlan(
        command: String,
        capabilities: [PhoneAgentCapability]
    ) -> PhoneAgentPlan {
        let cleanCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = cleanCommand.lowercased()
        let request = cleanCommand.isEmpty ? "接管电脑，完成资料收集、整理和交付" : cleanCommand
        var steps: [PhoneAgentStep] = [
            PhoneAgentStep(
                title: "规则解析任务目标",
                instruction: "把自然语言拆成目标、应用、输入、输出、风险等级和需要审批的动作。",
                target: "Claw Controller",
                surface: .clawRuntime,
                runMode: .automaticInsideApp,
                requiresUserConfirmation: false,
                isAllowedOnIOS: true,
                rationale: "手机端只做任务理解和审批准备，不直接越权控制系统。"
            )
        ]
        var notes: [String] = []
        let needsDesktopObservation = containsAny(
            normalized,
            [
                "接管", "电脑", "桌面", "屏幕", "观察", "看一下", "截图", "识别", "当前窗口", "定位按钮",
                "浏览器", "网页", "网站", "搜索", "文件", "文件夹", "终端", "shell", "命令", "脚本",
                "代码", "运行", "测试", "app", "软件", "窗口", "点击", "输入", "粘贴", "复制",
                "slack", "微信", "钉钉", "飞书", "notion", "excel",
                "browser", "search", "file", "folder", "terminal", "desktop", "screen", "observe", "window", "extract", "report", "test"
            ]
        )

        if needsDesktopObservation {
            steps.append(
                PhoneAgentStep(
                    title: "观察桌面状态",
                    instruction: "请求网关返回当前屏幕、窗口标题、可访问性树和候选控件。",
                    target: "Desktop Screen",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "真实电脑接管需要桌面端采集屏幕和控件信息，iOS 沙盒无法读取电脑屏幕。"
                )
            )
        }

        if containsAny(normalized, ["浏览器", "网页", "网站", "搜索", "google", "safari", "chrome", "打开链接", "竞品", "资料", "browser", "search", "website"]) {
            steps.append(
                PhoneAgentStep(
                    title: "控制桌面浏览器",
                    instruction: "让网关打开浏览器、访问页面、搜索信息、点击链接并提取结果。",
                    target: "Desktop Browser",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "浏览器点击、页面读取和多标签操作应在桌面网关执行，并记录截图和 URL。"
                )
            )
        }

        if containsAny(normalized, ["文件", "文件夹", "下载", "上传", "整理", "导出", "pdf", "csv", "表格", "excel", "numbers", "file", "folder"]) {
            steps.append(
                PhoneAgentStep(
                    title: "管理桌面文件",
                    instruction: "让网关在授权目录内查找、创建、重命名、导出或上传文件。",
                    target: "Desktop Filesystem",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "文件系统写入影响范围大，必须限定工作目录并保留审计。"
                )
            )
        }

        if containsAny(normalized, ["终端", "shell", "命令", "脚本", "代码", "运行", "python", "node", "git", "安装", "构建", "测试", "terminal", "test"]) {
            steps.append(
                PhoneAgentStep(
                    title: "执行受控 Shell",
                    instruction: "把命令拆成可审查步骤，在网关白名单目录和命令策略内运行。",
                    target: "Desktop Shell",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "Shell 具备高权限，默认需要用户确认、命令白名单和输出回传。"
                )
            )
        }

        if containsAny(normalized, ["app", "软件", "桌面", "窗口", "点击", "输入", "粘贴", "复制", "slack", "微信", "钉钉", "飞书", "notion", "excel", "desktop", "window"]) {
            steps.append(
                PhoneAgentStep(
                    title: "操作桌面应用",
                    instruction: "让网关基于屏幕/可访问性定位控件，点击、输入、复制粘贴并回传结果。",
                    target: "Desktop Apps",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "这类动作正是 OpenClaw 式电脑接管能力，需要运行在用户授权的电脑端。"
                )
            )
        }

        if containsAny(normalized, ["整理", "提取", "抽取", "表格", "csv", "数据", "价格", "功能", "结果", "总结", "清单", "报告", "导出", "extract", "data", "summary", "report"]) {
            steps.append(
                PhoneAgentStep(
                    title: "提取结构化结果",
                    instruction: "让网关从浏览器页面、文件、命令输出或桌面窗口中提取结构化结果，并校验字段完整性。",
                    target: "Desktop Data",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "OpenClaw 式电脑智能体需要把观察到的屏幕/网页/文件结果转成可审查数据，而不是只返回自然语言描述。"
                )
            )
        }

        if steps.contains(where: { $0.surface == .clawGateway && $0.runMode == .gatewayOnly }) {
            steps.append(
                PhoneAgentStep(
                    title: "运行电脑智能体循环",
                    instruction: "让网关基于屏幕、浏览器、文件、命令输出和桌面 App artifact 执行观察、决策、受限动作建议和验证闭环；每轮都写入可审查轨迹。",
                    target: "Desktop Agent Loop",
                    surface: .clawGateway,
                    runMode: .gatewayOnly,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: false,
                    rationale: "OpenClaw 式能力不是单次打开 App，而是能在用户策略内反复观察状态、选择下一步、停在危险动作前并保留完整 trace。"
                )
            )
        }

        if containsAny(normalized, ["发消息", "发短信", "发送", "发给", "发到", "转发", "回复", "通知", "频道", "slack", "discord", "telegram", "signal", "微信", "钉钉", "飞书", "im"]) {
            steps.append(
                PhoneAgentStep(
                    title: "确认收件人或频道",
                    instruction: "从授权通讯录、用户输入或桌面网关上下文中确认收件人，避免 LLM 猜测目标。",
                    target: "Contacts",
                    surface: .systemFramework,
                    runMode: .automaticWithPermission,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "通讯录只能读取用户授权的数据；第三方 IM 好友列表需要由网关或目标 API 提供。"
                )
            )
            steps.append(
                PhoneAgentStep(
                    title: "生成消息草稿",
                    instruction: "生成可发送文本，标出收件人、频道、附件和需要用户确认的最终发送动作。",
                    target: "Messages / Mail / IM",
                    surface: .composeController,
                    runMode: .needsUserConfirmation,
                    requiresUserConfirmation: true,
                    isAllowedOnIOS: true,
                    rationale: "普通 App 可调起短信或邮件撰写界面，但最终发送动作由用户确认。"
                )
            )

            if containsAny(normalized, ["微信", "钉钉", "企业微信", "飞书"]) {
                steps.append(
                    PhoneAgentStep(
                        title: "交给 Claw 网关执行第三方 App 流程",
                        instruction: "把收件人、消息草稿、目标 App 和确认要求发给用户授权的桌面/自托管网关。",
                        target: "Claw Desktop Gateway",
                        surface: .clawGateway,
                        runMode: .gatewayOnly,
                        requiresUserConfirmation: true,
                        isAllowedOnIOS: false,
                        rationale: "iOS 普通 App 不能静默控制微信、钉钉等第三方 App 的 UI。"
                    )
                )
            }

            if containsAny(normalized, ["自动发送", "直接发送", "不要确认"]) {
                notes.append("短信、iMessage、邮件和多数第三方 IM 的最终发送不能由普通 App 静默完成，需要用户确认或目标 App 提供专用 Intent。")
            }
        }

        if containsAny(normalized, ["收消息", "读消息", "读取短信", "查看微信", "监听消息", "自动回复"]) {
            steps.append(
                PhoneAgentStep(
                    title: "读取其他 App 消息",
                    instruction: "尝试读取短信、iMessage、微信或其他 App 的收件箱。",
                    target: "Messages / Third-party inbox",
                    surface: .unavailable,
                    runMode: .blockedByIOS,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: false,
                    rationale: "普通 App 无法读取系统 Messages 或第三方 App 的私有消息数据库。"
                )
            )
            notes.append("如果要自动处理收件箱，只能处理本 App 自己拥有的数据，或让目标服务提供 API、App Intent、Share Extension、Webhook，或交给用户授权的桌面 Claw Gateway。")
        }

        if containsAny(normalized, ["语音", "口述", "siri", "说话", "听我"]) {
            steps.append(
                PhoneAgentStep(
                    title: "采集语音指令",
                    instruction: "请求麦克风和语音识别权限，把口述内容转成 Claw 电脑接管指令。",
                    target: "Speech / AVAudioSession",
                    surface: .siriKit,
                    runMode: .automaticWithPermission,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "第三方 App 可以做自己的语音入口，但不能接管系统 Siri 的全局唤醒和私有权限。"
                )
            )
        }

        if containsAny(normalized, ["日程", "提醒", "明天", "今天", "会议", "待办", "跟进"]) {
            steps.append(
                PhoneAgentStep(
                    title: "创建跟进提醒",
                    instruction: "把任务转换成提醒事项或日历事件，必要时提醒用户回到桌面继续审批。",
                    target: "Calendar / Reminders",
                    surface: .systemFramework,
                    runMode: .automaticWithPermission,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "EventKit 可在授权后读写日历和提醒事项。"
                )
            )
        }

        if containsAny(normalized, ["打开", "搜索", "网页", "浏览器", "链接"]) {
            steps.append(
                PhoneAgentStep(
                    title: "打开移动端链接",
                    instruction: "生成 Universal Link 或 URL Scheme，跳转到目标 App 或网页。",
                    target: "Safari / Web App",
                    surface: .universalLink,
                    runMode: .automaticWithPermission,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "UIApplication.open 可以打开公开 URL；目标 App 是否接收取决于它公开的入口。"
                )
            )
        }

        if containsAny(normalized, ["后台", "自动工作", "定时", "每天"]) {
            steps.append(
                PhoneAgentStep(
                    title: "安排后台刷新",
                    instruction: "注册轻量后台任务，在系统允许的时间检查网关结果、刷新任务状态和提醒。",
                    target: "BGTaskScheduler",
                    surface: .backgroundTask,
                    runMode: .automaticWithPermission,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "BackgroundTasks 由系统调度，不保证精确定时或长期常驻。"
                )
            )
        }

        if steps.count == 1 {
            steps.append(
                PhoneAgentStep(
                    title: "形成电脑接管计划",
                    instruction: "生成可交给桌面网关的分步计划、输入输出约束、回滚点和审批点。",
                    target: "Claw Controller",
                    surface: .clawRuntime,
                    runMode: .automaticInsideApp,
                    requiresUserConfirmation: false,
                    isAllowedOnIOS: true,
                    rationale: "未识别出具体应用时，先把任务规划成可审查的电脑操作清单。"
                )
            )
        }

        steps.append(
            PhoneAgentStep(
                title: "生成审计记录",
                instruction: "记录模型输入、计划步骤、确认点、网关动作、输出摘要和失败原因。",
                target: "Claw Audit",
                surface: .clawRuntime,
                runMode: .automaticInsideApp,
                requiresUserConfirmation: false,
                isAllowedOnIOS: true,
                rationale: "电脑接管动作高权限，必须可追溯、可回放、可撤销。"
            )
        )

        let executable = steps.filter { $0.isAllowedOnIOS && $0.runMode.isExecutableOnDevice }.count
        let gated = steps.filter(\.requiresUserConfirmation).count
        let blocked = steps.filter { $0.isAllowedOnIOS == false }.count + notes.count
        let summary = "已把指令拆成 \(steps.count) 步：\(executable) 步可由手机端处理，\(gated) 步需要用户确认，\(blocked) 项需要桌面 Claw Gateway 或受 iOS 权限限制。"

        return PhoneAgentPlan(
            command: request,
            summary: summary,
            steps: steps,
            blockedNotes: notes
        )
    }

    private static func containsAny(_ text: String, _ keywords: [String]) -> Bool {
        keywords.contains { text.contains($0.lowercased()) }
    }
}

enum ClawContinuationActionArguments {
    static let extractDataSourcePriority = "browserTrace,accessibilityTree,commandOutput,fileDiff,screenObservation"
    static let extractDataSchema = "title:string,source:string,summary:string,confidence:number"
    private static let extractDataKeys: Set<String> = [
        "extractionGoal",
        "outputPath",
        "schema",
        "sourcePriority",
        "validateCompleteness"
    ]

    struct Proposal {
        var action: ClawMobileAction
        var issues: [ClawContinuationValidationIssue]
    }

    static func makeAction(
        kind: ClawMobileActionKind,
        objective: String,
        sourceTask: ClawMobileTask
    ) -> Proposal {
        let sourceArguments = sourceTask.actions.first { $0.kind == kind }?.toolArguments ?? [:]
        let cleanObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: [String: String]
        switch kind {
        case .observeScreen:
            arguments = [
                "observationGoal": cleanObjective,
                "includeScreenshot": "true",
                "includeAccessibilityTree": "true",
                "includeWindowTitles": "true",
                "maxCandidateControls": "20",
                "redaction": "maskSensitiveText"
            ]
        case .controlBrowser:
            arguments = [
                "browserGoal": cleanObjective,
                "browserApp": sourceArguments["browserApp"] ?? "Safari",
                "openInBrowser": "true",
                "searchQuery": sourceArguments["searchQuery"] ?? cleanObjective,
                "searchURLTemplate": "https://www.google.com/search?q={query}",
                "captureTrace": "true"
            ]
        case .manageFiles:
            let sourceText = sourceArguments["writeText"] ?? ""
            arguments = [
                "operation": "writeText",
                "workspaceOnly": "true",
                "writePath": sourceArguments["writePath"] ?? "claw-output/continuation.txt",
                "writeText": sourceText.contains("placeholder") ? "" : sourceText
            ]
        case .extractData:
            arguments = makeExtractDataArguments(
                extractionGoal: cleanObjective,
                outputPath: "claw-output/continuation-extracted-data.json"
            )
        case .operateDesktopApp:
            arguments = [
                "targetApp": sourceArguments["targetApp"] ?? "",
                "automationMode": "accessibility",
                "inputMode": "typeOrPaste",
                "draftText": sourceArguments["draftText"] ?? "",
                "keySequence": sourceArguments["keySequence"] ?? "command+k",
                "finalSubmitRequiresApproval": "true",
                "captureBeforeAfter": "true"
            ]
        case .composeMessage:
            arguments = [
                "recipientOrChannel": "",
                "deliverySurface": "messageDraft",
                "draftText": "",
                "finalSubmitRequiresApproval": "true"
            ]
        default:
            arguments = [:]
        }
        let action = ClawMobileAction(
            kind: kind,
            title: "续接：\(kind.title)",
            target: "Claw Gateway",
            instruction: "执行用户复核后的结构化续接动作。",
            approval: .userConfirmation,
            sourceSurface: .clawGateway,
            handlesSensitiveData: true,
            inputPreview: "结构化参数已省略",
            toolArguments: arguments
        )
        return Proposal(action: action, issues: validate(kind: kind, arguments: arguments))
    }

    static func makeManageFilesArguments(writePath: String, writeText: String) -> [String: String] {
        [
            "operation": "writeText",
            "workspaceOnly": "true",
            "writePath": writePath.trimmingCharacters(in: .whitespacesAndNewlines),
            "writeText": writeText
        ]
    }

    static func makeExtractDataArguments(extractionGoal: String, outputPath: String) -> [String: String] {
        [
            "extractionGoal": extractionGoal.trimmingCharacters(in: .whitespacesAndNewlines),
            "outputPath": outputPath.trimmingCharacters(in: .whitespacesAndNewlines),
            "schema": extractDataSchema,
            "sourcePriority": extractDataSourcePriority,
            "validateCompleteness": "true"
        ]
    }

    static func validationMessage(
        kind: ClawMobileActionKind,
        arguments: [String: String]
    ) -> String? {
        guard validate(kind: kind, arguments: arguments).isEmpty == false else {
            return nil
        }
        if kind == .extractData {
            guard Set(arguments.keys) == extractDataKeys else {
                return "提取参数包含不支持的字段。"
            }
            guard nonempty(arguments["extractionGoal"]) else {
                return "请输入提取目标。"
            }
            guard let outputPath = arguments["outputPath"],
                  outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return "请输入 workspace 相对输出路径。"
            }
            guard isSafeExtractDataWorkspacePath(outputPath) else {
                return "输出路径必须是 workspace 内的相对路径。"
            }
            guard bounded(arguments["extractionGoal"], 500),
                  bounded(arguments["outputPath"], 500),
                  bounded(arguments["schema"], 1_000) else {
                return "提取参数长度超过限制。"
            }
            guard arguments["sourcePriority"] == extractDataSourcePriority,
                  arguments["schema"] == extractDataSchema,
                  arguments["validateCompleteness"] == "true" else {
                return "提取参数不符合固定安全策略。"
            }
            return "提取参数需要重新复核。"
        }
        guard kind == .manageFiles else {
            return "续接参数需要重新复核。"
        }
        let allowedKeys: Set<String> = ["operation", "workspaceOnly", "writePath", "writeText"]
        guard Set(arguments.keys).isSubset(of: allowedKeys) else {
            return "文件参数包含不支持的字段。"
        }
        guard arguments["operation"] == "writeText", arguments["workspaceOnly"] == "true" else {
            return "文件参数不符合固定写入策略。"
        }
        guard nonempty(arguments["writePath"]) else {
            return "请输入 workspace 相对路径。"
        }
        guard isRelativeWorkspacePath(arguments["writePath"]) else {
            return "路径必须是 workspace 内的相对路径。"
        }
        guard nonempty(arguments["writeText"]) else {
            return "请输入文件内容。"
        }
        guard arguments.values.allSatisfy({ $0.utf8.count <= 4_096 }) else {
            return "文件参数长度超过限制。"
        }
        return "文件参数需要重新复核。"
    }

    static func makeLoopAction(objective: String) -> ClawMobileAction {
        ClawMobileAction(
            kind: .runAgentLoop,
            title: "续接：运行新一轮智能体循环",
            target: "Desktop Agent Loop",
            instruction: "基于可信父 context 和本轮选中动作结果重新观察、规划和验证。",
            approval: .userConfirmation,
            sourceSurface: .clawGateway,
            handlesSensitiveData: true,
            inputPreview: "结构化参数已省略",
            toolArguments: [
                "objective": objective.trimmingCharacters(in: .whitespacesAndNewlines),
                "loopMode": "observe-plan-act-verify",
                "maxIterations": "1",
                "inputSources": "screenObservation,accessibilityTree,browserTrace,fileDiff,commandOutput,messageDraft",
                "allowedNextActions": "observeScreen,controlBrowser,manageFiles,extractData,operateDesktopApp,composeMessage",
                "approvalRequiredFor": "runShellCommand,operateDesktopAppFinalSubmit,externalNetwork,destructiveFileChange",
                "stopBeforeDestructiveAction": "true",
                "writeTrace": "true"
            ]
        )
    }

    static func validate(
        kind: ClawMobileActionKind,
        arguments: [String: String]
    ) -> [ClawContinuationValidationIssue] {
        let allowedKeys: Set<String>
        let valid: Bool
        switch kind {
        case .observeScreen:
            allowedKeys = ["observationGoal", "includeScreenshot", "includeAccessibilityTree", "includeWindowTitles", "maxCandidateControls", "redaction"]
            let maxControls = Int(arguments["maxCandidateControls"] ?? "") ?? 0
            valid = nonempty(arguments["observationGoal"]) &&
                bool(arguments["includeScreenshot"]) &&
                bool(arguments["includeAccessibilityTree"]) &&
                bool(arguments["includeWindowTitles"]) &&
                (1...50).contains(maxControls) &&
                arguments["redaction"] == "maskSensitiveText"
        case .controlBrowser:
            allowedKeys = ["browserGoal", "browserApp", "openInBrowser", "searchQuery", "openURL", "searchURLTemplate", "captureTrace"]
            let searchPresent = nonempty(arguments["searchQuery"])
            let openURLPresent = nonempty(arguments["openURL"])
            valid = nonempty(arguments["browserGoal"]) &&
                nonempty(arguments["browserApp"]) &&
                arguments["openInBrowser"] == "true" &&
                searchPresent != openURLPresent &&
                arguments["captureTrace"] == "true" &&
                (openURLPresent == false || isHTTPURL(arguments["openURL"])) &&
                (searchPresent == false || arguments["searchURLTemplate"] == "https://www.google.com/search?q={query}")
        case .manageFiles:
            allowedKeys = ["operation", "workspaceOnly", "writePath", "writeText"]
            valid = arguments["operation"] == "writeText" &&
                arguments["workspaceOnly"] == "true" &&
                isRelativeWorkspacePath(arguments["writePath"]) &&
                nonempty(arguments["writeText"])
        case .extractData:
            allowedKeys = ["extractionGoal", "sourcePriority", "schema", "outputPath", "validateCompleteness"]
            let sources = Set((arguments["sourcePriority"] ?? "").split(separator: ",").map(String.init))
            let allowedSources: Set<String> = ["browserTrace", "accessibilityTree", "commandOutput", "fileDiff", "screenObservation"]
            valid = nonempty(arguments["extractionGoal"]) &&
                sources.isEmpty == false && sources.isSubset(of: allowedSources) &&
                nonempty(arguments["schema"]) &&
                isRelativeWorkspacePath(arguments["outputPath"]) &&
                arguments["validateCompleteness"] == "true"
        case .operateDesktopApp:
            allowedKeys = ["targetApp", "automationMode", "inputMode", "draftText", "pasteText", "keySequence", "finalSubmitRequiresApproval", "captureBeforeAfter"]
            let keys = (arguments["keySequence"] ?? "").lowercased()
            valid = nonempty(arguments["targetApp"]) &&
                arguments["automationMode"] == "accessibility" &&
                arguments["inputMode"] == "typeOrPaste" &&
                (nonempty(arguments["draftText"]) || nonempty(arguments["pasteText"])) &&
                keys.contains("return") == false && keys.contains("enter") == false &&
                arguments["finalSubmitRequiresApproval"] == "true" &&
                arguments["captureBeforeAfter"] == "true"
        case .composeMessage:
            allowedKeys = ["recipientOrChannel", "deliverySurface", "draftText", "finalSubmitRequiresApproval"]
            valid = nonempty(arguments["recipientOrChannel"]) &&
                arguments["deliverySurface"] == "messageDraft" &&
                nonempty(arguments["draftText"]) &&
                arguments["finalSubmitRequiresApproval"] == "true"
        default:
            return [.unsupportedSelectedAction]
        }
        let allValuesBounded = arguments.values.allSatisfy { $0.utf8.count <= 4_096 }
        if kind == .extractData {
            let exactKeys = Set(arguments.keys) == extractDataKeys
            let goal = arguments["extractionGoal"]
            let outputPath = arguments["outputPath"]
            let schema = arguments["schema"]
            let fixedPolicy = arguments["sourcePriority"] == extractDataSourcePriority &&
                arguments["schema"] == extractDataSchema &&
                arguments["validateCompleteness"] == "true"
            let strictBounds = bounded(
                goal,
                500
            ) && bounded(outputPath, 500) && bounded(schema, 1_000)
            let strictValid = nonempty(goal) &&
                nonempty(outputPath) &&
                isSafeExtractDataWorkspacePath(outputPath) &&
                fixedPolicy &&
                strictBounds
            return exactKeys && strictValid ? [] : [.invalidArguments]
        }
        return valid && allValuesBounded && Set(arguments.keys).isSubset(of: allowedKeys) ? [] : [.invalidArguments]
    }

    static func validateLoop(_ arguments: [String: String]) -> [ClawContinuationValidationIssue] {
        let allowedKeys: Set<String> = ["objective", "loopMode", "maxIterations", "inputSources", "allowedNextActions", "approvalRequiredFor", "stopBeforeDestructiveAction", "writeTrace"]
        let inputSources = csv(arguments["inputSources"])
        let allowedInputs: Set<String> = ["screenObservation", "accessibilityTree", "browserTrace", "fileDiff", "commandOutput", "messageDraft"]
        let nextActions = csv(arguments["allowedNextActions"])
        let approvals = csv(arguments["approvalRequiredFor"])
        let allowedApprovals: Set<String> = [
            "runShellCommand", "operateDesktopAppFinalSubmit", "externalNetwork", "destructiveFileChange",
            "observeScreen", "controlBrowser", "manageFiles", "extractData", "operateDesktopApp", "composeMessage"
        ]
        let maxIterations = Int(arguments["maxIterations"] ?? "") ?? 0
        let objectiveSize = arguments["objective"]?.utf8.count ?? 0
        let valid = (1...500).contains(objectiveSize) &&
            arguments["loopMode"] == "observe-plan-act-verify" &&
            (1...8).contains(maxIterations) &&
            arguments["stopBeforeDestructiveAction"] == "true" &&
            arguments["writeTrace"] == "true" &&
            inputSources.isEmpty == false && inputSources.isSubset(of: allowedInputs) &&
            nextActions.isEmpty == false && nextActions.isSubset(of: Set(ClawContinuationContract.supportedActionKinds.map(\.rawValue))) &&
            approvals.isSubset(of: allowedApprovals) &&
            Set(arguments.keys) == allowedKeys &&
            arguments.values.allSatisfy { $0.utf8.count <= 4_096 }
        return valid ? [] : [.invalidArguments]
    }

    private static func csv(_ value: String?) -> Set<String> {
        Set((value ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { $0.isEmpty == false })
    }

    private static func nonempty(_ value: String?) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty == false && trimmed.contains("\0") == false
    }

    private static func bounded(_ value: String?, _ maximum: Int) -> Bool {
        guard let value else { return false }
        return value.contains("\0") == false && value.utf8.count <= maximum
    }

    private static func bool(_ value: String?) -> Bool {
        value == "true" || value == "false"
    }

    private static func isHTTPURL(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
    }

    private static func isRelativeWorkspacePath(_ value: String?) -> Bool {
        guard let value else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty == false &&
            trimmed.hasPrefix("/") == false &&
            trimmed.hasPrefix("~") == false &&
            trimmed.split(separator: "/").contains("..") == false
    }

    private static func isSafeExtractDataWorkspacePath(_ value: String?) -> Bool {
        guard let value else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        guard trimmed.isEmpty == false,
              trimmed.contains("\0") == false,
              trimmed.hasPrefix("/") == false,
              trimmed.hasPrefix("~") == false,
              normalized.hasPrefix("/") == false,
              normalized.hasPrefix("~") == false,
              normalized.range(of: "^[A-Za-z]:", options: .regularExpression) == nil else {
            return false
        }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false)
        return segments.isEmpty == false && segments.contains { $0 == ".." } == false
    }
}

enum ClawMobileBridge {
    static func makeTask(
        from plan: PhoneAgentPlan,
        profile: ClawGatewayProfile,
        selectedSkill: ClawSkill?,
        documents: [WorkspaceContext]
    ) -> ClawMobileTask {
        let actions = plan.steps.compactMap { step -> ClawMobileAction? in
            // Local preparation and unimplemented mobile capabilities remain plan-only.
            guard step.isAllowedOnIOS == false || step.surface == .clawGateway || step.surface == .composeController else { return nil }
            return makeAction(
                from: step,
                plan: plan,
                profile: profile,
                selectedSkill: selectedSkill,
                documents: documents
            )
        }
        let blockedCount = actions.filter { $0.approval == .blocked }.count
        let approvalCount = actions.filter { $0.approval == .userConfirmation || $0.approval == .gatewayApproval }.count
        let status: ClawTaskStatus
        if blockedCount > 0 || actions.isEmpty {
            status = .blocked
        } else if approvalCount > 0 {
            status = .waitingForApproval
        } else {
            status = .queued
        }
        let riskScore = min(actions.map(riskWeight(for:)).reduce(0, +), 100)
        let summary = actions.isEmpty
            ? "本计划只有本机能力预览，没有 Gateway 可执行动作；不会发送或宣称已执行。"
            : "Gateway 任务包含 \(actions.count) 个动作，\(approvalCount) 个审批点，\(blockedCount) 个阻断项；本机准备步骤不发送。"

        return ClawMobileTask(
            command: plan.command,
            summary: summary,
            sourceDevice: profile.deviceName,
            destinationGateway: profile.endpoint.isEmpty ? "未配置" : profile.endpoint,
            actions: actions,
            status: status,
            riskScore: riskScore
        )
    }

    static func makeEnvelope(task: ClawMobileTask, profile: ClawGatewayProfile) -> ClawMobileEnvelope {
        let approvalSummary = "userOrGatewayApprovals=\(task.approvalCount); blocked=\(task.blockedCount); sensitive=\(task.sensitiveActionCount)"
        return ClawMobileEnvelope(
            schemaVersion: "claw.computer.control.v1",
            sourceApp: "Claw Controller",
            task: task,
            gateway: profile,
            approvalSummary: approvalSummary,
            auditRequired: profile.auditEnabled || task.sensitiveActionCount > 0
        )
    }

    static func makeEnvelopeString(
        task: ClawMobileTask,
        profile: ClawGatewayProfile,
        continuationReceipt: String? = nil,
        redactingContinuationReceipt: Bool = false
    ) -> String {
        var envelope = makeEnvelope(task: task, profile: profile)
        if let continuationReceipt {
            envelope = envelope.replacingContinuationReceipt(with: continuationReceipt)
        } else if redactingContinuationReceipt, task.continuationLineage != nil {
            envelope = envelope.redactedForDisplay
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(envelope),
              let json = String(data: data, encoding: .utf8) else {
            return "Claw computer-control envelope 编码失败。"
        }
        return json
    }

    static func tokenFingerprint(for token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return "unset"
        }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let prefix = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "sha256:\(prefix)"
    }

    private static func makeAction(
        from step: PhoneAgentStep,
        plan: PhoneAgentPlan,
        profile: ClawGatewayProfile,
        selectedSkill: ClawSkill?,
        documents: [WorkspaceContext]
    ) -> ClawMobileAction {
        let kind = actionKind(for: step)
        let sensitive = handlesSensitiveData(kind: kind, step: step)
        let baseApproval = approvalLevel(for: step)
        let blockedByGatewayPolicy = baseApproval != .blocked && profile.allowedActionKinds.contains(kind) == false
        let approval: ClawApprovalLevel
        if blockedByGatewayPolicy {
            approval = .blocked
        } else if baseApproval == .automatic,
                  profile.requiresApprovalForSensitiveData,
                  sensitive,
                  requiresExplicitApprovalForSensitiveAction(kind) {
            approval = .userConfirmation
        } else {
            approval = baseApproval
        }
        let instruction = blockedByGatewayPolicy
            ? "网关动作白名单不允许 \(kind.rawValue)，不生成可执行任务。\(step.instruction)"
            : step.instruction
        let inputPreview = preview(
            for: step,
            plan: plan,
            selectedSkill: selectedSkill,
            documents: documents
        )
        let toolArguments = toolArguments(for: kind, step: step, plan: plan)

        return ClawMobileAction(
            kind: kind,
            title: step.title,
            target: step.target,
            instruction: instruction,
            approval: approval,
            sourceSurface: step.surface,
            handlesSensitiveData: sensitive,
            inputPreview: inputPreview,
            toolArguments: toolArguments
        )
    }

    private static func toolArguments(
        for kind: ClawMobileActionKind,
        step: PhoneAgentStep,
        plan: PhoneAgentPlan
    ) -> [String: String] {
        if let proposal = step.modelProposal { return proposal.arguments() }
        switch kind {
        case .runAgentLoop:
            return [
                "objective": plan.command,
                "loopMode": "observe-plan-act-verify",
                "maxIterations": "3",
                "inputSources": "screenObservation,accessibilityTree,browserTrace,fileDiff,commandOutput,messageDraft",
                "allowedNextActions": "observeScreen,controlBrowser,manageFiles,extractData,operateDesktopApp,composeMessage",
                "approvalRequiredFor": "runShellCommand,operateDesktopAppFinalSubmit,externalNetwork,destructiveFileChange",
                "stopBeforeDestructiveAction": "true",
                "writeTrace": "true"
            ]
        case .observeScreen:
            return [
                "observationGoal": plan.command,
                "includeScreenshot": "true",
                "includeAccessibilityTree": "true",
                "includeWindowTitles": "true",
                "maxCandidateControls": "20",
                "redaction": "maskSensitiveText"
            ]
        case .runShellCommand:
            return [
                "shellCommand": "",
                "cwdPolicy": "workspaceOnly"
            ]
        case .controlBrowser:
            return [
                "browserGoal": plan.command,
                "browserApp": "Safari",
                "openInBrowser": "true",
                "searchQuery": plan.command,
                "searchURLTemplate": "https://www.google.com/search?q={query}",
                "captureTrace": "true"
            ]
        case .manageFiles:
            return [
                "operation": "writeText",
                "workspaceOnly": "true",
                "writePath": "claw-output/summary.txt",
                "writeText": ""
            ]
        case .operateDesktopApp:
            return [
                "targetApp": desktopAppTarget(for: plan.command),
                "automationMode": "accessibility",
                "inputMode": "typeOrPaste",
                "draftText": "",
                "keySequence": "",
                "finalSubmitRequiresApproval": "true",
                "captureBeforeAfter": "true"
            ]
        case .extractData:
            return [
                "extractionGoal": plan.command,
                "sourcePriority": "browserTrace,accessibilityTree,commandOutput,fileDiff,screenObservation",
                "schema": "title:string,source:string,summary:string,confidence:number",
                "outputPath": "claw-output/extracted-data.json",
                "validateCompleteness": "true"
            ]
        case .composeMessage, .composeEmail:
            return [
                "recipientOrChannel": "",
                "deliverySurface": "messageDraft",
                "draftText": "",
                "finalSubmitRequiresApproval": "true"
            ]
        default:
            return [:]
        }
    }

    private static func desktopAppTarget(for command: String) -> String {
        let normalized = command.lowercased()
        if normalized.contains("slack") {
            return "Slack"
        }
        if normalized.contains("微信") || normalized.contains("wechat") {
            return "WeChat"
        }
        if normalized.contains("钉钉") {
            return "DingTalk"
        }
        if normalized.contains("飞书") || normalized.contains("lark") {
            return "Lark"
        }
        if normalized.contains("notion") {
            return "Notion"
        }
        if normalized.contains("excel") {
            return "Microsoft Excel"
        }
        return "Active Desktop App"
    }

    private static func actionKind(for step: PhoneAgentStep) -> ClawMobileActionKind {
        if let proposal = step.modelProposal { return proposal.kind }
        if step.isAllowedOnIOS == false {
            guard step.runMode == .gatewayOnly else {
                return .blockedUnsupported
            }
            if step.target.contains("Screen") {
                return .observeScreen
            }
            if step.target.contains("Agent Loop") {
                return .runAgentLoop
            }
            if step.target.contains("Browser") {
                return .controlBrowser
            }
            if step.target.contains("Filesystem") {
                return .manageFiles
            }
            if step.target.contains("Shell") {
                return .runShellCommand
            }
            if step.target.contains("Data") {
                return .extractData
            }
            if step.target.contains("Apps") {
                return .operateDesktopApp
            }
            if step.title.contains("第三方 App") {
                return .operateDesktopApp
            }
            return .desktopHandoff
        }

        switch step.surface {
        case .clawRuntime:
            return step.title.contains("审计") ? .auditLog : .analyzeLocalContext
        case .appIntents, .shortcuts:
            return .runShortcut
        case .siriKit:
            return .speechCapture
        case .systemFramework:
            if step.title.contains("联系人") {
                return .readContacts
            }
            if step.title.contains("提醒") || step.target.contains("Calendar") || step.target.contains("Reminders") {
                return .createReminder
            }
            return .requestPermission
        case .composeController:
            return step.title.contains("邮件") || step.target == "Mail" ? .composeEmail : .composeMessage
        case .urlScheme, .universalLink:
            return .openExternalURL
        case .backgroundTask:
            return .backgroundRefresh
        case .clawGateway:
            return .desktopHandoff
        case .unavailable:
            return .blockedUnsupported
        }
    }

    private static func requiresExplicitApprovalForSensitiveAction(_ kind: ClawMobileActionKind) -> Bool {
        switch kind {
        case .runAgentLoop, .observeScreen, .controlBrowser, .operateDesktopApp, .manageFiles, .runShellCommand, .extractData, .readContacts, .composeMessage, .composeEmail, .desktopHandoff:
            return true
        case .analyzeLocalContext, .requestPermission, .createReminder, .scheduleNotification, .openExternalURL, .runShortcut, .speechCapture, .backgroundRefresh, .auditLog, .blockedUnsupported:
            return false
        }
    }

    private static func approvalLevel(for step: PhoneAgentStep) -> ClawApprovalLevel {
        if step.isAllowedOnIOS == false {
            return step.runMode == .gatewayOnly ? .gatewayApproval : .blocked
        }
        if step.requiresUserConfirmation {
            return .userConfirmation
        }
        if step.surface == .clawGateway {
            return .gatewayApproval
        }
        return .automatic
    }

    private static func handlesSensitiveData(kind: ClawMobileActionKind, step: PhoneAgentStep) -> Bool {
        switch kind {
        case .analyzeLocalContext, .runAgentLoop, .observeScreen, .controlBrowser, .operateDesktopApp, .manageFiles, .runShellCommand, .extractData, .composeMessage, .composeEmail, .readContacts, .desktopHandoff:
            return true
        case .blockedUnsupported:
            return step.target.contains("Messages") || step.target.contains("Third-party")
        case .requestPermission, .createReminder, .scheduleNotification, .openExternalURL, .runShortcut, .speechCapture, .backgroundRefresh, .auditLog:
            return false
        }
    }

    private static func riskWeight(for action: ClawMobileAction) -> Int {
        let base: Int
        switch action.kind {
        case .analyzeLocalContext:
            base = 8
        case .requestPermission:
            base = 12
        case .runAgentLoop:
            base = 46
        case .observeScreen:
            base = 28
        case .controlBrowser:
            base = 36
        case .operateDesktopApp:
            base = 44
        case .manageFiles:
            base = 48
        case .runShellCommand:
            base = 58
        case .extractData:
            base = 32
        case .readContacts:
            base = 24
        case .composeMessage, .composeEmail:
            base = 34
        case .createReminder, .scheduleNotification:
            base = 10
        case .openExternalURL, .runShortcut:
            base = 14
        case .speechCapture:
            base = 18
        case .backgroundRefresh:
            base = 12
        case .desktopHandoff:
            base = 42
        case .auditLog:
            base = 2
        case .blockedUnsupported:
            base = 60
        }
        return action.approval == .blocked ? min(base + 30, 100) : base
    }

    private static func preview(
        for step: PhoneAgentStep,
        plan: PhoneAgentPlan,
        selectedSkill: ClawSkill?,
        documents: [WorkspaceContext]
    ) -> String {
        let skill = selectedSkill?.title ?? "未选择能力"
        let context = documents.first?.title ?? "未选择上下文"
        return "command=\(plan.command); capability=\(skill); context=\(context); stepTarget=\(step.target)"
    }
}

enum ClawGatewaySimulator {
    static func makeSession(
        task: ClawMobileTask,
        profile: ClawGatewayProfile
    ) -> ClawGatewaySession {
        let results = task.actions.enumerated().map { index, action in
            makeResult(for: action, index: index, allowedActionKinds: profile.allowedActionKinds)
        }
        let status: ClawGatewaySessionStatus
        if task.status == .blocked || results.contains(where: { $0.status == .skipped }) {
            status = .blocked
        } else if results.contains(where: { $0.status == .failed || $0.status == .waitingForApproval }) {
            status = .needsAttention
        } else {
            status = .completed
        }
        let audit = [
            "session.created source=Claw Controller gateway=\(profile.endpoint)",
            "task.riskScore=\(task.riskScore) approvals=\(task.approvalCount) sensitive=\(task.sensitiveActionCount)",
            "sandbox.workspace=~/ClawWorkspace commandPolicy=allowlist token=\(profile.tokenFingerprint)"
        ]

        return ClawGatewaySession(
            taskID: task.id,
            command: task.command,
            channel: "iOS Controller -> Claw Gateway",
            workspace: "~/ClawWorkspace",
            status: status,
            results: results,
            sessionArtifacts: [capabilitySnapshotArtifact(for: profile)],
            auditTrail: audit
        )
    }

    static func retryFailures(in session: ClawGatewaySession) -> ClawGatewaySession {
        var updated = session
        updated.results = updated.results.map { result in
            guard result.isRetryable else {
                return result
            }
            var retried = result
            retried.status = .succeeded
            retried.summary = "重试成功：\(result.actionTitle) 已在网关安全策略内完成。"
            retried.isRetryable = false
            retried.retryCount += 1
            retried.finishedAt = Date()
            retried.artifacts.append(
                ClawGatewayArtifact(
                    kind: .auditLog,
                    title: "retry-\(retried.retryCount)",
                    reference: "audit://retry/\(result.actionID.uuidString.prefix(8))",
                    isRedacted: true
                )
            )
            return retried
        }
        updated.status = updated.results.contains { $0.status == .failed || $0.status == .waitingForApproval } ? .needsAttention : .completed
        updated.auditTrail.append("session.retry completed retryable=\(session.retryableCount)")
        updated.updatedAt = Date()
        return updated
    }

    static func eventSummary(for session: ClawGatewaySession) -> String {
        """
        session: \(session.id.uuidString)
        status: \(session.status.title)
        command: \(session.command)
        results: \(session.succeededCount) succeeded / \(session.failedCount) failed / \(session.retryableCount) retryable
        artifacts: \(session.artifactCount)
        """
    }

    static func makeResult(
        for action: ClawMobileAction,
        index: Int,
        allowedActionKinds: [ClawMobileActionKind]
    ) -> ClawGatewayActionResult {
        if action.approval == .blocked {
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .skipped,
                summary: "动作被策略阻断，未交给网关执行。",
                artifacts: [artifact(.auditLog, "blocked-\(index + 1)", redacted: true)],
                isRetryable: false
            )
        }

        switch action.kind {
        case .runAgentLoop:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .succeeded,
                summary: "电脑智能体循环已完成一次观察、决策、受限动作建议和验证记录。",
                artifacts: [
                    artifact(
                        .agentTrace,
                        "agent-loop-\(index + 1).json",
                        redacted: true,
                        metadata: agentTraceMetadata(for: action, allowedActionKinds: allowedActionKinds)
                    )
                ]
            )
        case .observeScreen:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .succeeded,
                summary: "已采集屏幕截图和可访问性树，敏感区域已打码。",
                artifacts: [
                    artifact(.screenshot, "screen-\(index + 1).png", redacted: true),
                    artifact(
                        .accessibilityTree,
                        "ax-tree-\(index + 1).json",
                        redacted: true,
                        metadata: accessibilityTreeMetadata()
                    )
                ]
            )
        case .controlBrowser:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .succeeded,
                summary: "浏览器流程完成：打开页面、搜索、提取结果并保存轨迹。",
                artifacts: [
                    artifact(
                        .browserTrace,
                        "browser-trace-\(index + 1).json",
                        redacted: false,
                        metadata: browserControlReviewMetadata(mode: "browser-control-dry-run", resultStatus: "succeeded")
                    ),
                    artifact(
                        .screenshot,
                        "browser-\(index + 1).png",
                        redacted: true,
                        metadata: browserControlReviewMetadata(mode: "browser-control-dry-run", resultStatus: "succeeded")
                    )
                ]
            )
        case .operateDesktopApp:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .waitingForApproval,
                summary: "桌面 App 已定位到提交/发送前状态，等待用户确认最终动作。",
                artifacts: [
                    artifact(
                        .screenshot,
                        "app-confirm-\(index + 1).png",
                        redacted: true,
                        metadata: deliverySafetyMetadata(
                            for: action.kind,
                            mode: "desktop-control-dry-run",
                            targetKind: "desktopApp",
                            finalSubmitRequiresApproval: true,
                            userApprovalRequired: true,
                            draftBodyOmitted: true,
                            pasteTextOmitted: true,
                            submitBlocked: true,
                            allowedKeyCount: 1,
                            blockedKeyCount: 1,
                            blockedSubmitKeyCount: 1
                        )
                    )
                ]
            )
        case .manageFiles:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .succeeded,
                summary: "文件操作在授权目录内完成，已生成变更清单。",
                artifacts: [
                    artifact(
                        .fileDiff,
                        "file-diff-\(index + 1).json",
                        redacted: false,
                        metadata: fileChangeReviewMetadata()
                    )
                ]
            )
        case .runShellCommand:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .failed,
                summary: "命令需要更窄工作目录或白名单确认，已暂停执行。",
                artifacts: [
                    artifact(
                        .commandOutput,
                        "shell-dry-run-\(index + 1).log",
                        redacted: true,
                        metadata: shellCommandSafetyMetadata()
                    )
                ],
                isRetryable: true
            )
        case .extractData:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .succeeded,
                summary: "结构化数据已提取并校验字段完整性。",
                artifacts: [
                    artifact(
                        .browserTrace,
                        "extracted-data-\(index + 1).json",
                        redacted: false,
                        metadata: extractionCompletenessMetadata()
                    )
                ]
            )
        case .composeMessage, .composeEmail:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .waitingForApproval,
                summary: "已生成草稿，最终发送等待用户确认。",
                artifacts: [
                    artifact(
                        .messageDraft,
                        "draft-\(index + 1).txt",
                        redacted: true,
                        metadata: deliverySafetyMetadata(
                            for: action.kind,
                            mode: "message-draft-pending-approval",
                            targetKind: action.kind == .composeEmail ? "email" : "message",
                            finalSubmitRequiresApproval: true,
                            userApprovalRequired: true,
                            draftBodyOmitted: true,
                            pasteTextOmitted: false,
                            submitBlocked: true,
                            allowedKeyCount: 0,
                            blockedKeyCount: 0,
                            blockedSubmitKeyCount: 0
                        )
                    )
                ]
            )
        case .analyzeLocalContext, .requestPermission, .readContacts, .createReminder, .scheduleNotification, .openExternalURL, .runShortcut, .speechCapture, .backgroundRefresh, .desktopHandoff, .auditLog:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: action.approval == .gatewayApproval ? .waitingForApproval : .succeeded,
                summary: "动作已记录到会话事件流。",
                artifacts: [artifact(.auditLog, "event-\(index + 1).json", redacted: action.handlesSensitiveData)]
            )
        case .blockedUnsupported:
            return ClawGatewayActionResult(
                actionID: action.id,
                actionKind: action.kind,
                actionTitle: action.title,
                status: .skipped,
                summary: "平台不支持该动作，已跳过。",
                artifacts: [artifact(.auditLog, "unsupported-\(index + 1).json", redacted: true)]
            )
        }
    }

    static func capabilitySnapshotArtifact(for profile: ClawGatewayProfile) -> ClawGatewayArtifact {
        let allowedKinds = profile.allowedActionKinds
            .map(\.rawValue)
            .sorted()
            .joined(separator: ",")
        let tokenConfigured = profile.tokenFingerprint != "unset"
        return artifact(
            .auditLog,
            "gateway-capability-snapshot.json",
            redacted: true,
            metadata: [
                "snapshotKind": "gatewayCapability",
                "tokenConfigured": tokenConfigured ? "true" : "false",
                "tokenRequired": "false",
                "tokenFingerprint": tokenConfigured ? profile.tokenFingerprint : "unset",
                "allowedActionKinds": allowedKinds,
                "workspaceState": "workspace-only",
                "shellState": "dry-run",
                "browserControlState": "dry-run",
                "browserNetworkState": "disabled",
                "screenCaptureState": "dry-run",
                "windowMetadataState": "dry-run",
                "accessibilityTreeState": "dry-run",
                "desktopControlState": "dry-run",
                "safetyFlags": "allowlists-enforced,workspace-only,raw-token-omitted,final-submit-gated",
                "platform": "simulated"
            ]
        )
    }

    private static func artifact(
        _ kind: ClawGatewayArtifactKind,
        _ title: String,
        redacted: Bool,
        metadata: [String: String]? = nil
    ) -> ClawGatewayArtifact {
        ClawGatewayArtifact(
            kind: kind,
            title: title,
            reference: "\(kind.rawValue)://\(title)",
            isRedacted: redacted,
            metadata: metadata
        )
    }

    private static func agentTraceMetadata(
        for action: ClawMobileAction,
        allowedActionKinds: [ClawMobileActionKind]
    ) -> [String: String] {
        let supported: Set<String> = ["observeScreen", "controlBrowser", "manageFiles", "extractData", "operateDesktopApp", "composeMessage"]
        let defaultNextActions = "observeScreen,controlBrowser,manageFiles,extractData,operateDesktopApp,composeMessage"
        let requested = (action.toolArguments["allowedNextActions"] ?? defaultNextActions)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
            .reduce(into: [String]()) { values, value in
                if values.contains(value) == false { values.append(value) }
            }
        let envelopeAllowed = Set(allowedActionKinds.map(\.rawValue))
        let effective = requested.filter { supported.contains($0) && envelopeAllowed.contains($0) }
        let blocked = requested.count - effective.count
        let policyBlocked = effective.isEmpty
        let candidates = ["extractData", "composeMessage", "operateDesktopApp"].filter { effective.contains($0) }
        let selected = candidates.first ?? "none"
        let approvalRequiredFor = Set((action.toolArguments["approvalRequiredFor"] ?? "runShellCommand,operateDesktopAppFinalSubmit,externalNetwork,destructiveFileChange")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let selectedRequiresApproval = selected != "none" &&
            (selected != "extractData" || approvalRequiredFor.contains(selected))
        let selectedNeedsFinalSubmit = selected == "composeMessage" ||
            (selected == "operateDesktopApp" && approvalRequiredFor.contains("operateDesktopAppFinalSubmit"))
        let selectedOrdinal = selected == "none" ? 1 : ((candidates.firstIndex(of: selected) ?? 0) + 1)
        let decisionReason = policyBlocked
            ? "policy-blocked"
            : (selected == "none"
                ? "no-action-needed"
                : (selectedRequiresApproval ? "approval-required-fallback" : "safe-without-approval"))
        let stopReason = policyBlocked
            ? "policy-blocked"
            : (selected == "none"
                ? "complete"
                : (selectedNeedsFinalSubmit
                    ? "final-submit"
                    : (selectedRequiresApproval ? "approval-required" : "none")))
        let handoffStatus = policyBlocked
            ? "blocked"
            : (stopReason == "complete"
                ? "complete"
                : (stopReason == "final-submit"
                    ? "final-submit-review"
                    : (selectedRequiresApproval ? "waiting-for-approval" : "ready-to-continue")))
        var riskTags = ["degraded-screen-observation", "degraded-accessibility-tree", "missing-message-draft"]
        if policyBlocked {
            riskTags.insert("next-action-policy-blocked", at: 0)
        } else if selectedRequiresApproval {
            riskTags.append("approval-required")
            if selected == "operateDesktopApp" {
                riskTags.append("desktop-control-gate")
            }
            if selectedNeedsFinalSubmit {
                riskTags.append("final-submit-gate")
            }
        }
        let metadata = [
            "readinessScore": "50",
            "readinessCanContinue": "true",
            "satisfiedSignals": "browserTrace,fileDiff,commandOutput",
            "degradedSignals": "screenObservation,accessibilityTree",
            "missingSignals": "messageDraft",
            "selectedNextActionKind": selected,
            "selectedNextActionRequiresApproval": String(selectedRequiresApproval),
            "nextActionPolicy": "envelope-intersection",
            "nextActionPolicyDiagnostic": policyBlocked ? "policy-blocked" : "allowed",
            "requestedNextActionCount": String(requested.count),
            "effectiveNextActionCount": String(effective.count),
            "blockedNextActionCount": String(blocked),
            "selectedNextActionAllowedByEnvelope": "true",
            "selectedActionDecisionPolicy": "evidence-first-safe-v1",
            "selectedActionDecisionReason": decisionReason,
            "selectedActionCandidateCount": String(max(candidates.count, 1)),
            "selectedActionCandidateOrdinal": String(selectedOrdinal),
            "selectedActionFromCandidates": "true",
            "selectedActionDecisionConsistent": "true",
            "riskTags": riskTags.joined(separator: ","),
            "stopReason": stopReason,
            "handoffStatus": handoffStatus,
            "handoffSummary": "Evidence score 50/100. Selected next action: \(selected). Stop reason: \(stopReason)."
        ]
        return metadata
    }

    private static func accessibilityTreeMetadata() -> [String: String] {
        [
            "accessibilityTree": "observeSummary",
            "mode": "dry-run",
            "accessibilityPolicy": "dry-run",
            "includeAccessibilityTree": "true",
            "maxCandidateControls": "20",
            "nodeCount": "1",
            "candidateControlCount": "2",
            "signalQuality": "dry-run",
            "evidenceTier": "degraded",
            "controlCoverage": "candidate-controls",
            "valuesOmitted": "true",
            "passwordFieldsOmitted": "true",
            "rawTextOmitted": "true",
            "actionExecutionSupported": "false",
            "platform": "simulated",
            "redaction": "maskSensitiveText",
            "safetyFlags": "observe-only,values-omitted,password-fields-omitted,action-execution-not-supported,structured-arguments-only"
        ]
    }

    private static func extractionCompletenessMetadata() -> [String: String] {
        [
            "extractionReview": "artifactGrounded",
            "mode": "artifact-grounded-extraction",
            "validateCompleteness": "true",
            "rowCount": "4",
            "completenessStatus": "complete",
            "browserTraceCount": "1",
            "fileDiffCount": "1",
            "commandOutputCount": "1",
            "screenObservationCount": "1",
            "accessibilityTreeCount": "1",
            "messageDraftCount": "0",
            "sourceArtifactKinds": "browserTrace,fileDiff,commandOutput,screenObservation,accessibilityTree",
            "extractionPolicyDiagnostic": "complete",
            "extractionRetryableReason": "none",
            "policyChecked": "true",
            "sourceCoverageChecked": "true",
            "completenessChecked": "true",
            "safetyFlags": "metadata-only,row-content-omitted,source-values-omitted,tool-arguments-omitted,artifact-payload-not-read"
        ]
    }

    private static func browserControlReviewMetadata(
        mode: String,
        resultStatus: String
    ) -> [String: String] {
        [
            "browserReview": "controlPlan",
            "mode": mode,
            "actionKind": ClawMobileActionKind.controlBrowser.rawValue,
            "browserControlPolicy": "dry-run",
            "policyDiagnostic": "dry-run",
            "retryableReason": "enable-browser-control",
            "browserControlRequested": "true",
            "openInBrowser": "true",
            "openAttempted": "false",
            "targetURLPresent": "true",
            "searchQueryPresent": "true",
            "localHTMLInput": "false",
            "networkFetchAttempted": "false",
            "networkFetchSucceeded": "false",
            "networkBlocked": "false",
            "networkPolicyDiagnostic": "not-requested",
            "redirectPolicyChecked": "false",
            "redirectCount": "0",
            "redirectBlocked": "false",
            "redirectLimitExceeded": "false",
            "appAllowlistEnforced": "false",
            "hostAllowlistEnforced": "false",
            "appPolicyChecked": "false",
            "hostPolicyChecked": "false",
            "executed": "false",
            "timedOut": "false",
            "resultStatus": resultStatus,
            "safetyFlags": "metadata-only,tool-arguments-omitted,url-omitted,search-query-omitted,page-content-omitted,form-fields-omitted,candidate-labels-omitted,artifact-payload-not-read"
        ]
    }

    private static func fileChangeReviewMetadata() -> [String: String] {
        [
            "fileChangeReview": "workspaceWrite",
            "mode": "workspace-write",
            "actionKind": ClawMobileActionKind.manageFiles.rawValue,
            "workspacePolicy": "session-workspace-only",
            "workspaceScoped": "true",
            "pathEscapeBlocked": "false",
            "writeAttempted": "true",
            "writeSucceeded": "true",
            "createdFileCount": "1",
            "modifiedFileCount": "0",
            "deletedFileCount": "0",
            "requestedPathPresent": "true",
            "writeTextPresent": "true",
            "rawPathOmitted": "true",
            "contentOmitted": "true",
            "diffOmitted": "true",
            "resultStatus": "succeeded",
            "filePolicyDiagnostic": "write-succeeded",
            "fileRetryableReason": "none",
            "policyChecked": "true",
            "workspacePolicyChecked": "true",
            "pathPolicyChecked": "true",
            "safetyFlags": "metadata-only,tool-arguments-omitted,raw-path-omitted,workspace-path-omitted,file-content-omitted,diff-content-omitted,artifact-payload-not-read,session-workspace-only"
        ]
    }

    private static func shellCommandSafetyMetadata() -> [String: String] {
        [
            "shellReview": "commandSafety",
            "mode": "shell-policy-blocked",
            "actionKind": ClawMobileActionKind.runShellCommand.rawValue,
            "shellPolicy": "dry-run",
            "structuredCommandPresent": "true",
            "commandParsed": "true",
            "allowlistConfigured": "false",
            "allowlistMatched": "false",
            "executionAttempted": "false",
            "executed": "false",
            "timedOut": "false",
            "exitCodePresent": "false",
            "exitCodeZero": "false",
            "stdoutPresent": "false",
            "stderrPresent": "false",
            "commandOmitted": "true",
            "stdoutOmitted": "true",
            "stderrOmitted": "true",
            "cwdOmitted": "true",
            "resultStatus": "failed",
            "shellPolicyDiagnostic": "dry-run",
            "shellRetryableReason": "enable-shell",
            "policyChecked": "true",
            "binaryAllowlistChecked": "false",
            "structuredCommandChecked": "true",
            "safetyFlags": "metadata-only,structured-arguments-only,tool-arguments-omitted,command-omitted,stdout-omitted,stderr-omitted,cwd-omitted,shell-allowlist-enforced,dry-run-only,no-command-executed,artifact-payload-not-read"
        ]
    }

    private static func deliverySafetyMetadata(
        for actionKind: ClawMobileActionKind,
        mode: String,
        targetKind: String,
        finalSubmitRequiresApproval: Bool,
        userApprovalRequired: Bool,
        draftBodyOmitted: Bool,
        pasteTextOmitted: Bool,
        submitBlocked: Bool,
        allowedKeyCount: Int,
        blockedKeyCount: Int,
        blockedSubmitKeyCount: Int
    ) -> [String: String] {
        var safetyFlags = [
            "metadata-only",
            "final-submit-gated",
            "user-approval-required",
            "tool-arguments-omitted",
            "artifact-payload-not-read"
        ]
        if draftBodyOmitted {
            safetyFlags.append("draft-body-omitted")
        }
        if pasteTextOmitted {
            safetyFlags.append("paste-text-omitted")
        }
        let desktopPolicy = deliveryDesktopPolicyDiagnostics(
            actionKind: actionKind,
            mode: mode,
            submitBlocked: submitBlocked,
            blockedKeyCount: blockedKeyCount,
            blockedSubmitKeyCount: blockedSubmitKeyCount
        )
        return [
            "deliveryReview": "finalSubmitGate",
            "mode": mode,
            "actionKind": actionKind.rawValue,
            "targetKind": targetKind,
            "desktopPolicyDiagnostic": desktopPolicy.diagnostic,
            "desktopRetryableReason": desktopPolicy.retryableReason,
            "automationAttempted": String(desktopPolicy.automationAttempted),
            "appPolicyChecked": String(desktopPolicy.appPolicyChecked),
            "keyPolicyChecked": String(desktopPolicy.keyPolicyChecked),
            "finalSubmitRequiresApproval": String(finalSubmitRequiresApproval),
            "userApprovalRequired": String(userApprovalRequired),
            "draftBodyOmitted": String(draftBodyOmitted),
            "pasteTextOmitted": String(pasteTextOmitted),
            "submitBlocked": String(submitBlocked),
            "allowedKeyCount": String(allowedKeyCount),
            "blockedKeyCount": String(blockedKeyCount),
            "blockedSubmitKeyCount": String(blockedSubmitKeyCount),
            "safetyFlags": safetyFlags.joined(separator: ",")
        ]
    }

    private static func deliveryDesktopPolicyDiagnostics(
        actionKind: ClawMobileActionKind,
        mode: String,
        submitBlocked: Bool,
        blockedKeyCount: Int,
        blockedSubmitKeyCount: Int
    ) -> (diagnostic: String, retryableReason: String, automationAttempted: Bool, appPolicyChecked: Bool, keyPolicyChecked: Bool) {
        guard actionKind == .operateDesktopApp else {
            return ("not-requested", "none", false, false, false)
        }
        let keyPolicyChecked = blockedKeyCount > 0
        switch mode {
        case "desktop-control-dry-run":
            return ("dry-run", "enable-desktop-control", false, false, keyPolicyChecked)
        case "desktop-control-unavailable":
            return ("platform-unavailable", "requires-macos", false, false, keyPolicyChecked)
        case "desktop-control-policy-blocked":
            return ("app-blocked", "allow-desktop-app", false, true, keyPolicyChecked)
        case "desktop-control-failed":
            return ("automation-failed", "automation-failed", true, true, true)
        case "desktop-control-paused", "desktop-control-completed":
            if submitBlocked || blockedSubmitKeyCount > 0 {
                return ("key-blocked", "user-final-submit", true, true, true)
            }
            return ("automation-attempted", "none", true, true, true)
        default:
            return ("not-requested", "none", false, false, keyPolicyChecked)
        }
    }
}

enum ClawGatewayLiveClient {
    static func makeRequest(
        task: ClawMobileTask,
        profile: ClawGatewayProfile,
        envelopeJSON: String,
        rawToken: String = "",
        sessionID: UUID? = nil
    ) -> ClawGatewayLiveRequest {
        let endpoint = profile.endpoint
        let isWebSocket = ClawGatewayConfiguration.validatedEndpoint(endpoint) != nil
        let hasToken = ClawGatewayConfiguration.isValidToken(rawToken) &&
            profile.tokenFingerprint != "unset" && ClawMobileBridge.tokenFingerprint(for: rawToken) == profile.tokenFingerprint
        let canAttemptLive = endpoint.isEmpty == false && isWebSocket && hasToken
        let preflight: String
        if endpoint.isEmpty {
            preflight = "未配置桌面 Gateway endpoint。"
        } else if isWebSocket == false {
            preflight = "Gateway endpoint 必须为 WSS 或 loopback ws://，且不含账号、query 或 fragment。"
        } else if hasToken == false {
            preflight = "缺少配对 token，只能生成请求预览。"
        } else {
            preflight = "Live Gateway 请求已准备，等待桌面端接受任务并推送事件。"
        }

        var headers = [
            "X-Claw-Device": profile.deviceName,
            "X-Claw-Schema": "claw.computer.control.v1",
            "X-Claw-Token-Fingerprint": profile.tokenFingerprint
        ]
        if canAttemptLive {
            headers["Authorization"] = "Bearer \(rawToken)"
        }

        return ClawGatewayLiveRequest(
            endpoint: endpoint,
            tokenFingerprint: profile.tokenFingerprint,
            headers: headers,
            bodyBytes: envelopeJSON.utf8.count,
            taskID: task.id,
            sessionID: sessionID,
            command: task.command,
            actionCount: task.actions.count,
            canAttemptLive: canAttemptLive,
            preflightMessage: preflight
        )
    }

    static func liveRequestPreparedEvent(
        task: ClawMobileTask,
        sessionID: UUID,
        request: ClawGatewayLiveRequest,
        sequence: Int
    ) -> ClawGatewayEvent {
        return ClawGatewayEvent(
            sessionID: sessionID,
            taskID: task.id,
            sequence: sequence,
            kind: .liveRequestPrepared,
            summary: "\(request.preflightMessage) endpoint=\(ClawGatewayLiveRequest.safeEndpointDisplay(request.endpoint)) actions=\(request.actionCount) bytes=\(request.bodyBytes)"
        )
    }

    static func liveTransportProgressEvent(
        taskID: UUID,
        sessionID: UUID,
        sequence: Int,
        attempt: Int,
        reconnectCount: Int,
        pingStatus: String,
        transportErrorSummary: String? = nil,
        willRetry: Bool = false
    ) -> ClawGatewayEvent {
        var parts = [
            willRetry ? "Live Gateway WebSocket 将重连。" : "Live Gateway WebSocket 已连接，等待桌面端事件。",
            "attempt=\(attempt)",
            "reconnect=\(reconnectCount)",
            "ping=\(pingStatus)"
        ]
        if let transportErrorSummary {
            parts.append("transportError=\(transportErrorSummary)")
        }
        if willRetry {
            parts.append("willRetry=true")
        }
        return ClawGatewayEvent(
            sessionID: sessionID,
            taskID: taskID,
            sequence: sequence,
            kind: .gatewayConnected,
            summary: parts.joined(separator: " ")
        )
    }

    static func fallbackEvent(
        task: ClawMobileTask,
        sessionID: UUID,
        reason: String,
        sequence: Int,
        transportErrorSummary: String? = nil
    ) -> ClawGatewayEvent {
        var summary = "Live Gateway 未启动：\(reason) 已切换为本地事件流模拟，方便继续审查计划。"
        if let transportErrorSummary {
            summary += " transportError=\(transportErrorSummary)"
        }
        return ClawGatewayEvent(
            sessionID: sessionID,
            taskID: task.id,
            sequence: sequence,
            kind: .fallbackUsed,
            summary: summary
        )
    }

    static func safeTransportErrorSummary(_ text: String, request: ClawGatewayLiveRequest? = nil) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeEndpoint = ClawGatewayLiveRequest.safeEndpointDisplay(request?.endpoint)
        value = ClawSensitiveTextRedactor.redacted(
            value,
            rawEndpoint: request?.endpoint,
            safeEndpoint: safeEndpoint
        )
        value = value.replacingOccurrences(of: #"\s+"#, with: "_", options: .regularExpression)
        if value.isEmpty {
            return "unknown"
        }
        if value.count > 48 {
            return String(value.prefix(48)) + "..."
        }
        return value
    }

    static func requestSummary(_ request: ClawGatewayLiveRequest, session: ClawGatewaySession) -> String {
        """
        session: \(session.id.uuidString)
        status: \(session.status.title)
        mode: \(ClawGatewayDispatchMode.liveGateway.title)
        endpoint: \(ClawGatewayLiveRequest.safeEndpointDisplay(request.endpoint))
        preflight: \(request.preflightMessage)
        actions: \(request.actionCount)
        """
    }
}

protocol ClawGatewayProbeTransport: Sendable {
    func probeTransport(
        request: ClawGatewayLiveRequest,
        timeoutNanoseconds: UInt64
    ) async throws -> ClawGatewayTransportProbeResult
}

protocol ClawGatewayTransport: Sendable {
    func streamEvents(
        request: ClawGatewayLiveRequest,
        envelopeJSON: String,
        sessionID: UUID,
        taskID: UUID
    ) -> AsyncThrowingStream<ClawGatewayWireEvent, Error>
}

struct ClawGatewayTransportRetryPolicy: Equatable, Sendable {
    var maxRetries: Int
    var retryDelayNanoseconds: UInt64
    var pingAfterConnect: Bool

    static let liveDefault = ClawGatewayTransportRetryPolicy(
        maxRetries: 1,
        retryDelayNanoseconds: 250_000_000,
        pingAfterConnect: true
    )

    var maxAttempts: Int {
        max(1, maxRetries + 1)
    }
}

private final class ClawGatewayReadinessSocketCloser: @unchecked Sendable {
    private let socket: URLSessionWebSocketTask
    private let lock = NSLock()
    private var didClose = false

    init(socket: URLSessionWebSocketTask) {
        self.socket = socket
    }

    func close(reason: URLSessionWebSocketTask.CloseCode) {
        lock.lock()
        defer { lock.unlock() }
        guard didClose == false else {
            return
        }
        didClose = true
        socket.cancel(with: reason, reason: nil)
    }
}

struct ClawGatewayWireSessionBinding {
    let taskID: UUID
    let localSessionID: UUID
    private(set) var remoteSessionID: UUID?

    init(taskID: UUID, localSessionID: UUID) {
        self.taskID = taskID
        self.localSessionID = localSessionID
    }

    mutating func normalize(_ wireEvent: ClawGatewayWireEvent) throws -> ClawGatewayWireEvent {
        let event = wireEvent.event
        guard event.taskID == taskID,
              remoteSessionID == nil || remoteSessionID == event.sessionID else {
            throw ClawGatewayTransportError.invalidEventIdentity
        }
        if let offer = wireEvent.continuationOffer,
           offer.parentTaskID != event.taskID || offer.parentSessionID != event.sessionID {
            throw ClawGatewayTransportError.invalidContinuationOffer
        }
        remoteSessionID = event.sessionID
        var localEvent = event
        localEvent.sessionID = localSessionID
        // Receipt lineage remains remote; only the event projects into the local Store session.
        return ClawGatewayWireEvent(event: localEvent, continuationOffer: wireEvent.continuationOffer)
    }
}

private final class ClawGatewayNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct URLSessionClawGatewayTransport: ClawGatewayTransport, ClawGatewayProbeTransport, ClawGatewayReadinessTransport {
    var retryPolicy: ClawGatewayTransportRetryPolicy

    init(retryPolicy: ClawGatewayTransportRetryPolicy = .liveDefault) {
        self.retryPolicy = retryPolicy
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: ClawGatewayNoRedirectDelegate(), delegateQueue: nil)
    }

    func probeTransport(
        request: ClawGatewayLiveRequest,
        timeoutNanoseconds: UInt64
    ) async throws -> ClawGatewayTransportProbeResult {
        guard request.canAttemptLive,
              let endpoint = ClawGatewayConfiguration.validatedEndpoint(request.endpoint),
              let url = URL(string: endpoint),
              ClawGatewayConfiguration.isValidAuthorizationHeader(request.headers["Authorization"]) else {
            throw ClawGatewayTransportProbeError.invalidConfiguration
        }

        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: urlRequest(for: url, request: request))
        socket.resume()
        defer {
            socket.cancel(with: .normalClosure, reason: nil)
        }

        try Task.checkCancellation()
        let startedAt = Date()
        let result = try await withThrowingTaskGroup(of: ClawGatewayTransportProbeResult.self) { group in
            group.addTask {
                try await withTaskCancellationHandler(operation: {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        socket.sendPing { error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume()
                            }
                        }
                    }
                }, onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                })
                let elapsed = max(0, Int(Date().timeIntervalSince(startedAt) * 1_000))
                return ClawGatewayTransportProbeResult(
                    pingCount: 1,
                    didSendApplicationMessage: false,
                    didCloseSocket: true,
                    latencyMilliseconds: elapsed
                )
            }
            group.addTask {
                try await Task.sleep(for: .nanoseconds(Int64(timeoutNanoseconds)))
                throw ClawGatewayTransportProbeError.timedOut
            }
            guard let first = try await group.next() else {
                throw ClawGatewayTransportProbeError.timedOut
            }
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        return result
    }

    func requestReadiness(
        request: ClawGatewayReadinessTransportRequest,
        timeoutNanoseconds: UInt64
    ) async throws -> ClawGatewayReadinessTransportResult {
        guard let endpoint = ClawGatewayConfiguration.validatedEndpoint(request.endpoint),
              let url = URL(string: endpoint),
              ClawGatewayConfiguration.isValidAuthorizationHeader(request.headers["Authorization"]) else {
            throw ClawGatewayReadinessTransportError.invalidConfiguration
        }

        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: readinessURLRequest(for: url, request: request))
        let closer = ClawGatewayReadinessSocketCloser(socket: socket)
        socket.resume()
        defer {
            closer.close(reason: .normalClosure)
        }
        try Task.checkCancellation()

        do {
            return try await withThrowingTaskGroup(of: ClawGatewayReadinessTransportResult.self) { group in
                group.addTask {
                    try await withTaskCancellationHandler(operation: {
                        let body = String(data: try request.body.encodedData(), encoding: .utf8) ?? ""
                        try await socket.send(.string(body))
                        let message = try await socket.receive()
                        let data: Data
                        switch message {
                        case .data(let payload):
                            data = payload
                        case .string(let text):
                            data = Data(text.utf8)
                        @unknown default:
                            throw ClawGatewayReadinessTransportError.invalidResponse
                        }
                        let response: ClawGatewayReadinessResponse
                        do {
                            response = try JSONDecoder.clawGateway.decode(
                                ClawGatewayReadinessResponse.self,
                                from: data
                            )
                        } catch {
                            throw ClawGatewayReadinessTransportError.invalidResponse
                        }
                        guard response.requestNonce == request.body.requestNonce else {
                            throw ClawGatewayReadinessTransportError.nonceMismatch
                        }
                        return ClawGatewayReadinessTransportResult(response: response)
                    }, onCancel: {
                        closer.close(reason: .goingAway)
                    })
                }
                group.addTask {
                    try await Task.sleep(for: .nanoseconds(Int64(timeoutNanoseconds)))
                    throw ClawGatewayReadinessTransportError.timedOut
                }
                guard let first = try await group.next() else {
                    throw ClawGatewayReadinessTransportError.timedOut
                }
                group.cancelAll()
                return first
            }
        } catch is CancellationError {
            throw ClawGatewayReadinessTransportError.cancelled
        } catch let error as ClawGatewayReadinessTransportError {
            throw error
        } catch {
            if Task.isCancelled {
                throw ClawGatewayReadinessTransportError.cancelled
            }
            throw ClawGatewayReadinessTransportError.connectionFailed
        }
    }

    func streamEvents(
        request: ClawGatewayLiveRequest,
        envelopeJSON: String,
        sessionID: UUID,
        taskID: UUID
    ) -> AsyncThrowingStream<ClawGatewayWireEvent, Error> {
        AsyncThrowingStream { continuation in
            guard request.canAttemptLive,
                  let endpoint = ClawGatewayConfiguration.validatedEndpoint(request.endpoint),
                  let url = URL(string: endpoint),
                  ClawGatewayConfiguration.isValidAuthorizationHeader(request.headers["Authorization"]) else {
                continuation.finish(throwing: ClawGatewayTransportError.invalidEndpoint(request.endpoint))
                return
            }
            let isContinuationTask = envelopeJSON.data(using: .utf8).flatMap { data in
                try? JSONDecoder.clawGateway.decode(ClawMobileEnvelope.self, from: data)
            }?.task.continuationLineage != nil
            let maxAttempts = isContinuationTask ? 1 : retryPolicy.maxAttempts

            let task = Task {
                let session = makeSession()
                defer { session.invalidateAndCancel() }
                var nextSequence = 2
                var attempt = 1
                do {
                    while attempt <= maxAttempts, Task.isCancelled == false {
                        var receivedDesktopEvent = false
                        var identity = ClawGatewayWireSessionBinding(taskID: taskID, localSessionID: sessionID)
                        let socket = session.webSocketTask(with: urlRequest(for: url, request: request))
                        do {
                            socket.resume()
                            try await socket.send(.string(envelopeJSON))

                            let pingStatus = await pingStatus(for: socket, policy: retryPolicy)
                            continuation.yield(ClawGatewayWireEvent(event:
                                ClawGatewayLiveClient.liveTransportProgressEvent(
                                    taskID: taskID,
                                    sessionID: sessionID,
                                    sequence: nextSequence,
                                    attempt: attempt,
                                    reconnectCount: attempt - 1,
                                    pingStatus: pingStatus
                                )
                            ))
                            nextSequence += 1

                            while Task.isCancelled == false {
                                let message = try await socket.receive()
                                let data: Data
                                switch message {
                                case .data(let payload):
                                    data = payload
                                case .string(let text):
                                    data = Data(text.utf8)
                                @unknown default:
                                    continue
                                }
                                // Any desktop payload ends the pre-response retry window, including invalid identity.
                                receivedDesktopEvent = true
                                let decoded = try JSONDecoder.clawGateway.decode(ClawGatewayWireEvent.self, from: data)
                                let normalized = try identity.normalize(decoded)
                                var event = normalized.event
                                if event.sequence <= 0 {
                                    event.sequence = nextSequence
                                    nextSequence += 1
                                } else {
                                    nextSequence = max(nextSequence, event.sequence + 1)
                                }
                                continuation.yield(ClawGatewayWireEvent(
                                    event: event,
                                    continuationOffer: normalized.continuationOffer
                                ))
                                if event.kind == .sessionCompleted {
                                    socket.cancel(with: .normalClosure, reason: nil)
                                    continuation.finish()
                                    return
                                }
                            }
                            socket.cancel(with: .goingAway, reason: nil)
                            continuation.finish()
                            return
                        } catch {
                            socket.cancel(with: .goingAway, reason: nil)
                            let canRetry = attempt < maxAttempts && receivedDesktopEvent == false
                            if canRetry {
                                attempt += 1
                                continuation.yield(ClawGatewayWireEvent(event:
                                    ClawGatewayLiveClient.liveTransportProgressEvent(
                                        taskID: taskID,
                                        sessionID: sessionID,
                                        sequence: nextSequence,
                                        attempt: attempt,
                                        reconnectCount: attempt - 1,
                                        pingStatus: "skipped",
                                        transportErrorSummary: "live_transport_retry",
                                        willRetry: true
                                    )
                                ))
                                nextSequence += 1
                                try await Task.sleep(for: .nanoseconds(Int64(retryPolicy.retryDelayNanoseconds)))
                                continue
                            }
                            throw error
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func urlRequest(for url: URL, request: ClawGatewayLiveRequest) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }

    private func readinessURLRequest(
        for url: URL,
        request: ClawGatewayReadinessTransportRequest
    ) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }

    private func pingStatus(
        for socket: URLSessionWebSocketTask,
        policy: ClawGatewayTransportRetryPolicy
    ) async -> String {
        guard policy.pingAfterConnect else {
            return "skipped"
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            return "ok"
        } catch {
            return "failed"
        }
    }
}

enum ClawGatewayTransportError: LocalizedError {
    case invalidEndpoint(String)
    case invalidContinuationOffer
    case invalidEventIdentity

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Invalid Claw Gateway endpoint"
        case .invalidContinuationOffer:
            return "Invalid continuation offer identity"
        case .invalidEventIdentity:
            return "Invalid Gateway event identity"
        }
    }
}

enum ClawGatewayTransportProbeError: Error, Equatable, Sendable {
    case invalidConfiguration
    case connectionFailed
    case pingFailed
    case timedOut
    case cancelled

    var diagnostic: String {
        switch self {
        case .invalidConfiguration:
            return "probe_not_configured"
        case .connectionFailed:
            return "probe_connection_failed"
        case .pingFailed:
            return "probe_ping_failed"
        case .timedOut:
            return "probe_timeout"
        case .cancelled:
            return "probe_cancelled"
        }
    }
}

extension JSONDecoder {
    static var clawGateway: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum ClawGatewayEventStream {
    static func makePreparedSession(
        task: ClawMobileTask,
        profile: ClawGatewayProfile,
        mode: ClawGatewayDispatchMode
    ) -> ClawGatewaySession {
        ClawGatewaySession(
            taskID: task.id,
            command: task.command,
            channel: "iOS Controller -> \(mode.title)",
            workspace: "~/ClawWorkspace",
            status: .prepared,
            results: [],
            auditTrail: [
                "session.prepared source=Claw Controller gateway=\(profile.endpoint)",
                "task.riskScore=\(task.riskScore) approvals=\(task.approvalCount) sensitive=\(task.sensitiveActionCount)",
                "dispatch.mode=\(mode.rawValue) token=\(profile.tokenFingerprint)"
            ]
        )
    }

    static func sessionPreparedEvent(
        task: ClawMobileTask,
        sessionID: UUID,
        mode: ClawGatewayDispatchMode
    ) -> ClawGatewayEvent {
        ClawGatewayEvent(
            sessionID: sessionID,
            taskID: task.id,
            sequence: 0,
            kind: .sessionPrepared,
            summary: "Claw session 已创建，模式 \(mode.title)，等待 Gateway 事件。"
        )
    }

    static func simulatedEvents(
        task: ClawMobileTask,
        profile: ClawGatewayProfile,
        sessionID: UUID,
        startingSequence: Int
    ) -> [ClawGatewayEvent] {
        var sequence = startingSequence
        var events: [ClawGatewayEvent] = [
            ClawGatewayEvent(
                sessionID: sessionID,
                taskID: task.id,
                sequence: sequence,
                kind: .gatewayConnected,
                summary: "模拟 Gateway 已接收任务，安全模式 \(profile.securityMode.title)，workspace=~/ClawWorkspace。"
            )
        ]
        sequence += 1

        events.append(
            ClawGatewayEvent(
                sessionID: sessionID,
                taskID: task.id,
                sequence: sequence,
                kind: .artifactStored,
                summary: "保存 Gateway 能力快照 artifact。",
                artifacts: [ClawGatewaySimulator.capabilitySnapshotArtifact(for: profile)]
            )
        )
        sequence += 1

        for (index, action) in task.actions.enumerated() {
            let result = ClawGatewaySimulator.makeResult(
                for: action,
                index: index,
                allowedActionKinds: profile.allowedActionKinds
            )
            events.append(
                ClawGatewayEvent(
                    sessionID: sessionID,
                    taskID: task.id,
                    sequence: sequence,
                    kind: .actionStarted,
                    actionID: action.id,
                    actionKind: action.kind,
                    actionTitle: action.title,
                    resultStatus: .running,
                    summary: "开始执行：\(action.title)。"
                )
            )
            sequence += 1

            if result.artifacts.isEmpty == false {
                events.append(
                    ClawGatewayEvent(
                        sessionID: sessionID,
                        taskID: task.id,
                        sequence: sequence,
                        kind: .artifactStored,
                        actionID: action.id,
                        actionKind: action.kind,
                        actionTitle: action.title,
                        resultStatus: .running,
                        summary: "保存 \(result.artifacts.count) 个 artifact。",
                        artifacts: result.artifacts
                    )
                )
                sequence += 1
            }

            events.append(
                ClawGatewayEvent(
                    sessionID: sessionID,
                    taskID: task.id,
                    sequence: sequence,
                    kind: eventKind(for: result.status),
                    actionID: action.id,
                    actionKind: action.kind,
                    actionTitle: action.title,
                    resultStatus: result.status,
                    summary: result.summary,
                    isRetryable: result.isRetryable,
                    retryCount: result.retryCount
                )
            )
            sequence += 1
        }

        events.append(
            ClawGatewayEvent(
                sessionID: sessionID,
                taskID: task.id,
                sequence: sequence,
                kind: .sessionCompleted,
                summary: "Gateway 事件流结束，控制端已汇总结果。"
            )
        )
        return events
    }

    static func apply(
        event: ClawGatewayEvent,
        to session: ClawGatewaySession
    ) -> ClawGatewaySession {
        var updated = session
        updated.updatedAt = event.createdAt

        switch event.kind {
        case .sessionPrepared:
            updated.status = .prepared
            updated.auditTrail.append("event.\(event.sequence) sessionPrepared \(event.summary)")
        case .liveRequestPrepared:
            updated.status = .running
            updated.auditTrail.append("event.\(event.sequence) liveRequestPrepared \(event.summary)")
        case .gatewayConnected:
            updated.status = .running
            updated.auditTrail.append("event.\(event.sequence) gatewayConnected \(event.summary)")
        case .actionStarted:
            upsertResult(from: event, in: &updated, fallbackStatus: .running, finished: false)
        case .artifactStored:
            if event.actionID == nil || event.actionKind == nil || event.actionTitle == nil {
                mergeSessionArtifacts(from: event, in: &updated)
            } else {
                upsertResult(from: event, in: &updated, fallbackStatus: .running, finished: false)
            }
        case .actionCompleted, .actionFailed, .approvalRequested, .actionSkipped:
            upsertResult(from: event, in: &updated, fallbackStatus: event.resultStatus ?? .succeeded, finished: true)
        case .sessionCompleted:
            updated.status = event.resultStatus == .failed ? .needsAttention : finalStatus(for: updated.results)
            updated.auditTrail.append("event.\(event.sequence) sessionCompleted \(event.summary)")
        case .fallbackUsed:
            updated.status = .running
            updated.auditTrail.append("event.\(event.sequence) fallbackUsed \(event.summary)")
        }

        return updated
    }

    static func eventSummary(
        for session: ClawGatewaySession,
        latestEvent: ClawGatewayEvent?
    ) -> String {
        """
        session: \(session.id.uuidString)
        status: \(session.status.title)
        latestEvent: \(latestEvent?.kind.title ?? "无")
        summary: \(latestEvent?.summary ?? "等待 Gateway 事件。")
        results: \(session.succeededCount) succeeded / \(session.failedCount) failed / \(session.retryableCount) retryable
        artifacts: \(session.artifactCount)
        """
    }

    private static func eventKind(for status: ClawGatewayActionResultStatus) -> ClawGatewayEventKind {
        switch status {
        case .pending, .running:
            return .actionStarted
        case .succeeded:
            return .actionCompleted
        case .failed:
            return .actionFailed
        case .skipped:
            return .actionSkipped
        case .waitingForApproval:
            return .approvalRequested
        }
    }

    private static func upsertResult(
        from event: ClawGatewayEvent,
        in session: inout ClawGatewaySession,
        fallbackStatus: ClawGatewayActionResultStatus,
        finished: Bool
    ) {
        guard let actionID = event.actionID,
              let actionKind = event.actionKind,
              let actionTitle = event.actionTitle else {
            return
        }

        let status = event.resultStatus ?? fallbackStatus
        let finishedAt = finished ? event.createdAt : nil
        if let index = session.results.firstIndex(where: { $0.actionID == actionID }) {
            session.results[index].status = status
            session.results[index].summary = event.summary
            session.results[index].artifacts = mergedArtifacts(
                session.results[index].artifacts,
                event.artifacts
            )
            session.results[index].isRetryable = event.isRetryable
            session.results[index].retryCount = event.retryCount
            session.results[index].finishedAt = finishedAt
        } else {
            session.results.append(
                ClawGatewayActionResult(
                    actionID: actionID,
                    actionKind: actionKind,
                    actionTitle: actionTitle,
                    status: status,
                    summary: event.summary,
                    artifacts: event.artifacts,
                    isRetryable: event.isRetryable,
                    retryCount: event.retryCount,
                    startedAt: event.createdAt,
                    finishedAt: finishedAt
                )
            )
        }
    }

    private static func mergeSessionArtifacts(
        from event: ClawGatewayEvent,
        in session: inout ClawGatewaySession
    ) {
        session.sessionArtifacts = mergedArtifacts(session.sessionArtifacts, event.artifacts)
        if event.artifacts.isEmpty {
            session.auditTrail.append("event.\(event.sequence) artifactStored session-level no artifacts")
        } else {
            let titles = event.artifacts.map(\.title).joined(separator: ",")
            session.auditTrail.append("event.\(event.sequence) artifactStored session-level \(event.artifacts.count) artifact(s) \(titles)")
        }
    }

    private static func mergedArtifacts(
        _ existing: [ClawGatewayArtifact],
        _ incoming: [ClawGatewayArtifact]
    ) -> [ClawGatewayArtifact] {
        var merged = existing
        for artifact in incoming {
            if merged.contains(where: { $0.reference == artifact.reference }) == false {
                merged.append(artifact)
            }
        }
        return merged
    }

    private static func finalStatus(for results: [ClawGatewayActionResult]) -> ClawGatewaySessionStatus {
        if results.contains(where: { $0.status == .skipped }) {
            return .blocked
        }
        if results.contains(where: { $0.status == .failed || $0.status == .waitingForApproval }) {
            return .needsAttention
        }
        return .completed
    }
}

struct LocalClawAgentRuntime {
    func generate(
        prompt: String,
        skill: ClawSkill?,
        model: LocalClawModel,
        validation: ArtifactValidationResult
    ) -> String {
        let taskTitle = skill?.title ?? "电脑任务规划"
        let categoryTitle = skill?.category.title ?? "通用电脑操作"
        let runtimeState = validation.canRunRealWeights ? "REAL_READY" : "SIM_ONLY"

        return """
        [\(runtimeState)] \(model.name) 不会下载真实权重，以下是模拟端侧规划输出。

        任务：\(taskTitle)（\(categoryTitle)）
        处理建议：
        1. 识别目标应用、输入来源、输出格式、成功条件和失败回滚点。
        2. 把浏览器、文件、Shell、桌面 App 和消息发送拆成可审批动作。
        3. 生成可交给 Claw Gateway 的结构化任务，并保留截图、命令和文件变更审计。

        针对输入「\(prompt)」，建议先形成可检查的执行计划，再由用户批准高风险电脑动作。真实 runtime 接入后，应优先在本机推理，不把屏幕、文件或账号上下文上传到外部服务。
        """
    }
}

extension ClawStore {
    static let defaultModel = LocalClawModel(
        name: "Claw Local Agent 1.5B",
        family: "Local Agent",
        parameterCount: "1.5B",
        quantization: "4-bit",
        contextLength: 8192,
        sizeOnDisk: "待导入",
        memoryFootprint: "约 1.8 GB",
        installState: .placeholder,
        summary: "本地 Agent 权重暂未导入；当前启用 UI、规划器、网关 payload 和模拟电脑操作推理。",
        supportedTasks: ClawCapabilityCategory.allCases,
        artifactManifest: ModelArtifactManifest(
            modelFileName: "claw-local-agent-q4.mlmodelc",
            tokenizerFileName: "claw-tokenizer.model",
            fileFormat: "Core ML compiled package",
            storageDirectory: "Application Support/ClawLocalModels",
            expectedSHA256: "manual-import-required",
            allowsNetworkDownload: false,
            importInstruction: "后续把转换好的本地 Agent Core ML 包和 tokenizer 通过 Files 手动导入；当前版本不会下载模型。"
        )
    )

    static let initialMessages: [ChatMessage] = [
        ChatMessage(
            role: .system,
            text: "Claw 以本地/自托管电脑智能体为目标 runtime。当前模型留空，真实权重未安装，所有回答均为模拟规划结果。"
        ),
        ChatMessage(
            role: .assistant,
            text: "选择一个电脑能力，描述要接管电脑完成的任务，我会生成可审批的浏览器、文件、Shell、桌面 App 和消息发送计划。"
        )
    ]

    static let defaultSkills: [ClawSkill] = [
        ClawSkill(
            title: "浏览器研究",
            subtitle: "打开网页、搜索资料、跨标签提取信息并整理结果",
            category: .browser,
            promptTemplate: "请把目标拆成浏览器操作步骤：搜索、打开页面、提取数据、引用来源、输出表格。",
            icon: "safari.fill",
            popularity: 96,
            runCount: 25300,
            recommendedInputs: ["打开浏览器搜索三个竞品的价格和功能，整理成表格"]
        ),
        ClawSkill(
            title: "文件管家",
            subtitle: "在授权目录内查找、重命名、移动、导出和归档文件",
            category: .files,
            promptTemplate: "请列出文件操作计划：目标目录、匹配规则、写入动作、回滚方案和审计摘要。",
            icon: "folder.fill",
            popularity: 91,
            runCount: 18700,
            recommendedInputs: ["把下载目录里的发票 PDF 按月份归档，并生成清单"]
        ),
        ClawSkill(
            title: "邮件与消息",
            subtitle: "整理收件箱、草拟回复、发送 Slack/IM 消息并等待确认",
            category: .communications,
            promptTemplate: "请生成消息处理计划：读取范围、候选回复、确认点、禁止静默发送的动作。",
            icon: "envelope.fill",
            popularity: 88,
            runCount: 14200,
            recommendedInputs: ["阅读今天的未读邮件，标出需要我回复的三封并起草回复"]
        ),
        ClawSkill(
            title: "表单录入",
            subtitle: "根据源数据打开后台系统、填表、校验字段并提交前等待确认",
            category: .dataEntry,
            promptTemplate: "请生成表单自动化计划：字段映射、校验规则、截图确认和提交审批。",
            icon: "rectangle.and.pencil.and.ellipsis",
            popularity: 82,
            runCount: 11600,
            recommendedInputs: ["把 CSV 里的客户信息录入后台系统，提交前让我确认"]
        ),
        ClawSkill(
            title: "代码与脚本",
            subtitle: "在受控目录运行命令、修复脚本、执行测试并回传输出",
            category: .scripts,
            promptTemplate: "请生成受控 Shell 计划：命令列表、工作目录、预期输出、危险命令拦截。",
            icon: "terminal.fill",
            popularity: 77,
            runCount: 9300,
            recommendedInputs: ["在项目目录运行测试，失败时定位原因并给出补丁建议"]
        ),
        ClawSkill(
            title: "安全审计",
            subtitle: "审查网关权限、外网暴露、凭证、命令白名单和高风险动作",
            category: .security,
            promptTemplate: "请生成 Agent 安全审计清单：网络暴露、token、凭证、目录权限、工具调用和审批策略。",
            icon: "lock.shield.fill",
            popularity: 74,
            runCount: 8700,
            recommendedInputs: ["检查我的 Claw Gateway 配置是否有外网暴露和过宽权限"]
        )
    ]

    nonisolated static let defaultDocuments: [WorkspaceContext] = [
        WorkspaceContext(
            title: "桌面接管 Playbook",
            type: "Runbook",
            updatedAt: Date(timeIntervalSinceNow: -3600 * 3),
            summary: "定义浏览器、文件、Shell、桌面 App 的审批和回滚策略。",
            riskLevel: 4
        ),
        WorkspaceContext(
            title: "Claw Gateway 权限清单",
            type: "Policy",
            updatedAt: Date(timeIntervalSinceNow: -3600 * 26),
            summary: "记录可访问目录、命令白名单、网络入口和 token 指纹。",
            riskLevel: 5
        ),
        WorkspaceContext(
            title: "自动化任务样例",
            type: "Examples",
            updatedAt: Date(timeIntervalSinceNow: -3600 * 48),
            summary: "包含网页研究、收件箱整理、文件归档和脚本测试流程。",
            riskLevel: 3
        )
    ]

    nonisolated static let defaultClawGatewayProfile = ClawGatewayProfile(
        endpoint: "",
        deviceName: "Claw Controller iPhone",
        securityMode: .mutualApproval,
        tokenFingerprint: "unset",
        allowedActionKinds: [
            .analyzeLocalContext,
            .requestPermission,
            .runAgentLoop,
            .observeScreen,
            .controlBrowser,
            .operateDesktopApp,
            .manageFiles,
            .runShellCommand,
            .extractData,
            .readContacts,
            .composeMessage,
            .composeEmail,
            .createReminder,
            .scheduleNotification,
            .openExternalURL,
            .runShortcut,
            .speechCapture,
            .backgroundRefresh,
            .desktopHandoff,
            .auditLog
        ],
        requiresApprovalForSensitiveData: true,
        auditEnabled: true
    )

    nonisolated static let defaultPhoneAgentCapabilities: [PhoneAgentCapability] = [
        PhoneAgentCapability(
            title: "本 App 内任务规划",
            summary: "LLM 拆解指令、生成电脑操作计划、审批点和审计记录。",
            permissionName: "无需额外系统权限",
            framework: "Foundation / SwiftUI",
            surface: .clawRuntime,
            permissionState: .configured,
            runMode: .automaticInsideApp,
            canRead: true,
            canWrite: true,
            examples: ["桌面任务规划", "审批清单", "本地执行日志"],
            limitation: "只能处理用户输入和网关回传的数据，不能直接读取电脑屏幕或其他 App 私有内容。",
            appleReference: "https://developer.apple.com/documentation/foundation"
        ),
        PhoneAgentCapability(
            title: "Siri 与快捷指令入口",
            summary: "把 Claw 控制台动作暴露给 Siri、Shortcuts、Spotlight 和系统建议。",
            permissionName: "App Intents / App Shortcuts",
            framework: "AppIntents",
            surface: .appIntents,
            permissionState: .configured,
            runMode: .shortcutOrSiri,
            canRead: false,
            canWrite: true,
            examples: ["生成电脑接管计划", "把任务交给 Claw Gateway"],
            limitation: "App Intents 暴露的是本 App 能力，不等于获得控制其他 App 的通用权限。",
            appleReference: "https://developer.apple.com/documentation/appintents"
        ),
        PhoneAgentCapability(
            title: "语音指令输入",
            summary: "把用户语音转成 Claw 电脑操作指令，交给本地规划器或 Agent runtime。",
            permissionName: "Microphone / Speech Recognition",
            framework: "AVFAudio / Speech",
            surface: .siriKit,
            permissionState: .needsUserGrant,
            runMode: .automaticWithPermission,
            canRead: true,
            canWrite: false,
            examples: ["语音下达电脑任务", "口述浏览器研究目标"],
            limitation: "这是 App 自己的语音入口，不是替代系统 Siri；语音识别和麦克风都需要用户授权。",
            appleReference: "https://developer.apple.com/documentation/speech"
        ),
        PhoneAgentCapability(
            title: "通讯录匹配",
            summary: "在用户授权后读取联系人，用于确认收件人、邮件地址和协作频道。",
            permissionName: "Contacts",
            framework: "Contacts",
            surface: .systemFramework,
            permissionState: .needsUserGrant,
            runMode: .automaticWithPermission,
            canRead: true,
            canWrite: false,
            examples: ["补全邮件地址", "确认 Slack/IM 收件人"],
            limitation: "需要用户授权，不能读取第三方 App 好友列表。",
            appleReference: "https://developer.apple.com/documentation/contacts"
        ),
        PhoneAgentCapability(
            title: "短信草稿",
            summary: "创建短信/iMessage 撰写界面，把内容填好后由用户点发送。",
            permissionName: "MessageUI",
            framework: "MessageUI",
            surface: .composeController,
            permissionState: .limited,
            runMode: .needsUserConfirmation,
            canRead: false,
            canWrite: true,
            examples: ["给团队发送任务结果", "通知用户回到电脑审批"],
            limitation: "普通 App 不能静默发送短信，也不能读取 Messages 收件箱。",
            appleReference: "https://developer.apple.com/documentation/messageui/mfmessagecomposeviewcontroller"
        ),
        PhoneAgentCapability(
            title: "邮件草稿",
            summary: "生成邮件正文和附件草稿，用户确认后发送。",
            permissionName: "MessageUI",
            framework: "MessageUI",
            surface: .composeController,
            permissionState: .limited,
            runMode: .needsUserConfirmation,
            canRead: false,
            canWrite: true,
            examples: ["发送研究结果", "发送任务执行摘要"],
            limitation: "发送动作在系统 compose 界面中完成，不能后台静默发送用户邮件。",
            appleReference: "https://developer.apple.com/documentation/messageui/mfmailcomposeviewcontroller"
        ),
        PhoneAgentCapability(
            title: "日历与提醒",
            summary: "授权后创建会议、检查点、任务截止时间和继续审批提醒。",
            permissionName: "Calendar / Reminders",
            framework: "EventKit",
            surface: .systemFramework,
            permissionState: .needsUserGrant,
            runMode: .automaticWithPermission,
            canRead: true,
            canWrite: true,
            examples: ["明天 10 点检查任务结果", "网关审批提醒"],
            limitation: "只能访问授权范围内的日历/提醒；系统可能要求用户选择访问级别。",
            appleReference: "https://developer.apple.com/documentation/eventkit"
        ),
        PhoneAgentCapability(
            title: "通知提醒",
            summary: "授权后发送本地通知，提醒用户审核、确认或继续自动化流程。",
            permissionName: "Notifications",
            framework: "UserNotifications",
            surface: .systemFramework,
            permissionState: .needsUserGrant,
            runMode: .automaticWithPermission,
            canRead: false,
            canWrite: true,
            examples: ["发送前确认", "高风险 Shell 审批"],
            limitation: "通知展示和打扰策略受系统设置控制。",
            appleReference: "https://developer.apple.com/documentation/usernotifications"
        ),
        PhoneAgentCapability(
            title: "后台工作",
            summary: "在系统允许的时机刷新网关任务状态、准备摘要和安排提醒。",
            permissionName: "BackgroundTasks",
            framework: "BackgroundTasks",
            surface: .backgroundTask,
            permissionState: .notRequested,
            runMode: .automaticWithPermission,
            canRead: true,
            canWrite: true,
            examples: ["定期检查网关任务", "刷新待审批队列"],
            limitation: "不能常驻运行，不能保证精确定时，执行窗口由 iOS 调度。",
            appleReference: "https://developer.apple.com/documentation/backgroundtasks"
        ),
        PhoneAgentCapability(
            title: "打开目标 App 或网页",
            summary: "通过 URL Scheme 或 Universal Links 打开目标 App 的公开入口。",
            permissionName: "UIApplication.open",
            framework: "UIKit",
            surface: .urlScheme,
            permissionState: .configured,
            runMode: .automaticWithPermission,
            canRead: false,
            canWrite: true,
            examples: ["打开网页结果", "打开 IM 草稿链接"],
            limitation: "目标 App 必须公开入口；本 App 不能确认目标 App 内部动作是否完成。",
            appleReference: "https://developer.apple.com/documentation/uikit/uiapplication/open(_:options:completionhandler:)"
        ),
        PhoneAgentCapability(
            title: "读取其他 App 消息",
            summary: "读取短信、iMessage、微信、钉钉等第三方 App 收件箱。",
            permissionName: "无公开授权",
            framework: "iOS sandbox",
            surface: .unavailable,
            permissionState: .unavailable,
            runMode: .blockedByIOS,
            canRead: false,
            canWrite: false,
            examples: ["自动读取微信消息", "监听系统短信"],
            limitation: "iOS 沙盒不允许普通 App 读取其他 App 私有数据。",
            appleReference: "https://developer.apple.com/documentation/security"
        ),
        PhoneAgentCapability(
            title: "Claw 跨软件网关",
            summary: "把 LLM 计划、屏幕观察、浏览器、文件、Shell、桌面 App 和确认点发给用户授权的桌面/自托管代理执行。",
            permissionName: "用户自建网关",
            framework: "Network",
            surface: .clawGateway,
            permissionState: .configured,
            runMode: .gatewayOnly,
            canRead: true,
            canWrite: true,
            examples: ["桌面端打开 IM", "浏览器填表", "整理外部文件", "运行测试命令"],
            limitation: "不属于 iOS 本机权限；需要用户部署、认证、审计和最小权限策略。",
            appleReference: "https://developer.apple.com/documentation/network"
        ),
        PhoneAgentCapability(
            title: "桌面屏幕观察",
            summary: "由网关采集屏幕截图、窗口标题和可访问性树，供模型判断下一步动作。",
            permissionName: "桌面端屏幕录制/辅助功能",
            framework: "Claw Gateway",
            surface: .clawGateway,
            permissionState: .configured,
            runMode: .gatewayOnly,
            canRead: true,
            canWrite: false,
            examples: ["定位按钮", "读取当前网页", "确认弹窗状态"],
            limitation: "需要桌面端显式授权屏幕录制和辅助功能；敏感窗口应由用户排除。",
            appleReference: "https://developer.apple.com/documentation/network"
        ),
        PhoneAgentCapability(
            title: "受控 Shell",
            summary: "在用户允许的目录和命令策略内执行脚本、测试、构建和数据处理。",
            permissionName: "命令白名单 / 工作目录",
            framework: "Claw Gateway",
            surface: .clawGateway,
            permissionState: .configured,
            runMode: .gatewayOnly,
            canRead: true,
            canWrite: true,
            examples: ["运行 npm test", "执行 Python 清洗脚本", "读取命令输出"],
            limitation: "Shell 是高风险能力，默认必须审批，禁止破坏性命令和越权目录。",
            appleReference: "https://developer.apple.com/documentation/network"
        ),
        PhoneAgentCapability(
            title: "桌面文件系统",
            summary: "在授权目录内查找、读取、整理、导出和上传文件。",
            permissionName: "授权目录",
            framework: "Claw Gateway",
            surface: .clawGateway,
            permissionState: .configured,
            runMode: .gatewayOnly,
            canRead: true,
            canWrite: true,
            examples: ["归档下载文件", "导出 CSV", "上传附件"],
            limitation: "默认禁止访问主目录全量内容；所有写入都需要记录 diff 或文件清单。",
            appleReference: "https://developer.apple.com/documentation/network"
        )
    ]

    static let defaultAutomationTargets: [AutomationTarget] = [
        AutomationTarget(
            appName: "Shortcuts",
            channel: .appIntent,
            actionTitle: "把电脑任务交给快捷指令",
            endpoint: "AppIntent:BuildClawTask",
            payloadPreview: "command, approvals, gatewayPayload",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "适合调用本 App 暴露的 Intent；不能静默控制任意第三方 App。"
        ),
        AutomationTarget(
            appName: "Desktop Browser",
            channel: .clawGateway,
            actionTitle: "打开浏览器并执行网页流程",
            endpoint: "ws://host:18789/browser",
            payloadPreview: "open, search, click, extract, screenshot",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "浏览器操作在桌面网关执行；高风险表单提交前必须回到手机审批。"
        ),
        AutomationTarget(
            appName: "Desktop Files",
            channel: .clawGateway,
            actionTitle: "整理授权目录内文件",
            endpoint: "ws://host:18789/files",
            payloadPreview: "find, move, rename, export, diff",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "文件写入必须限定目录并记录变更清单；默认不允许全盘访问。"
        ),
        AutomationTarget(
            appName: "Shell Runner",
            channel: .clawGateway,
            actionTitle: "运行受控命令",
            endpoint: "ws://host:18789/shell",
            payloadPreview: "cwd, command, timeout, allowlist",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "Shell 任务默认高风险，必须审批命令、目录和超时。"
        ),
        AutomationTarget(
            appName: "Mail / IM",
            channel: .shareSheet,
            actionTitle: "发送任务结果草稿",
            endpoint: "UIActivityViewController",
            payloadPreview: "result summary, attachment, recipients",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "Share Sheet 由用户确认目标 App 和发送动作。"
        ),
        AutomationTarget(
            appName: "Mobile Safari",
            channel: .universalLink,
            actionTitle: "打开移动端任务链接",
            endpoint: "https://example.com/search?q={query}",
            payloadPreview: "query, task URL",
            requiresUserConfirmation: false,
            isConfigured: false,
            limitation: "只有目标域名配置了 Universal Links 才会直达 App，否则进入浏览器。"
        ),
        AutomationTarget(
            appName: "Desktop IM",
            channel: .urlScheme,
            actionTitle: "打开草稿消息",
            endpoint: "corpchat://message?text={encoded}",
            payloadPreview: "任务结果和下一步",
            requiresUserConfirmation: false,
            isConfigured: false,
            limitation: "需要目标 App 公开 URL scheme，并在 Info.plist 登记查询白名单。"
        ),
        AutomationTarget(
            appName: "Claw Desktop Gateway",
            channel: .clawGateway,
            actionTitle: "远程执行跨软件流程",
            endpoint: "ws://host:18789",
            payloadPreview: "打开软件、粘贴摘要、导出结果",
            requiresUserConfirmation: true,
            isConfigured: true,
            limitation: "iOS 端只发送任务；真正的跨 App UI 自动化需由用户授权的 Claw 网关在远端设备执行。"
        )
    ]
}
