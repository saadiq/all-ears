import EarsCore
import EarsCoreTestSupport
import Foundation
import Synchronization
import Testing

@testable import EarsDaemonKit

/// Coverage for the on-end stage chain (transcribe → cleanup → summarize) and
/// for all-ears issue #21: the daemon must capture each spawned child's stderr
/// and surface it — with the exit code and the full argv, keyed by session id —
/// in the daemon log on any non-zero exit, so a failing run is diagnosable
/// from the log alone instead of leaving its "actual error message
/// unrecoverable".
@Suite("OnClosePipelineRunner")
struct OnClosePipelineRunnerTests {
  /// Thread-safe collector for the runner's `@Sendable` `log` closure, so a
  /// test can assert on the diagnostic lines it emits, in order.
  private final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
      lock.lock()
      defer { lock.unlock() }
      lines.append(line)
    }

    func snapshot() -> [String] {
      lock.lock()
      defer { lock.unlock() }
      return lines
    }
  }

  /// A scripted ``OnClosePipelineRunner/ProcessRunner`` that returns fixed
  /// outcomes in spawn order and records the argv it was handed.
  private final class ScriptedRunner: Sendable {
    private let outcomes: Mutex<[SpawnOutcome]>
    private let recorded = Mutex<[(name: String, arguments: [String])]>([])

    init(_ outcomes: [SpawnOutcome]) { self.outcomes = Mutex(outcomes) }

    var runner: OnClosePipelineRunner.ProcessRunner {
      { name, arguments in
        self.recorded.withLock { $0.append((name, arguments)) }
        return self.outcomes.withLock { $0.isEmpty ? SpawnOutcome(exitCode: 0) : $0.removeFirst() }
      }
    }

    var calls: [(name: String, arguments: [String])] { recorded.withLock { $0 } }
  }

  /// Collects the JobPublishParams the runner hands to its publishJob seam.
  private final class JobCollector: Sendable {
    private let entries = Mutex<[JobPublishParams]>([])
    func append(_ params: JobPublishParams) { entries.withLock { $0.append(params) } }
    var snapshot: [JobPublishParams] { entries.withLock { $0 } }
  }

  /// Collects each list the runner hands `recordIssues`, one entry per chain run.
  private final class IssueCollector: Sendable {
    private let recorded = Mutex<[[PipelineIssue]]>([])

    func record(_ issues: [PipelineIssue]) { recorded.withLock { $0.append(issues) } }

    var calls: [[PipelineIssue]] { recorded.withLock { $0 } }
  }

  /// Collects each list the runner hands `recordNotes`.
  private final class NoteCollector: Sendable {
    private let recorded = Mutex<[[String]]>([])

    func record(_ notes: [String]) { recorded.withLock { $0.append(notes) } }

    var calls: [[String]] { recorded.withLock { $0 } }
  }

  /// A `transcribe --json` success whose stdout is the recorded v1 envelope
  /// naming `path` — the result contract as the real stage emits it.
  private static func transcribeOutcome(_ path: String) -> SpawnOutcome {
    SpawnOutcome(exitCode: 0, stdout: StageEnvelopeFixtures.transcribeSuccess(output: path))
  }

  /// `transcribeOutcome(_:)`'s cleanup twin.
  private static func cleanupOutcome(_ path: String) -> SpawnOutcome {
    SpawnOutcome(exitCode: 0, stdout: StageEnvelopeFixtures.cleanupSuccess(output: path))
  }

  /// `transcribeOutcome(_:)`'s summarize twin, for a single selected preset.
  private static func summarizeOutcome(_ path: String) -> SpawnOutcome {
    SpawnOutcome(
      exitCode: 0,
      stdout: StageEnvelopeFixtures.summarizeSelectedPresetSuccess(preset: "meeting", path: path))
  }

  /// A fresh per-test temp directory; callers remove it in a `defer`.
  private static func makeTempDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "on-close-runner-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Creates a real (empty) file at `name` inside `directory` and returns its
  /// path — stage outputs must exist on disk to survive the runner's
  /// existence check.
  ///
  /// Empty is fine for every artifact but the transcript: the emptiness gate
  /// reads the transcript's frontmatter, and a file with none parses as
  /// nothing at all, which it treats as "no measurement, run the chain". Use
  /// ``makeTranscript(_:named:in:)`` where the gate's decision is the point.
  private static func makeFile(_ name: String, in directory: URL) throws -> String {
    let url = directory.appendingPathComponent(name)
    try Data().write(to: url)
    return url.path
  }

  /// Writes a real rendered transcript (one of ``EmptySessionTranscripts``)
  /// where transcribe's envelope will name it, so the gate judges the same
  /// document shape production hands it.
  private static func makeTranscript(
    _ markdown: String, named name: String = "t.transcript.md", in directory: URL
  ) throws -> String {
    let url = directory.appendingPathComponent(name)
    try Data(markdown.utf8).write(to: url)
    return url.path
  }

  // MARK: - stage chain

  @Test("the full chain runs transcribe → cleanup → summarize, threading each output path")
  func fullChainThreadsPaths() async throws {
    let directory = try Self.makeTempDirectory("full-chain")
    defer { try? FileManager.default.removeItem(at: directory) }
    // A real transcript with real speech in it: the emptiness gate reads this
    // document, and the chain only continues because it measures up.
    let transcript = try Self.makeTranscript(
      EmptySessionTranscripts.substantive, named: "10-00-00_abc.transcript.md", in: directory)
    let clean = try Self.makeFile("10-00-00_abc.clean.md", in: directory)
    let note = try Self.makeFile("10-00-00_abc.summary.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeSelectedPresetSuccess(
          preset: "meeting", path: note)),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup", "summarize"])
    #expect(
      runner.calls[0].arguments
        == [
          "--session", "b7acc61f", "--job-id",
          Self.jobID(passedTo: runner.calls[0].arguments) ?? "", "--json",
        ])
    // cleanup consumes the `output` path transcribe's envelope named…
    #expect(runner.calls[1].arguments == [transcript, "--json"])
    // …and summarize consumes the cleaned path cleanup's envelope named,
    // selecting the one preset this conversation is for rather than running
    // every configured preset over it.
    #expect(runner.calls[2].arguments == [clean, "--select-preset", "--json"])
    for stage in ["transcribe", "cleanup", "summarize"] {
      #expect(logs.snapshot().contains { $0.contains("\(stage) succeeded for session 'b7acc61f'") })
    }
    // Summarize's per-preset results are visible in the daemon log.
    #expect(
      logs.snapshot().contains {
        $0.contains("summarize wrote 1/1 presets for session 'b7acc61f'")
      })
  }

  @Test("a transcribe-only stage list spawns nothing else")
  func transcribeOnly() async throws {
    let directory = try Self.makeTempDirectory("transcribe-only")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let runner = ScriptedRunner([Self.transcribeOutcome(transcript)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
  }

  // MARK: - the empty-transcript gate

  @Test("an empty transcript spawns transcribe and nothing else, and still succeeds")
  func emptyTranscriptSkipsLLMStages() async throws {
    let directory = try Self.makeTempDirectory("empty-transcript")
    defer { try? FileManager.default.removeItem(at: directory) }
    // The 2026-08-20 605-second session: one word, 0.556s of speech.
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.oneWord, in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([Self.transcribeOutcome(transcript)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "c08595c8", stages: OnEndStage.allCases, context: "session-end")

    // A skipped chain is a successful chain: the caller stamps
    // transcript-completion off this, and audio retention keys on that stamp.
    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
    let skip = try #require(logs.snapshot().first { $0.contains("skipping") })
    #expect(
      skip == "session-end on_end: skipping cleanup, summarize for session 'c08595c8': "
        + "transcript is empty (1 word, 0.6s speech; thresholds 10 words / 5.0s)")
  }

  @Test("the 4-second, wordless session is skipped too")
  func silentSessionSkipsLLMStages() async throws {
    let directory = try Self.makeTempDirectory("silent-session")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.silent, in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([Self.transcribeOutcome(transcript)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "eb57a96c", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
    #expect(
      logs.snapshot().contains {
        $0.contains("0 words, 0.0s speech; thresholds 10 words / 5.0s")
      })
  }

  @Test("a transcript above the thresholds runs the whole chain")
  func substantiveTranscriptRunsEverything() async throws {
    let directory = try Self.makeTempDirectory("substantive")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.substantive, in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript), Self.cleanupOutcome(clean), SpawnOutcome(exitCode: 0),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "4a1f9c22", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup", "summarize"])
    #expect(!logs.snapshot().contains { $0.contains("skipping") })
  }

  @Test("thresholds of 0 restore the pre-gate behaviour on the very sessions that prompted it")
  func disabledThresholdsRunEverything() async throws {
    let directory = try Self.makeTempDirectory("gate-off")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.oneWord, in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript), Self.cleanupOutcome(clean), SpawnOutcome(exitCode: 0),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "c08595c8", stages: OnEndStage.allCases,
      emptiness: TranscriptEmptinessPolicy(minWords: 0, minSpeechSeconds: 0),
      context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup", "summarize"])
  }

  @Test("a transcribe-only chain never reaches the gate, so nothing is logged as skipped")
  func transcribeOnlyChainLogsNoSkip() async throws {
    let directory = try Self.makeTempDirectory("gate-transcribe-only")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.oneWord, in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([Self.transcribeOutcome(transcript)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "c08595c8", stages: [.transcribe], context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
    // There was nothing downstream to skip; announcing a skip would be noise.
    #expect(!logs.snapshot().contains { $0.contains("skipping") })
  }

  @Test("an unparseable transcript runs the chain rather than guessing it is empty")
  func unparseableTranscriptRunsChain() async throws {
    let directory = try Self.makeTempDirectory("unparseable")
    defer { try? FileManager.default.removeItem(at: directory) }
    // No frontmatter fences: the gate has no measurement to decide on.
    let transcript = try Self.makeTranscript("not a transcript at all\n", in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript), Self.cleanupOutcome(clean), SpawnOutcome(exitCode: 0),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup", "summarize"])
    #expect(
      logs.snapshot().contains {
        $0.contains("could not read the transcript's frontmatter for session 'b7acc61f'")
      })
  }

  @Test("without cleanup in the stages, summarize consumes the raw transcript path")
  func summarizeWithoutCleanup() async throws {
    let directory = try Self.makeTempDirectory("no-cleanup")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 0),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe, .summarize], context: "session-end")

    #expect(runner.calls.map(\.name) == ["transcribe", "summarize"])
    #expect(runner.calls[1].arguments == [transcript, "--select-preset", "--json"])
  }

  @Test("a failed transcribe stops the chain and returns false")
  func transcribeFailureStopsChain() async throws {
    let logs = LogCollector()
    let runner = ScriptedRunner([
      SpawnOutcome(exitCode: 1, stderr: "error: unknown source 'mic': no data found")
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(!transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
    let failure = try #require(
      logs.snapshot().first { $0.contains("transcribe failed (exit 1, unclassified)") })
    // Keyed by session id, and carries the child's real error message.
    #expect(failure.contains("session 'b7acc61f'"))
    #expect(failure.contains("stderr: error: unknown source 'mic'"))
  }

  @Test("a transcribe that exits 0 with empty stdout is a loud failure, not a silent success")
  func transcribeMissingEnvelopeIsFailure() async throws {
    let logs = LogCollector()
    let runner = ScriptedRunner([SpawnOutcome(exitCode: 0, stdout: "")])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(!transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe"])
    let violation = try #require(
      logs.snapshot().first {
        $0.contains("stdout is not one JSON envelope document")
      })
    #expect(violation.contains("session 'b7acc61f'"))
    #expect(violation.contains("no stdout captured"))
  }

  @Test("non-JSON stdout — pollution around or instead of the envelope — fails the stage")
  func nonJSONStdoutFailsStage() async throws {
    let directory = try Self.makeTempDirectory("polluted")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    // Pollution above an otherwise-valid envelope: the whole stdout is no
    // longer one JSON document, so the stage fails at this seam.
    let polluted = "notice\n" + StageEnvelopeFixtures.transcribeSuccess(output: transcript)
    let runner = ScriptedRunner([
      SpawnOutcome(exitCode: 0, stdout: polluted)
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(!transcribed)
    let violation = try #require(
      logs.snapshot().first {
        $0.contains("stdout is not one JSON envelope document")
      })
    // The bounded stdout rides along so the polluter is identifiable from the log.
    #expect(violation.contains("notice"))
    #expect(violation.contains("session 'b7acc61f'"))
  }

  @Test("an envelope whose output path does not exist on disk fails the stage")
  func missingOutputFileFailsStage() async throws {
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent("on-close-runner-missing-\(UUID().uuidString)")
      .appendingPathComponent("t.transcript.md").path
    let logs = LogCollector()
    let runner = ScriptedRunner([Self.transcribeOutcome(missing)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(!transcribed)
    let violation = try #require(
      logs.snapshot().first { $0.contains("does not exist") })
    #expect(violation.contains(missing))
    #expect(violation.contains("session 'b7acc61f'"))
  }

  @Test("a failed cleanup skips summarize but still returns true — LLM stages never gate retention")
  func cleanupFailureSkipsSummarizeKeepsTranscribe() async throws {
    let directory = try Self.makeTempDirectory("cleanup-fails")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 1, stderr: "error: no [llm] command resolved"),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup"])
    let failure = try #require(
      logs.snapshot().first { $0.contains("cleanup failed (exit 1, unclassified)") })
    #expect(failure.contains("stderr: error: no [llm] command resolved"))
  }

  // MARK: - resumed chains (session.retry)

  @Test("resuming at cleanup reuses the transcript on disk and runs on to summarize")
  func resumeAtCleanupSkipsTranscribe() async throws {
    let directory = try Self.makeTempDirectory("resume-cleanup")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.substantive, in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let note = try Self.makeFile("t.summary.md", in: directory)
    let runner = ScriptedRunner([
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeSelectedPresetSuccess(
          preset: "meeting", path: note)),
    ])
    let notes = NoteCollector()
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases,
      entry: .resume(.cleanup, input: transcript), context: "session-retry",
      recordNotes: { notes.record($0) })

    // transcribe did not run, so the retention marker is not re-stamped.
    #expect(!transcribed)
    #expect(runner.calls.map(\.name) == ["cleanup", "summarize"])
    #expect(runner.calls[0].arguments == [transcript, "--json"])
    #expect(runner.calls[1].arguments == [clean, "--select-preset", "--json"])
    #expect(notes.calls == [[note]])
  }

  @Test("resuming at summarize runs summarize alone, over the given input")
  func resumeAtSummarize() async throws {
    let directory = try Self.makeTempDirectory("resume-summarize")
    defer { try? FileManager.default.removeItem(at: directory) }
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let runner = ScriptedRunner([SpawnOutcome(exitCode: 0)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases,
      entry: .resume(.summarize, input: clean), context: "session-retry")

    #expect(runner.calls.map(\.name) == ["summarize"])
    #expect(runner.calls[0].arguments == [clean, "--select-preset", "--json"])
  }

  @Test("a resumed chain reports its stages' jobs, as a fresh chain does")
  func resumeReportsJobs() async throws {
    let directory = try Self.makeTempDirectory("resume-jobs")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.substantive, in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let note = try Self.makeFile("t.summary.md", in: directory)
    let runner = ScriptedRunner([
      Self.cleanupOutcome(clean),
      Self.summarizeOutcome(note),
    ])
    let jobs = JobCollector()
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, publishJob: { jobs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases,
      entry: .resume(.cleanup, input: transcript), context: "session-retry")

    #expect(jobs.snapshot.map(\.kind) == ["cleanup", "cleanup", "summarize", "summarize"])
    #expect(jobs.snapshot.map(\.state) == [.started, .done, .started, .done])
  }

  @Test("resuming at cleanup runs an empty transcript anyway: the retry asked by name")
  func resumeAtCleanupPassesTheEmptinessGate() async throws {
    let directory = try Self.makeTempDirectory("resume-empty")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeTranscript(EmptySessionTranscripts.oneWord, in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let note = try Self.makeFile("t.summary.md", in: directory)
    let runner = ScriptedRunner([
      Self.cleanupOutcome(clean),
      Self.summarizeOutcome(note),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    _ = await pipeline.runOnEndChain(
      sessionID: "c08595c8", stages: OnEndStage.allCases,
      entry: .resume(.cleanup, input: transcript), context: "session-retry")

    #expect(runner.calls.map(\.name) == ["cleanup", "summarize"])
  }

  @Test("resuming from an input that is not on disk spawns nothing and records the failure")
  func resumeWithMissingInput() async throws {
    let runner = ScriptedRunner([])
    let issues = IssueCollector()
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases,
      entry: .resume(.cleanup, input: "/nonexistent/transcript.md"), context: "session-retry",
      recordIssues: { issues.record($0) })

    #expect(runner.calls.isEmpty)
    let issue = try #require(issues.calls.first?.first)
    #expect(issue.stage == "cleanup")
    #expect(issue.kind == .failed)
  }

  @Test("a failure log line names the exit class, so retry-worthiness is readable from the log")
  func failureLogCarriesExitClassLabel() async throws {
    let directory = try Self.makeTempDirectory("exit-class")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 5, stderr: "error: LLM backend call timed out"),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe, .cleanup], context: "session-end")

    // The exit-code taxonomy's class label (issue #61) rides in the failure
    // line, so a future retry policy — and a human reading the log — can tell
    // a retryable upstream outage from a hard stage failure at a glance.
    #expect(
      logs.snapshot().contains { $0.contains("cleanup failed (exit 5, retryable-upstream)") },
      "expected the failure line to carry the class label; got: \(logs.snapshot())")
  }

  @Test("an exit code outside the taxonomy is logged as unclassified")
  func unknownExitCodeLogsUnclassified() async throws {
    let logs = LogCollector()
    let runner = ScriptedRunner([SpawnOutcome(exitCode: 87, stderr: "error: kaboom")])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(
      logs.snapshot().contains { $0.contains("transcribe failed (exit 87, unclassified)") },
      "expected an unknown code to be labeled unclassified; got: \(logs.snapshot())")
  }

  @Test("a failed summarize is logged but the chain result stays true")
  func summarizeFailureLogged() async throws {
    let directory = try Self.makeTempDirectory("summarize-fails")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(exitCode: 2, stderr: "   \n"),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "55815f35", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    // A failure with blank stderr says so rather than logging an empty tail.
    #expect(
      logs.snapshot().contains {
        $0.contains("summarize failed (exit 2, unclassified)") && $0.contains("no stderr captured")
      })
  }

  @Test("a failed summarize records its envelope message and exit class as a pipeline issue")
  func summarizeFailureRecordsIssue() async throws {
    let directory = try Self.makeTempDirectory("summarize-issue")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let collector = IssueCollector()
    let jobs = JobCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 5,
        stderr: "error: LLM call failed for preset 'meeting': LLM backend call timed out\n"
          + #"{"exit_class":"retryable-upstream","#
          + #""message":"error: LLM call failed for preset 'meeting': LLM backend call timed out","#
          + #""ok":false,"outputs":[{"ok":false,"preset":"meeting"}],"#
          + #""schema":"allears.summarize/v1"}"#),
    ])
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, publishJob: { jobs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "90bc7ed7", stages: OnEndStage.allCases, context: "session-end",
      recordIssues: { collector.record($0) })

    #expect(transcribed)
    #expect(jobs.snapshot.map(\.state) == [.started, .done, .started, .failed])
    #expect(jobs.snapshot.last?.kind == "summarize")
    #expect(jobs.snapshot.last?.detail == "exit 5")
    #expect(
      collector.calls == [
        [
          PipelineIssue(
            stage: "summarize", kind: .failed,
            message: "LLM call failed for preset 'meeting': LLM backend call timed out",
            exitClass: "retryable-upstream")
        ]
      ])
  }

  @Test("a successful stage's warning is recorded, and a clean rerun records an empty list")
  func warningsRecordedAndCleared() async throws {
    let directory = try Self.makeTempDirectory("warning-issue")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let note = try Self.makeFile("t.meeting.summary.md", in: directory)
    let summarized = StageEnvelopeFixtures.summarizeSelectedPresetSuccess(
      preset: "meeting", path: note)
    let collector = IssueCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(
        exitCode: 0,
        stderr: "{\"event\":\"run.start\"}\n"
          + "summarize: selected preset 'meeting': a user interview\n"
          + "warning: preset 'meeting': no notes file at /vault/jotted.md; "
          + "summarizing from the transcript alone\n",
        stdout: summarized),
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 0, stdout: summarized),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    for _ in 0..<2 {
      _ = await pipeline.runOnEndChain(
        sessionID: "b7acc61f", stages: [.transcribe, .summarize], context: "session-end",
        recordIssues: { collector.record($0) })
    }

    #expect(
      collector.calls == [
        [
          PipelineIssue(
            stage: "summarize", kind: .warning,
            message: "preset 'meeting': no notes file at /vault/jotted.md; "
              + "summarizing from the transcript alone")
        ],
        [],
      ])
  }

  @Test("a successful summarize records the notes it wrote; a failed one records nothing")
  func summarizeRecordsPublishedNotes() async throws {
    let directory = try Self.makeTempDirectory("published-notes")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let note = try Self.makeFile("t.meeting.summary.md", in: directory)
    let collector = NoteCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeSelectedPresetSuccess(preset: "meeting", path: note)),
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 5, stderr: "error: LLM backend call timed out\n"),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    for _ in 0..<2 {
      _ = await pipeline.runOnEndChain(
        sessionID: "aa4a2068", stages: [.transcribe, .summarize], context: "session-end",
        recordNotes: { collector.record($0) })
    }

    // The failed rerun leaves the first run's claim in place: the note is
    // still on disk.
    #expect(collector.calls == [[note]])
  }

  @Test("a failure without an envelope takes its last plain stderr line, or says there was none")
  func failureMessageFallbacks() {
    #expect(
      OnClosePipelineRunner.failureMessage(
        envelope: nil, stderr: "{\"event\":\"run.start\"}\nerror: kaboom\n", exitCode: 1)
        == "kaboom")
    #expect(
      OnClosePipelineRunner.failureMessage(envelope: nil, stderr: "  \n", exitCode: 2)
        == "exited 2 with no error message")
  }

  @Test("a stage list without transcribe spawns nothing and returns false")
  func stagesWithoutTranscribeNoOp() async throws {
    let runner = ScriptedRunner([])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.cleanup, .summarize], context: "session-end")

    #expect(!transcribed)
    #expect(runner.calls.isEmpty)
  }

  // MARK: - job events

  @Test("the full chain publishes started/done for cleanup and summarize, never transcribe")
  func fullChainPublishesJobEvents() async throws {
    let dir = try Self.makeTempDirectory("onend-jobs")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let clean = try Self.makeFile("t.clean.md", in: dir)
    let brief = try Self.makeFile("t.brief.summary.md", in: dir)
    let actions = try Self.makeFile("t.actions.summary.md", in: dir)
    let jobs = JobCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeAllPresetsSuccess(
          presets: [(preset: "brief", path: brief), (preset: "actions", path: actions)])),
    ])
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    #expect(transcribed)
    let published = jobs.snapshot
    #expect(published.map(\.kind) == ["cleanup", "cleanup", "summarize", "summarize"])
    #expect(published.map(\.state) == [.started, .done, .started, .done])
    #expect(published.allSatisfy { $0.session == "s1" })
    #expect(published[0].job == published[1].job)
    #expect(published[0].job.hasPrefix("cleanup-"))
    #expect(published[2].job == published[3].job)
    #expect(published[2].job.hasPrefix("summarize-"))
  }

  @Test("done events carry what each LLM stage wrote; other states carry nothing")
  func doneEventsCarryOutputs() async throws {
    let dir = try Self.makeTempDirectory("onend-outputs")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let clean = try Self.makeFile("t.clean.md", in: dir)
    let summary = try Self.makeFile("t.summary.md", in: dir)
    let jobs = JobCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeSelectedPresetSuccess(
          preset: "meeting-notes", path: summary)),
    ])
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    _ = await pipeline.runOnEndChain(sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    let done = jobs.snapshot.filter { $0.state == .done }
    #expect(done.map(\.kind) == ["cleanup", "summarize"])
    #expect(done[0].outputs == [clean])
    #expect(done[1].outputs == [summary])
    #expect(jobs.snapshot.filter { $0.state != .done }.allSatisfy { $0.outputs == nil })
  }

  @Test("a summarize that fails after writing some presets reports no outputs")
  func partialSummarizeFailureCarriesNoOutputs() async throws {
    let dir = try Self.makeTempDirectory("onend-partial")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let clean = try Self.makeFile("t.clean.md", in: dir)
    let brief = try Self.makeFile("t.brief.summary.md", in: dir)
    let decisions = try Self.makeFile("t.decisions.summary.md", in: dir)
    let jobs = JobCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(
        exitCode: 4,
        stderr: StageEnvelopeFixtures.summarizePartialFailureError(
          briefPath: brief, decisionsPath: decisions)),
    ])
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    _ = await pipeline.runOnEndChain(sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    let summarize = jobs.snapshot.filter { $0.kind == "summarize" }
    #expect(summarize.map(\.state) == [.started, .failed])
    #expect(summarize.last?.detail == "exit 4")
    #expect(summarize.last?.outputs == nil)
  }

  @Test("a failing cleanup publishes started/failed and no summarize events")
  func failingCleanupPublishesFailed() async throws {
    let dir = try Self.makeTempDirectory("onend-jobs-fail")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 4, stderr: "boom"),
    ])
    let jobs = JobCollector()
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    _ = await pipeline.runOnEndChain(sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    #expect(jobs.snapshot.map(\.kind) == ["cleanup", "cleanup"])
    #expect(jobs.snapshot.map(\.state) == [.started, .failed])
  }

  @Test("a failing summarize publishes failed with the exit code as detail")
  func failingSummarizePublishesFailedDetail() async throws {
    let dir = try Self.makeTempDirectory("onend-jobs-sumfail")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let clean = try Self.makeFile("t.clean.md", in: dir)
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      Self.cleanupOutcome(clean),
      SpawnOutcome(exitCode: 4, stderr: "llm exploded"),
    ])
    let jobs = JobCollector()
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    _ = await pipeline.runOnEndChain(sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    let summarize = jobs.snapshot.filter { $0.kind == "summarize" }
    #expect(summarize.map(\.state) == [.started, .failed])
    #expect(summarize[1].detail == "exit 4")
  }

  @Test("a failing transcribe is published under the job id handed to the child")
  func failingTranscribePublishesFailed() async throws {
    // The child that matters here is the one that died before it could
    // publish anything itself — `transcribe` off PATH exits 127, a
    // `Process.run()` throw reports -1 — where staying quiet left no pipeline
    // row, no notification, and an idle icon: a silent failure that reads
    // exactly like a run that never happened.
    for code: Int32 in [127, -1, 4] {
      let runner = ScriptedRunner([SpawnOutcome(exitCode: code)])
      let jobs = JobCollector()
      let pipeline = OnClosePipelineRunner(
        runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

      let transcribed = await pipeline.runOnEndChain(
        sessionID: "s1", stages: OnEndStage.allCases, context: "test")

      #expect(!transcribed)
      let published = jobs.snapshot
      #expect(published.map(\.kind) == ["transcribe"])
      #expect(published.map(\.state) == [.failed])
      #expect(published[0].detail == "exit \(code)")
      #expect(published[0].session == "s1")
      // Same id the child was told to report under, so the child's own
      // `started`/`failed` and this one are one row, never two.
      #expect(published[0].job == Self.jobID(passedTo: runner.calls[0].arguments))
      #expect(runner.calls.count == 1)
    }
  }

  /// The `--job-id <id>` value in a spawned stage's argv.
  private static func jobID(passedTo arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: "--job-id"), index + 1 < arguments.count else {
      return nil
    }
    return arguments[index + 1]
  }

  @Test("the transcribe spawn hands the child the job id the daemon will report under")
  func transcribeSpawnCarriesJobID() async throws {
    let dir = try Self.makeTempDirectory("onend-jobid")
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = try Self.makeFile("t.transcript.md", in: dir)
    let runner = ScriptedRunner([Self.transcribeOutcome(transcript)])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { _ in })

    _ = await pipeline.runOnEndChain(sessionID: "s1", stages: [.transcribe], context: "test")

    let argv = runner.calls[0].arguments
    #expect(argv == ["--session", "s1", "--job-id", Self.jobID(passedTo: argv) ?? "", "--json"])
    #expect(Self.jobID(passedTo: argv)?.hasPrefix("transcribe-") == true)
  }

  @Test("a transcribe that exits 0 with a broken envelope publishes the failure itself")
  func transcribeContractViolationPublishesFailed() async throws {
    // `transcribe` publishes `done` for any exit 0, so a violated envelope
    // would otherwise reach every subscriber as a completed transcription
    // followed by silence: no cleanup, no summary, no failure anywhere.
    let runner = ScriptedRunner([SpawnOutcome(exitCode: 0, stdout: "not an envelope")])
    let jobs = JobCollector()
    let pipeline = OnClosePipelineRunner(
      runProcess: runner.runner, log: { _ in }, publishJob: { jobs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "s1", stages: OnEndStage.allCases, context: "test")

    #expect(!transcribed)
    let published = jobs.snapshot
    #expect(published.map(\.kind) == ["transcribe"])
    #expect(published.map(\.state) == [.failed])
    #expect(published[0].session == "s1")
    #expect(published[0].job.hasPrefix("transcribe-"))
    #expect(runner.calls.count == 1)
  }

  // MARK: - bounded capture

  @Test("bounded capture trims whitespace and passes a short message through unchanged")
  func boundedCaptureShort() {
    #expect(OnClosePipelineRunner.boundedCapture("  boom  \n") == "boom")
    #expect(OnClosePipelineRunner.boundedCapture("") == "")
  }

  @Test("bounded capture keeps the tail of an over-long message and marks the truncation")
  func boundedCaptureLongKeepsTail() {
    let padding = String(repeating: "x", count: OnClosePipelineRunner.maxCaptureLogBytes + 500)
    let long = padding + "TAIL-MARKER"
    let bounded = OnClosePipelineRunner.boundedCapture(long)
    #expect(bounded.hasPrefix("…(truncated) "))
    #expect(bounded.hasSuffix("TAIL-MARKER"))
    // Bounded to the cap plus the short truncation prefix, never the full input.
    #expect(bounded.utf8.count < long.utf8.count)
  }

  // MARK: - diagnostics from a successful stage

  @Test("plain diagnostics keep a stage's prose warnings and drop its JSON-Lines log")
  func plainDiagnosticsKeepsProseOnly() {
    let captured = """
      {"ts":"2026-08-12T08:06:08Z","level":"info","event":"run.start"}
      warning: preset 'meeting': no notes file at /vault/2026-08-12 - meet abc.md; \
      summarizing from the transcript alone
      {"ts":"2026-08-12T08:08:15Z","level":"info","event":"run.summary","status":"ok"}
      """
    #expect(
      OnClosePipelineRunner.plainDiagnostics(captured)
        == "warning: preset 'meeting': no notes file at /vault/2026-08-12 - meet abc.md; "
        + "summarizing from the transcript alone")
    // A stage whose stderr is nothing but its structured log has nothing to say.
    #expect(
      OnClosePipelineRunner.plainDiagnostics("{\"event\":\"run.summary\",\"status\":\"ok\"}")
        == "")
    #expect(OnClosePipelineRunner.plainDiagnostics("") == "")
  }

  @Test("a stage that exits 0 with a warning still gets that warning into the daemon log")
  func successfulStageDiagnosticsAreLogged() async throws {
    let directory = try Self.makeTempDirectory("success-diagnostics")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let brief = try Self.makeFile("t.brief.summary.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(
        exitCode: 0,
        stderr: "{\"event\":\"run.start\"}\n"
          + "warning: preset 'meeting': no notes file at /vault/jotted.md; "
          + "summarizing from the transcript alone\n",
        stdout: StageEnvelopeFixtures.summarizeAllPresetsSuccess(
          presets: [(preset: "brief", path: brief)])),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe, .summarize], context: "session-end")

    #expect(
      logs.snapshot().contains { $0.contains("summarize succeeded for session 'b7acc61f'") })
    #expect(
      logs.snapshot().contains {
        $0.contains("summarize reported for session 'b7acc61f': ")
          && $0.contains("no notes file at /vault/jotted.md")
      })
    // The structured log the stage already fans out elsewhere is not echoed.
    #expect(!logs.snapshot().contains { $0.contains("run.start") })
  }

  @Test("a clean successful stage logs no diagnostics line at all")
  func successfulStageWithNoDiagnosticsStaysQuiet() async throws {
    let directory = try Self.makeTempDirectory("quiet-success")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0,
        stderr: "{\"event\":\"run.summary\",\"status\":\"ok\"}",
        stdout: StageEnvelopeFixtures.transcribeSuccess(output: transcript))
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(!logs.snapshot().contains { $0.contains("reported for session") })
  }

  // MARK: - JSON result-envelope consumption (issue #64)

  @Test("a v1 transcribe JSON envelope parses and its output path feeds cleanup")
  func transcribeJSONEnvelopeFeedsCleanup() async throws {
    let directory = try Self.makeTempDirectory("json-envelope")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let brief = try Self.makeFile("t.brief.summary.md", in: directory)
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0, stdout: StageEnvelopeFixtures.transcribeSuccess(output: transcript)),
      SpawnOutcome(exitCode: 0, stdout: StageEnvelopeFixtures.cleanupSuccess(output: clean)),
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.summarizeAllPresetsSuccess(
          presets: [(preset: "brief", path: brief)])),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    #expect(transcribed)
    #expect(runner.calls.map(\.name) == ["transcribe", "cleanup", "summarize"])
    // Every stage is spawned in JSON mode…
    #expect(
      runner.calls[0].arguments
        == [
          "--session", "b7acc61f", "--job-id",
          Self.jobID(passedTo: runner.calls[0].arguments) ?? "", "--json",
        ])
    // …and each envelope's `output` (not its raw stdout) feeds the next stage.
    #expect(runner.calls[1].arguments == [transcript, "--json"])
    #expect(runner.calls[2].arguments == [clean, "--select-preset", "--json"])
  }

  @Test("a wrong-major envelope fails the stage, naming expected and received schemas")
  func wrongMajorEnvelopeFailsStage() async throws {
    let directory = try Self.makeTempDirectory("wrong-major")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0, stdout: StageEnvelopeFixtures.transcribeWrongMajor(output: transcript))
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(!transcribed)
    let violation = try #require(
      logs.snapshot().first {
        $0.contains("allears.transcribe/v1") && $0.contains("allears.transcribe/v2")
      },
      "expected a failure line naming both the expected and received schema; got: \(logs.snapshot())"
    )
    #expect(violation.contains("session 'b7acc61f'"))
  }

  @Test("a summarize partial failure logs per-preset results: wrote 2/3, naming the failed preset")
  func summarizePartialSuccessLogsPresetResults() async throws {
    let directory = try Self.makeTempDirectory("summarize-partial")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let clean = try Self.makeFile("t.clean.md", in: directory)
    let brief = try Self.makeFile("t.brief.summary.md", in: directory)
    let decisions = try Self.makeFile("t.decisions.summary.md", in: directory)
    let logs = LogCollector()
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0, stdout: StageEnvelopeFixtures.transcribeSuccess(output: transcript)),
      SpawnOutcome(exitCode: 0, stdout: StageEnvelopeFixtures.cleanupSuccess(output: clean)),
      SpawnOutcome(
        exitCode: 4,
        stderr: "summarize: running 3 presets\n"
          + StageEnvelopeFixtures.summarizePartialFailureError(
            briefPath: brief, decisionsPath: decisions)),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: OnEndStage.allCases, context: "session-end")

    // Partial summarize success never un-succeeds the transcribe.
    #expect(transcribed)
    let presetLine = try #require(
      logs.snapshot().first { $0.contains("summarize wrote 2/3 presets") },
      "expected a per-preset partial-success line; got: \(logs.snapshot())")
    #expect(presetLine.contains("failed: actions"))
  }

  @Test("a newer-minor v1 envelope with unknown extra keys still succeeds — additive keys are free")
  func unknownExtraKeysEnvelopeSucceeds() async throws {
    let directory = try Self.makeTempDirectory("unknown-keys")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.transcribeSuccessWithUnknownKeys(output: transcript))
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner)

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(transcribed)
  }

  @Test("a failure whose last stderr line is the error envelope logs its exit_class and message")
  func failureLogCarriesErrorEnvelope() async throws {
    let directory = try Self.makeTempDirectory("error-envelope")
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try Self.makeFile("t.transcript.md", in: directory)
    let logs = LogCollector()
    let stderr =
      "cleanup: resolving [llm] command\n"
      + StageEnvelopeFixtures.cleanupError(
        exitClass: "stage-failed", message: "error: no [llm] command resolved")
    let runner = ScriptedRunner([
      Self.transcribeOutcome(transcript),
      SpawnOutcome(exitCode: 4, stderr: stderr),
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    _ = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe, .cleanup], context: "session-end")

    let failure = try #require(
      logs.snapshot().first { $0.contains("cleanup failed (exit 4, stage-failed)") })
    // The envelope augments the failure line…
    #expect(failure.contains("envelope: stage-failed — error: no [llm] command resolved"))
    // …but never replaces the bounded raw stderr capture (issue #21).
    #expect(failure.contains("stderr: cleanup: resolving [llm] command"))
  }

  @Test("an exit-0 envelope reporting ok=false is a contract violation, not a success")
  func okFalseUnderExitZeroFailsStage() async throws {
    let logs = LogCollector()
    let runner = ScriptedRunner([
      SpawnOutcome(
        exitCode: 0,
        stdout: StageEnvelopeFixtures.transcribeError(
          exitClass: "stage-failed", message: "error: output write failed") + "\n")
    ])
    let pipeline = OnClosePipelineRunner(runProcess: runner.runner, log: { logs.append($0) })

    let transcribed = await pipeline.runOnEndChain(
      sessionID: "b7acc61f", stages: [.transcribe], context: "session-end")

    #expect(!transcribed)
    #expect(
      logs.snapshot().contains { $0.contains("ok=false despite exit 0") },
      "expected the ok=false violation to be logged; got: \(logs.snapshot())")
  }

  // MARK: - real process runner

  @Test("the real process runner captures a child's stderr and its non-zero exit code")
  func realRunnerCapturesStderr() async throws {
    let outcome = await OnClosePipelineRunner.realProcessRunner(
      "sh", ["-c", "printf 'boom on stderr' 1>&2; exit 3"])
    #expect(outcome.exitCode == 3)
    #expect(outcome.stderr.contains("boom on stderr"))
  }

  @Test("the real process runner captures stdout and stderr independently")
  func realRunnerCapturesBothPipes() async throws {
    let outcome = await OnClosePipelineRunner.realProcessRunner(
      "sh", ["-c", "printf '/out/path.md\\n'; printf 'note' 1>&2; exit 0"])
    #expect(outcome.exitCode == 0)
    #expect(outcome.stdout == "/out/path.md\n")
    #expect(outcome.stderr == "note")
  }

  @Test("the real process runner reports a clean zero exit with empty output for a silent child")
  func realRunnerSilentChild() async throws {
    let outcome = await OnClosePipelineRunner.realProcessRunner("sh", ["-c", "exit 0"])
    #expect(outcome.exitCode == 0)
    #expect(outcome.stderr.isEmpty)
    #expect(outcome.stdout.isEmpty)
  }
}
