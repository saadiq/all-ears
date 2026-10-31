import EarsCaptureKit
import EarsCore
import EarsCoreTestSupport
import EarsDataStore
import Foundation
import Testing

@testable import EarsDaemonKit

/// `session.retry` against the chain a session resolves to
/// (``OnEndChainPolicy``), not the configured default. Sessions are seeded
/// ended on disk, so the session-end hook never runs, and every case stops
/// short of spawning a stage.
@Suite("EarsDaemon session.retry")
struct EarsDaemonRetryTests {
  private let sessionID = "3db61b03-aaaa-bbbb-cccc-ddddeeeeffff"

  private func makeDaemon(
    configured: [OnEndStage], trigger: TriggerKind, declared: [String]?
  ) async throws -> (daemon: EarsDaemon, dataRoot: URL) {
    let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "EarsDaemonRetryTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
    try SessionStore.write(
      Session(
        id: sessionID,
        title: "Matt Silva",
        state: .ended,
        started: Instant(secondsSinceEpoch: 1_000),
        ended: Instant(secondsSinceEpoch: 2_000),
        sources: [SourceID("mic")],
        trigger: trigger,
        onEndStages: declared),
      dataRoot: dataRoot)
    let daemon = try EarsDaemon(
      configuration: EarsDaemonConfiguration(
        sources: [],
        dataRoot: dataRoot,
        socketPath: "/tmp/ears-retry-\(UUID().uuidString).sock",
        onEndStages: configured),
      backendFactory: { SyntheticCaptureBackend(source: $0.id, buffers: []) },
      clock: ManualClock(Instant(secondsSinceEpoch: 3_000)))
    try await daemon.start()
    return (daemon, dataRoot)
  }

  @Test("a session that declared its chain retries even when the configured default is empty")
  func declaredChainOutlivesEmptyDefault() async throws {
    let (daemon, dataRoot) = try await makeDaemon(
      configured: [], trigger: .manual, declared: ["transcribe", "cleanup"])
    defer { try? FileManager.default.removeItem(at: dataRoot) }

    // A missing input fails inside the chain, proving the chain was entered.
    let retried = try await daemon.retrySession(
      SessionRetryParams(session: sessionID, from: "cleanup", input: "/nonexistent/transcript.md"))

    #expect(retried.pipelineIssues.map(\.stage) == ["cleanup"])
    await daemon.stop()
  }

  @Test("summarize defaults to the session's transcript when its chain has no cleanup")
  func summarizeWithoutCleanupDefaultsToTranscript() async throws {
    let (daemon, dataRoot) = try await makeDaemon(
      configured: [], trigger: .manual, declared: ["transcribe", "summarize"])
    defer { try? FileManager.default.removeItem(at: dataRoot) }

    let retried = try await daemon.retrySession(
      SessionRetryParams(session: sessionID, from: "summarize", input: nil))

    // No transcript was seeded, so the chain stops at the path it resolved.
    let issue = try #require(retried.pipelineIssues.first)
    #expect(issue.stage == "summarize")
    let transcript = DataStoreLayout.sessionTranscriptFile(dataRoot: dataRoot, sessionID: sessionID)
    #expect(issue.message.contains(transcript.path))
    await daemon.stop()
  }

  @Test("summarize still needs its input named when the chain publishes a cleaned copy")
  func summarizeWithCleanupNeedsInput() async throws {
    let (daemon, dataRoot) = try await makeDaemon(
      configured: [], trigger: .manual, declared: ["transcribe", "cleanup", "summarize"])
    defer { try? FileManager.default.removeItem(at: dataRoot) }

    await #expect(throws: SessionRetryError.missingInput(.summarize)) {
      _ = try await daemon.retrySession(
        SessionRetryParams(session: sessionID, from: "summarize", input: nil))
    }
    await daemon.stop()
  }

  @Test("an inert manual session has no chain to retry, whatever the configured default")
  func undeclaredManualSessionRefuses() async throws {
    let (daemon, dataRoot) = try await makeDaemon(
      configured: OnEndStage.allCases, trigger: .manual, declared: nil)
    defer { try? FileManager.default.removeItem(at: dataRoot) }

    await #expect(throws: SessionRetryError.chainDisabled) {
      _ = try await daemon.retrySession(
        SessionRetryParams(session: sessionID, from: "transcribe", input: nil))
    }
    await daemon.stop()
  }

  @Test("retrying a stage outside the session's declared chain is refused")
  func stageOutsideDeclaredChainRefuses() async throws {
    let (daemon, dataRoot) = try await makeDaemon(
      configured: OnEndStage.allCases, trigger: .browserExtension, declared: ["transcribe"])
    defer { try? FileManager.default.removeItem(at: dataRoot) }

    await #expect(throws: SessionRetryError.stageNotConfigured(.cleanup)) {
      _ = try await daemon.retrySession(
        SessionRetryParams(session: sessionID, from: "cleanup", input: nil))
    }
    await daemon.stop()
  }
}
