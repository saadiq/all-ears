import Testing

@testable import EarsCore

/// Where `ears session retry` resumes and what it hands the resumed stage, read
/// against the on-end chain a session declared.
@Suite("SessionPipeline retry")
struct SessionPipelineRetryTests {
  /// 2026-08-17T15:01:00Z.
  private let started = Instant(secondsSinceEpoch: 1_786_978_860)
  private var ended: Instant { started.advanced(by: 31 * 60) }
  /// Well past the post-end grace window.
  private var muchLater: Instant { ended.advanced(by: 3_600) }

  /// The resolved `[earsd.sessions] on_end_stages` these tests run against.
  private let fullChain = OnEndStage.allCases

  private func session(trigger: TriggerKind, onEndStages: [String]? = nil) -> Session {
    Session(
      id: "3db61b03-aaaa-bbbb-cccc-ddddeeeeffff",
      title: "Matt Silva",
      state: .ended,
      started: started,
      ended: ended,
      sources: [SourceID("mic")],
      trigger: trigger,
      onEndStages: onEndStages)
  }

  private func capturedOnly() -> SessionArtifacts {
    var artifacts = SessionArtifacts()
    artifacts.captureBytesBySource = [SourceID("mic"): 9_904_279]
    return artifacts
  }

  private func transcribed() -> SessionArtifacts {
    var artifacts = capturedOnly()
    artifacts.transcriptExists = true
    artifacts.transcriptPath = "/data/transcript.md"
    return artifacts
  }

  /// A transcript the daemon's emptiness gate stops: the `c08595c8` shape.
  private func emptyTranscript() -> SessionArtifacts {
    var artifacts = transcribed()
    artifacts.transcriptSegments = 1
    artifacts.transcriptWords = 1
    artifacts.transcriptSpeechSeconds = 0.556
    return artifacts
  }

  private func retryStart(_ record: Session, _ artifacts: SessionArtifacts) -> RetryStart {
    SessionPipeline.retryStart(
      SessionPipeline.stages(
        session: record, artifacts: artifacts, now: muchLater, configuredChain: fullChain))
  }

  private func retryInput(
    _ stage: OnEndStage, _ record: Session, _ artifacts: SessionArtifacts
  ) -> RetryInput {
    SessionPipeline.retryInput(
      stage: stage, session: record, artifacts: artifacts, configuredChain: fullChain)
  }

  @Test("retry has nothing to resume in stages the session's chain never asked for")
  func retrySkipsUnrequestedStages() {
    let transcribeOnly = session(trigger: .browserExtension, onEndStages: ["transcribe"])
    #expect(retryStart(transcribeOnly, transcribed()) == .nothingToRetry)
    #expect(retryStart(session(trigger: .manual), capturedOnly()) == .nothingToRetry)
  }

  @Test("retry resumes at the first requested stage that did not finish")
  func retryStopsAtRequestedGap() {
    let record = session(trigger: .manual, onEndStages: ["transcribe", "cleanup"])
    #expect(retryStart(record, transcribed()) == .from("cleanup"))
  }

  @Test("an empty transcript's retry hint names the first stage the chain asked for")
  func emptyTranscriptNamesTheChainsFirstStage() {
    let record = session(trigger: .manual, onEndStages: ["transcribe", "summarize"])
    #expect(retryStart(record, emptyTranscript()) == .emptyTranscript(from: "summarize"))
  }

  @Test("retrying summarize with no cleanup in the chain leaves the input to the daemon")
  func summarizeWithoutCleanupLeavesInputToDaemon() {
    let record = session(trigger: .manual, onEndStages: ["transcribe", "summarize"])
    #expect(retryInput(.summarize, record, transcribed()) == .input(nil))
  }

  @Test("retrying summarize prefers a cleaned transcript, even one run by hand")
  func summarizePrefersCleaned() {
    let record = session(trigger: .manual, onEndStages: ["transcribe", "summarize"])
    var artifacts = transcribed()
    artifacts.cleanupPath = "/out/notes.md"
    artifacts.cleanupExists = true
    #expect(retryInput(.summarize, record, artifacts) == .input("/out/notes.md"))
  }

  @Test("retrying summarize asks for cleanup first when the chain publishes a cleaned copy")
  func summarizeNeedsCleanup() {
    let full = session(trigger: .manual, onEndStages: ["transcribe", "cleanup", "summarize"])
    #expect(retryInput(.summarize, full, transcribed()) == .needsCleanup)
  }

  @Test("cleanup reads the transcript and transcribe reads nothing")
  func otherStagesInputs() {
    let record = session(trigger: .browserExtension)
    #expect(retryInput(.cleanup, record, transcribed()) == .input("/data/transcript.md"))
    #expect(retryInput(.transcribe, record, transcribed()) == .input(nil))
  }
}
