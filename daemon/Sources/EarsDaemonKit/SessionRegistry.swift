import EarsCore
import EarsDataStore
import Foundation

/// Errors surfaced by ``SessionRegistry``, mapped 1:1 onto the v2 wire's
/// stable error codes by `ControlServer`.
public enum SessionRegistryError: Error, Sendable, Hashable {
  /// No session (live or on disk) has this id → `session_not_found`.
  case notFound(String)
  /// A lifecycle verb targeted a session that has already ended →
  /// `session_ended`.
  case ended(String)
  /// `session.rename`'s `if_rev` didn't match the session's current
  /// revision → `conflict`.
  case conflict(String)
  /// The call named something the daemon cannot honour — e.g. an
  /// `on_end_stages` chain that resolves to no runnable stage →
  /// `invalid_request`.
  case invalidRequest(String)
}

/// Owns the v2 **Session** lifecycle (`docs/specs/control-protocol.md`):
/// start (idempotent on identity), pause/resume as interval marks, the
/// attendee roster, rename, end, and the orphaned-session grace policy.
/// This is what v1's client-side session tracker becomes — the daemon, not
/// any frontend, owns the state machine.
///
/// ## Persistence
///
/// Every mutation writes `sessions/<uuid>/session.toml` (schema 3) atomically
/// via ``SessionStore`` and appends the domain event to the session's
/// `events.jsonl` (best-effort — the timeline is for disk consumers, never
/// load-bearing for protocol sync). Active/paused sessions reload at daemon
/// start via ``loadFromDisk()``, which is what lets a session survive a
/// daemon restart.
///
/// ## Capture is session-scoped
///
/// Recording is bounded by a session's existence: `session.start` starts
/// capture of the session's sources (via the injected ``startCapture`` seam,
/// which `EarsDaemon` wires to build-and-start the relevant `CaptureActor`s),
/// and `session.end` stops and tears them down (``stopCapture``). Browser
/// (`browser:*`) sources are driven by their ingest streams instead, so the
/// capture seams no-op on them; the daemon-side controller only manages the
/// config-declared local sources (mic, system, app) a session names. Pause and
/// resume remain *marks* over that recording — pausing closes the open
/// interval, resuming opens a new one — and do not stop capture.
///
/// ## Orphaned sessions
///
/// Browser sessions (any `browser:*` source) auto-end with
/// `reason = "ingest-idle"` once their last live ingest stream has been
/// closed for `graceSeconds` with no re-open — `EarsDaemon` feeds
/// ``ingestStreamOpened(source:session:)``/``ingestStreamClosed(source:session:)``
/// from the ingest WebSocket. App-detected sessions (`trigger = .appDetected`)
/// mirror this: they auto-end with `reason = "app-idle"` once every
/// configured `app:*` source they name has gone quiet for
/// `appIdleGraceSeconds` with no re-activation — `EarsDaemon`'s meeting-activity
/// monitor feeds ``appAudioActivity(source:active:)``. A session with no live
/// app-audio at all (started, or resumed at boot, with nothing yet reported
/// active) arms the grace immediately rather than waiting for a close it will
/// never see. Manual sessions are never auto-ended by either policy: the
/// daemon records, it doesn't decide.
public actor SessionRegistry {
  /// Why a session ended, recorded in `events.jsonl`'s `ended` line.
  public enum EndReason: String, Sendable {
    /// An explicit `session.end`.
    case client
    /// The orphan grace timer fired.
    case ingestIdle = "ingest-idle"
    /// An app-detected session's app-audio activity stayed quiet past
    /// `[earsd.detection] idle_grace_s` — the native-app mirror of
    /// ``ingestIdle``.
    case appIdle = "app-idle"
    /// A new `session.start` for a different identity force-ended this one to
    /// hold the single-active-session invariant (see ``start(_:)``). One session
    /// ended `superseded` is one grep away from the start that killed it.
    case superseded
    /// Found `active`/`paused` on disk at boot but not chosen as the single
    /// session to resume — swept by ``loadFromDisk()`` and run through the
    /// normal on_end pipeline so its audio isn't stranded.
    case orphaned
  }

  /// Called after every session end with the final session — the seam
  /// ``EarsDaemon`` hangs auto-transcription (`transcribe --session <id>`)
  /// off.
  public typealias EndedHook = @Sendable (Session) async -> Void

  private let dataRoot: URL
  private let clock: any NowProviding
  /// Mints a new session id — injected so tests get deterministic ids.
  private let makeID: @Sendable () -> String
  /// The live-feed publisher (revision assignment included); `nil` publishes
  /// nothing.
  private let bus: EventBus?
  private let log: @Sendable (String) -> Void
  /// `[earsd.sessions].ingest_close_grace_s`.
  private let graceSeconds: Double
  /// `[earsd.detection].idle_grace_s`: how long an app-detected session's
  /// configured `app:*` sources may go quiet before the daemon auto-ends it
  /// — the native-app mirror of ``graceSeconds``.
  private let appIdleGraceSeconds: Double
  /// `[earsd.sessions].rejoin_hold_s`: how long a browser-ended session is
  /// held paused before it really ends (see ``end(id:reason:)``). 0 disables.
  private let rejoinHoldSeconds: Double
  /// How long a browser-triggered session with a multi-party roster may run
  /// with no `browser:*` source before the daemon logs a loud warning
  /// (`session.browser_audio_missing`). 0 disables the watchdog.
  private let browserAudioWarnSeconds: Double
  /// Injectable wait, so orphan-grace tests never sleep real time.
  private let sleep: @Sendable (Double) async -> Void
  private let onEnded: EndedHook?
  /// `[earsd.sessions].local_sources`: locally-captured source ids folded into
  /// every *browser-triggered* session at start, so the host's own audio is
  /// transcribed alongside the extension's per-participant streams. Filtered
  /// through ``knownSourceIDs`` at inject time so an id the daemon isn't
  /// capturing is skipped rather than failing `transcribe --session`.
  private let localBrowserSources: [SourceID]
  /// Live lookup of the daemon's current source ids — the guard that keeps a
  /// configured local source from being attached to a session when it doesn't
  /// exist. `{ [] }` (the default) injects nothing, matching a registry built
  /// with no local sources.
  private let knownSourceIDs: @Sendable () async -> Set<SourceID>
  /// Starts capture for a session's sources (build-and-start the relevant
  /// `CaptureActor`s), keyed by session id so concurrent sessions sharing a
  /// source are ref-counted daemon-side. Called on `session.start` and on
  /// restart recovery for a still-active session. `EarsDaemon` supplies the
  /// real implementation; the default no-op keeps registry-only tests (no
  /// daemon) unchanged.
  private let startCapture: @Sendable (String, [SourceID]) async -> Void
  /// Stops and tears down capture for a session's sources, released daemon-side
  /// by the same ref-count. Called on `session.end` (before the ended hook, so
  /// each source's final chunk is flushed to disk before transcription runs).
  private let stopCapture: @Sendable (String, [SourceID]) async -> Void
  /// Shared with the retention sweeper: every write here drops the session
  /// from it, so the sweeper's next pass reads the new descriptor.
  private let descriptorCache: SessionStore.Cache?

  /// Live (active/paused) and recently-ended sessions, keyed by id. Ended
  /// sessions from *before* this boot stay on disk only.
  private var sessions: [String: Session] = [:]
  /// `(platform, externalID)` → live session id, for `session.start`'s
  /// idempotency. Ended sessions drop out — rejoining an ended session's
  /// identity starts a fresh one.
  private var byIdentity: [SessionIdentity: String] = [:]
  /// Live ingest streams per source, fed by `EarsDaemon`.
  private var liveIngest: [SourceID: Int] = [:]
  /// Membership tags from `ingest.open` that arrived before their identity's
  /// `session.start` — claimed by the session that declares the identity,
  /// dropped when the source's last live stream closes first.
  private var pendingIngestLinks: [SourceID: SessionIdentity] = [:]
  /// Grace-timer invalidation: a scheduled expiry only fires if the
  /// session's generation still matches (a re-opened stream bumps it). Shared
  /// by both ``IdleWatch`` cases. The two don't legitimately contend for one
  /// session's counter: ingest-idle only fires for a session carrying a live
  /// `browser:*` source, and an app-detected session never acquires one —
  /// `initialSources`'s `localBrowserSources` fold-in only runs for
  /// `trigger == .browserExtension`, and `link(source:to:)`'s ingest-tag join
  /// only ever sees identities the browser extension's own `ingest.open`
  /// tagged. ``isIdle(_:for:)`` also tests `trigger` for each watch, so the
  /// exclusion is structural rather than resting on that convention alone.
  private var graceGeneration: [String: Int] = [:]
  /// Configured `app:*` sources the activity monitor currently reports as
  /// live, fed by ``appAudioActivity(source:active:)``.
  private var activeAppAudio: Set<SourceID> = []
  /// Sessions the browser-audio watchdog has already warned about (one
  /// warning per session); cleared on end.
  private var browserAudioWarned: Set<String> = []
  /// Sessions with a browser-audio check already in flight, so roster churn
  /// arms at most one timer at a time.
  private var browserAudioCheckPending: Set<String> = []
  /// Sessions a client `session.end` is holding for a rejoin, keyed to the
  /// hold's generation: a rejoin or a real end clears the entry, so the
  /// scheduled finish becomes a no-op.
  private var rejoinHolds: [String: Int] = [:]
  private var rejoinHoldGeneration = 0

  public init(
    dataRoot: URL,
    clock: any NowProviding = SystemClock(),
    makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
    bus: EventBus? = nil,
    graceSeconds: Double = 120,
    appIdleGraceSeconds: Double = 90,
    rejoinHoldSeconds: Double = 0,
    browserAudioWarnSeconds: Double = 120,
    sleep: @escaping @Sendable (Double) async -> Void = { seconds in
      try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    },
    onEnded: EndedHook? = nil,
    localBrowserSources: [SourceID] = [],
    knownSourceIDs: @escaping @Sendable () async -> Set<SourceID> = { [] },
    startCapture: @escaping @Sendable (String, [SourceID]) async -> Void = { _, _ in },
    stopCapture: @escaping @Sendable (String, [SourceID]) async -> Void = { _, _ in },
    descriptorCache: SessionStore.Cache? = nil,
    log: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.dataRoot = dataRoot
    self.clock = clock
    self.makeID = makeID
    self.bus = bus
    self.graceSeconds = graceSeconds
    self.appIdleGraceSeconds = appIdleGraceSeconds
    self.rejoinHoldSeconds = rejoinHoldSeconds
    self.browserAudioWarnSeconds = browserAudioWarnSeconds
    self.sleep = sleep
    self.onEnded = onEnded
    self.localBrowserSources = localBrowserSources
    self.knownSourceIDs = knownSourceIDs
    self.startCapture = startCapture
    self.stopCapture = stopCapture
    self.descriptorCache = descriptorCache
    self.log = log
  }

  // MARK: - Startup

  /// Reloads sessions from disk — called once at daemon start. The
  /// single-active-session invariant applies here too: at most **one** session
  /// resumes. The most-recently-started live record is treated as the genuine
  /// in-progress call (a mid-session daemon restart) and resumes as-is —
  /// including capture of its (config-declared) sources, so a restart mid-call
  /// keeps recording. Every *other* `active`/`paused` record on disk is a stale
  /// leak from an earlier instance (the daemon died without a `session.end`) and
  /// is ended as ``EndReason/orphaned`` through the normal on_end pipeline, so
  /// its audio is transcribed rather than stranded — and can never claim
  /// capture actors ahead of a real session (#19/#24).
  ///
  /// A resumed *browser* session whose streams don't return starts its orphan
  /// grace clock from daemon boot, so even the survivor converges to `ended` if
  /// it's actually dead.
  ///
  /// A `session.toml` that exists but doesn't parse is **repaired**, not just
  /// skipped — see ``repairCorruptSession(id:error:)``: skipping alone left
  /// the directory's audio invisible to the retention sweeper (which reads
  /// the same descriptors) and therefore stranded forever.
  public func loadFromDisk() async {
    var corrupt: [(id: String, error: Error)] = []
    let live = SessionStore.readAll(
      dataRoot: dataRoot,
      cache: descriptorCache,
      onSkip: { id, error in corrupt.append((id, error)) }
    ).filter { $0.state != .ended }

    for (id, error) in corrupt {
      repairCorruptSession(id: id, error: error)
    }

    // The survivor: the most-recently-started live session. Ties (identical
    // `started`) resolve by id for determinism.
    let survivor = live.max {
      ($0.started, $0.id) < ($1.started, $1.id)
    }

    for session in live where session.id != survivor?.id {
      log(
        "boot: orphaning stale session \(session.id) identity=\(identityLabel(session)) "
          + "state=\(session.state.rawValue) age=\(ageSeconds(session)) "
          + "lastActivity=\(ISO8601InstantCodec.format(lastActivity(session))) "
          + "sources=\(sourceLabel(session)) rule=not-latest-active")
      sessions[session.id] = session
      if let identity = session.identity {
        byIdentity[identity] = session.id
      }
      do {
        _ = try await end(id: session.id, reason: .orphaned)
      } catch {
        log("boot: orphaning stale session \(session.id) failed: \(error)")
      }
    }

    guard let survivor else { return }
    log(
      "boot: resuming session \(survivor.id) identity=\(identityLabel(survivor)) "
        + "state=\(survivor.state.rawValue) age=\(ageSeconds(survivor)) "
        + "lastActivity=\(ISO8601InstantCodec.format(lastActivity(survivor))) "
        + "sources=\(sourceLabel(survivor)) rule=latest-active")
    sessions[survivor.id] = survivor
    if let identity = survivor.identity {
      byIdentity[identity] = survivor.id
    }
    if survivor.isBrowserSession {
      scheduleIdleExpiry(sessionID: survivor.id, watch: .ingest)
    }
    if survivor.trigger == .appDetected {
      scheduleIdleExpiry(sessionID: survivor.id, watch: .appAudio)
    }
    if survivor.state == .active {
      log("boot: resuming capture for session \(survivor.id) sources=\(sourceLabel(survivor))")
      await startCapture(survivor.id, survivor.sources)
    }
  }

  /// Quarantines an unparseable `session.toml` and writes a minimal **ended**
  /// record in its place, so the directory's audio re-enters retention.
  ///
  /// The unreadable original is preserved beside it as `session.toml.corrupt`
  /// (replacing any earlier quarantine) for diagnosis. The synthesized record
  /// is deliberately minimal — this boot's instant for `started`/`ended`, no
  /// identity, no sources — because nothing in the corrupt file can be
  /// trusted; its one job is to exist and be `ended`, which is what lets the
  /// eviction sweeper delete `sources/` at `ended + max_audio_age_seconds`
  /// instead of never. The repair is recorded in the session's `warnings`, so
  /// `session list`/`session.get` show it where a user looks.
  private func repairCorruptSession(id: String, error: Error) {
    let now = clock.now()
    let tomlURL = DataStoreLayout.sessionTomlFile(dataRoot: dataRoot, sessionID: id)
    let quarantineURL = tomlURL.appendingPathExtension("corrupt")
    do {
      if FileManager.default.fileExists(atPath: quarantineURL.path) {
        try FileManager.default.removeItem(at: quarantineURL)
      }
      try FileManager.default.moveItem(at: tomlURL, to: quarantineURL)
    } catch {
      log("boot: quarantining corrupt sessions/\(id)/session.toml failed: \(error)")
      return
    }
    let repaired = Session(
      id: id,
      title: "recovered session",
      state: .ended,
      started: now,
      ended: now,
      warnings: [
        "session.toml was unreadable at boot (\(error)); the original is preserved as "
          + "session.toml.corrupt and this minimal record re-entered the session into retention"
      ])
    do {
      try persist(repaired)
      log(
        "boot: repaired corrupt sessions/\(id)/session.toml — original preserved as "
          + "session.toml.corrupt, minimal ended record written (was: \(error))")
    } catch {
      log("boot: rewriting repaired sessions/\(id)/session.toml failed: \(error)")
    }
  }

  // MARK: - Lifecycle verbs

  /// `session.start`. Idempotent on `identity`: re-declaring a live session
  /// returns its current state (merging any newly-named sources) — the
  /// recovery path for service-worker eviction and daemon restart alike.
  /// Without an identity this creates a manual session.
  ///
  /// ## Single active session invariant
  ///
  /// A start for a *new* identity (or a manual start) **supersedes** any session
  /// still live: one user, one Mac, one call at a time. The superseded session
  /// is run through its full end pipeline (interval close, on_end, capture
  /// teardown — ``EndReason/superseded``)
  /// *before* the successor is created, so the new session rebuilds its capture
  /// actors against its own directory and the wrong-directory hazard (#19)
  /// becomes structurally impossible: at most one active session means exactly
  /// one legal session directory for any capture actor at any moment. A
  /// duplicate/racing start for the *same* identity is idempotent (handled
  /// above) and never supersedes itself, which absorbs extension reconnect churn
  /// (reconnects carry the same identity tag).
  public func start(_ params: SessionStartParams) async throws -> Session {
    try Self.validateOnEndStages(params.onEndStages)

    if let identity = params.identity,
      let existingID = byIdentity[identity],
      var existing = sessions[existingID],
      existing.state != .ended
    {
      if rejoinHolds.removeValue(forKey: existing.id) != nil {
        let now = clock.now()
        let gap =
          existing.intervals.last?.end.map { now.secondsSinceEpoch - $0.secondsSinceEpoch } ?? 0
        existing.intervals.append(SessionInterval(start: now))
        existing.state = .active
        appendEvent(existing.id, event: "interval_opened", at: now)
        try persist(existing)
        await publish(&existing)
        sessions[existing.id] = existing
        log(
          "session.start rejoin: session=\(existing.id) identity=\(identityLabel(existing)) "
            + "gap=\(Int(gap))s — continuing the held session")
      }
      let merged = mergeSources(params.sources + claimPendingLinks(for: identity), into: &existing)
      // A re-declare that names a chain replaces the original, so a caller
      // correcting itself with `[]` (or adding a chain) is honoured rather
      // than handed the stale declaration back. `nil` still means
      // "undeclared", so a reconnecting extension that never mentions stages
      // changes nothing.
      let restaged = params.onEndStages.map { $0 != existing.onEndStages } ?? false
      if restaged {
        existing.onEndStages = params.onEndStages
      }
      if merged || restaged {
        try persist(existing)
        await publish(&existing)
      }
      sessions[existing.id] = existing
      log(
        "session.start idempotent re-declare: session=\(existing.id) "
          + "identity=\(identityLabel(existing)) merged_sources=\(merged) "
          + "restaged=\(restaged) sources=\(sourceLabel(existing))")
      // Idempotent daemon-side: re-declaring the same session only starts
      // capture for sources it hasn't already claimed.
      await startCapture(existing.id, existing.sources)
      return existing
    }

    let now = clock.now()
    let identity = params.identity
    let trigger = params.trigger ?? .manual

    // Enforce the single-active-session invariant: supersede every session still
    // live before creating this one. Under the invariant there is at most one,
    // but sweep all defensively (sorted for a deterministic, oldest-first log).
    let newIdentityLabel = identity.map { "\($0.platform):\($0.externalID)" } ?? "-"
    let toSupersede = sessions.values
      .filter { $0.state != .ended }
      .sorted { ($0.started, $0.id) < ($1.started, $1.id) }
    for old in toSupersede {
      log(
        "session.start supersede: new_session_identity=\(newIdentityLabel) "
          + "superseded_session=\(old.id) superseded_identity=\(identityLabel(old)) "
          + "age=\(ageSeconds(old)) lastActivity=\(ISO8601InstantCodec.format(lastActivity(old))) "
          + "reason=superseded")
      do {
        _ = try await end(id: old.id, reason: .superseded)
      } catch {
        log("session.start supersede of \(old.id) failed: \(error)")
      }
    }
    // Tagged ingest streams that opened before this start claim their
    // membership now (see `link(source:to:)`).
    var declared = params.sources
    if let identity {
      for source in claimPendingLinks(for: identity) where !declared.contains(source) {
        declared.append(source)
      }
    }
    var session = Session(
      id: makeID(),
      identity: identity,
      title: params.title ?? Session.defaultTitle(identity: identity, started: now),
      state: .active,
      started: now,
      intervals: [SessionInterval(start: now)],
      sources: await initialSources(declared: declared, trigger: trigger),
      trigger: trigger,
      onEndStages: params.onEndStages)
    try persist(session)
    appendEvent(session.id, event: "started", at: now)
    appendEvent(session.id, event: "interval_opened", at: now)
    await publish(&session)
    sessions[session.id] = session
    if let identity {
      byIdentity[identity] = session.id
    }
    log(
      "session.start: session=\(session.id) identity=\(newIdentityLabel) "
        + "trigger=\(trigger.rawValue) sources=\(sourceLabel(session)) "
        + "superseded=\(toSupersede.count)")
    await startCapture(session.id, session.sources)
    if trigger == .browserExtension {
      scheduleBrowserAudioCheck(sessionID: session.id)
    }
    if trigger == .appDetected, appAudioIsQuiet(session) {
      scheduleIdleExpiry(sessionID: session.id, watch: .appAudio)
    }
    return session
  }

  /// `session.end`: closes the open interval, persists the final state, and
  /// fires the ended hook with the final session. Idempotent: ending an
  /// already-ended (still-known) session returns its final state.
  @discardableResult
  public func end(id: String, reason: EndReason = .client) async throws -> Session {
    try await end(id: id, reason: reason, allowHold: true)
  }

  private func end(id: String, reason: EndReason, allowHold: Bool) async throws -> Session {
    guard var session = knownSession(id) else {
      throw SessionRegistryError.notFound(id)
    }
    if session.state == .ended {
      return session
    }
    let now = clock.now()
    if allowHold, reason == .client, rejoinHoldSeconds > 0,
      session.trigger == .browserExtension, session.identity != nil
    {
      // A repeated end during the hold (extension reconnect churn) converges
      // on the hold already running rather than cutting it short.
      if rejoinHolds[id] != nil { return session }
      return try await hold(session, at: now)
    }
    rejoinHolds[id] = nil
    if closeOpenInterval(of: &session, at: now) {
      appendEvent(session.id, event: "interval_closed", at: now)
    }
    session.state = .ended
    session.ended = now

    reconcileRoster(&session)
    logRosterSummary(session)
    try persist(session)
    appendEvent(session.id, event: "ended", at: now, reason: reason.rawValue)
    await publish(&session)
    sessions[session.id] = session
    if let identity = session.identity, byIdentity[identity] == session.id {
      byIdentity[identity] = nil
    }
    graceGeneration[session.id] = nil
    browserAudioWarned.remove(session.id)
    browserAudioCheckPending.remove(session.id)

    // Stop and tear down capture before the ended hook runs, so each source's
    // in-progress chunk is flushed and indexed to disk before transcription
    // reads it. Browser sources are already stopped by their ingest close; the
    // controller no-ops on those and stops the session's local sources.
    await stopCapture(session.id, session.sources)

    if let onEnded {
      await onEnded(session)
    }
    return session
  }

  /// The first half of a browser client's `session.end`: the session is
  /// paused (interval closed, capture stopped) but not ended, and ends for
  /// real only if no `session.start` for the same identity arrives within
  /// ``rejoinHoldSeconds``. A Meet drop-and-rejoin re-declares the meeting
  /// seconds later; without the hold it became a second session, and the two
  /// wrote the same transcript and note paths, the later run reading the
  /// earlier one's published note as the user's notes.
  ///
  /// The hold is a `paused` state on disk, so a daemon restart inside it
  /// resumes the session and the orphan grace ends it through the pipeline.
  private func hold(_ held: Session, at now: Instant) async throws -> Session {
    var session = held
    if closeOpenInterval(of: &session, at: now) {
      appendEvent(session.id, event: "interval_closed", at: now)
    }
    session.state = .paused
    try persist(session)
    await publish(&session)
    sessions[session.id] = session
    rejoinHoldGeneration += 1
    let generation = rejoinHoldGeneration
    rejoinHolds[session.id] = generation
    log(
      "session.end held for rejoin: session=\(session.id) identity=\(identityLabel(session)) "
        + "hold=\(Int(rejoinHoldSeconds))s")
    await stopCapture(session.id, session.sources)
    let wait = sleep
    let seconds = rejoinHoldSeconds
    let id = session.id
    Task { [weak self] in
      await wait(seconds)
      await self?.finishHold(id: id, generation: generation)
    }
    return session
  }

  private func finishHold(id: String, generation: Int) async {
    guard rejoinHolds[id] == generation else { return }
    rejoinHolds[id] = nil
    log("session.end hold expired: session=\(id) — no rejoin, ending")
    do {
      _ = try await end(id: id, reason: .client, allowHold: false)
    } catch {
      log("session \(id) end after hold failed: \(error)")
    }
  }

  /// Records that this session's transcript completed **successfully** at
  /// `at` — the durable marker the retention sweeper keys off. Idempotent; a
  /// later successful re-transcription moves the marker forward. A no-op for an
  /// unknown session (nothing to mark).
  public func markTranscriptCompleted(id: String, at: Instant) {
    guard var session = knownSession(id) else { return }
    session.transcriptCompleted = at
    do {
      try persist(session)
    } catch {
      log("session \(id): persisting transcript-completed marker failed: \(error)")
    }
    sessions[session.id] = session
  }

  /// Replaces this session's pipeline issues with what the latest on-end
  /// chain reported. A no-op for an unknown session.
  public func recordPipelineIssues(id: String, issues: [PipelineIssue]) {
    guard var session = knownSession(id), session.pipelineIssues != issues else { return }
    session.pipelineIssues = issues
    do {
      try persist(session)
    } catch {
      log("session \(id): persisting pipeline issues failed: \(error)")
    }
    sessions[session.id] = session
  }

  /// Replaces the notes this session's latest successful summarize wrote.
  /// A no-op for an unknown session.
  public func recordPublishedNotes(id: String, notes: [String]) {
    guard var session = knownSession(id), session.publishedNotes != notes else { return }
    session.publishedNotes = notes
    do {
      try persist(session)
    } catch {
      log("session \(id): persisting published notes failed: \(error)")
    }
    sessions[session.id] = session
  }

  /// `session.pause`: closes the open interval. No-op success if already
  /// paused; `session_ended` if the session is over.
  public func pause(id: String) async throws -> Session {
    var session = try liveSession(id)
    guard session.state == .active else {
      return session  // already paused — converge, don't error
    }
    let now = clock.now()
    if closeOpenInterval(of: &session, at: now) {
      appendEvent(session.id, event: "interval_closed", at: now)
    }
    session.state = .paused
    try persist(session)
    await publish(&session)
    sessions[session.id] = session
    return session
  }

  /// `session.resume`: opens a new interval. No-op success if already
  /// active; `session_ended` if the session is over.
  public func resume(id: String) async throws -> Session {
    var session = try liveSession(id)
    guard session.state == .paused else {
      return session  // already active — converge, don't error
    }
    rejoinHolds[id] = nil
    let now = clock.now()
    session.intervals.append(SessionInterval(start: now))
    session.state = .active
    appendEvent(session.id, event: "interval_opened", at: now)
    try persist(session)
    await publish(&session)
    sessions[session.id] = session
    return session
  }

  /// `session.rename`. `ifRev` makes it a compare-and-set: a mismatch
  /// throws `conflict` instead of silently last-write-winning.
  public func rename(id: String, title: String, ifRev: Int?) async throws -> Session {
    guard var session = knownSession(id) else {
      throw SessionRegistryError.notFound(id)
    }
    if let ifRev, ifRev != session.rev {
      throw SessionRegistryError.conflict(
        "session '\(id)' is at rev \(session.rev), not \(ifRev)")
    }
    session.title = title
    try persist(session)
    appendEvent(session.id, event: "renamed", at: clock.now(), title: title)
    await publish(&session)
    sessions[session.id] = session
    return session
  }

  /// `session.attendee`: upsert by attendee `id`. Omitted fields keep the
  /// existing entry's values; a `source` link also joins the session's
  /// source list.
  public func upsertAttendee(_ params: SessionAttendeeParams) async throws -> Session {
    var session = try liveSession(params.session)
    let now = clock.now()

    var attendee =
      session.attendees.first(where: { $0.id == params.id })
      ?? SessionAttendee(id: params.id, joined: params.joined ?? now)
    let isNew = !session.attendees.contains(where: { $0.id == params.id })
    let hadLeft = attendee.left != nil

    if let displayName = params.displayName { attendee.displayName = displayName }
    if let joined = params.joined { attendee.joined = joined }
    if let left = params.left { attendee.left = left }
    if let source = params.source { attendee.source = source }
    // Omitted = "sender doesn't know": a later upsert without the field must
    // not erase the provenance the join declared.
    if let origin = params.origin { attendee.origin = origin }
    // Latched, never cleared: the client reports `self` on whichever upsert
    // happens to carry it, and a later upsert for the same attendee that
    // simply omits the field must not un-flag them.
    if let isLocal = params.isLocal, isLocal { attendee.isLocal = true }

    if let index = session.attendees.firstIndex(where: { $0.id == params.id }) {
      session.attendees[index] = attendee
    } else {
      session.attendees.append(attendee)
    }
    if let source = attendee.source {
      _ = mergeSources([source], into: &session)
    }

    // Trace every upsert so an empty `display_name`/`source` in session.toml is
    // attributable to "never sent" (recv_* is `-` on every upsert for this id)
    // vs "sent but not merged" (recv_* carried a value the stored field didn't
    // pick up) — issue #23's debug-logging requirement.
    log(
      "session.attendee upsert: session=\(session.id) attendee=\(params.id) new=\(isNew) "
        + "recv_display_name=\(logField(params.displayName)) "
        + "recv_source=\(logField(params.source?.rawValue)) "
        + "stored_display_name=\(logField(attendee.displayName)) "
        + "stored_source=\(logField(attendee.source?.rawValue))")

    try persist(session)
    if isNew {
      appendEvent(
        session.id, event: "attendee_joined", at: attendee.joined ?? now,
        attendee: attendee.id)
    }
    if !hadLeft, let left = attendee.left {
      appendEvent(session.id, event: "attendee_left", at: left, attendee: attendee.id)
    }
    await publish(&session)
    sessions[session.id] = session
    // A roster event is the watchdog's re-arm signal: a guest who joins (or
    // gets named) mid-session starts a fresh browser-audio clock.
    if session.trigger == .browserExtension && session.state != .ended {
      scheduleBrowserAudioCheck(sessionID: session.id)
    }
    return session
  }

  /// `session.list`: live + recently-ended sessions, sorted by start.
  /// Closed history is read from disk, not the socket.
  public func list() -> [Session] {
    sessions.values.sorted { $0.started < $1.started }
  }

  /// The live session id declared under `identity`, or `nil` when no live
  /// session has it — how `EarsDaemon.openIngestSource` resolves an ingest
  /// stream's membership tag to the session directory its audio lands in.
  public func sessionID(for identity: SessionIdentity) -> String? {
    byIdentity[identity]
  }

  /// `session.get`: a live/recent session, or (falling back) one read from
  /// disk.
  public func get(id: String) throws -> Session {
    guard let session = knownSession(id) else {
      throw SessionRegistryError.notFound(id)
    }
    return session
  }

  // MARK: - Ingest stream tracking (orphan grace)

  /// A live ingest stream opened for `source` — cancels any pending grace
  /// expiry for sessions that include it.
  ///
  /// A non-nil `session` is the client's membership tag: the daemon joins the
  /// source into that identity's live session itself (stashing the link until
  /// `session.start` arrives, if the open raced ahead of it). This is what
  /// keeps the ingest-idle grace policy sound when the client's own
  /// `session.attendee` source upserts never arrive — an MV3 service worker
  /// respawned mid-call has no session state to upsert from, but the tab's
  /// PCM keeps flowing with the tag attached.
  public func ingestStreamOpened(source: SourceID, session identity: SessionIdentity? = nil) async {
    liveIngest[source, default: 0] += 1
    if let identity {
      await link(source: source, to: identity)
    }

    // Scope the grace cancellation to the session this open's identity tag
    // resolves to — NOT every non-ended session whose roster happens to include
    // the (slot-style, non-unique) `source` label. Bumping the generation for
    // unrelated sessions sharing a `browser:meet:speaker-N` slot is exactly what
    // kept stale sessions perpetually alive (#24). With no tag, fall back to the
    // sessions that name the source (at most one under the single-active
    // invariant).
    let resolvedIdentity = identity.map { "\($0.platform):\($0.externalID)" } ?? "-"
    let resolvedSessions: [String]
    if let identity, let id = byIdentity[identity] {
      resolvedSessions = [id]
    } else {
      resolvedSessions = sessions.values
        .filter { $0.state != .ended && $0.sources.contains(source) }
        .map(\.id)
    }
    for id in resolvedSessions {
      // Bump the generation: any in-flight grace timer becomes a no-op.
      graceGeneration[id, default: 0] += 1
      log(
        "grace cancelled: session=\(id) cause=ingest.open source=\(source.rawValue) "
          + "resolved_identity=\(resolvedIdentity) generation=\(graceGeneration[id]!)")
    }
  }

  /// A live ingest stream closed for `source` — when this leaves a browser
  /// session with no live streams at all, its grace clock starts.
  ///
  /// A non-nil `session` is the same membership tag the stream's
  /// `ingest.open` carried, echoed here so the close is scoped exactly the
  /// way the open is (#24): the grace clock starts only for the session that
  /// identity resolves to — NOT every non-ended session whose roster happens
  /// to include the (slot-style, non-unique) `source` label, which would let
  /// an unrelated call's dying stream start (or re-arm) another session's
  /// grace. With no tag, fall back to the sessions that name the source (at
  /// most one under the single-active invariant).
  public func ingestStreamClosed(source: SourceID, session identity: SessionIdentity? = nil) {
    let remaining = max(0, (liveIngest[source] ?? 0) - 1)
    liveIngest[source] = remaining == 0 ? nil : remaining
    if remaining == 0 {
      // A tag whose stream died before its session.start ever arrived links
      // nothing — a later session must not adopt a source that isn't flowing.
      pendingIngestLinks[source] = nil
    }
    let affected: [Session]
    if let identity {
      affected = byIdentity[identity].flatMap { sessions[$0] }.map { [$0] } ?? []
    } else {
      affected = sessions.values.filter { $0.state != .ended && $0.sources.contains(source) }
    }
    for session in affected
    where session.state != .ended && session.isBrowserSession && !hasLiveIngest(session) {
      scheduleIdleExpiry(sessionID: session.id, watch: .ingest)
    }
  }

  private func hasLiveIngest(_ session: Session) -> Bool {
    session.sources.contains { (liveIngest[$0] ?? 0) > 0 }
  }

  /// Daemon-side membership: joins `source` into the live session declared
  /// under `identity`, or stashes the link for `start` to claim when the
  /// `ingest.open` raced ahead of the `session.start`.
  private func link(source: SourceID, to identity: SessionIdentity) async {
    guard let id = byIdentity[identity], var session = sessions[id], session.state != .ended
    else {
      pendingIngestLinks[source] = identity
      return
    }
    guard mergeSources([source], into: &session) else { return }
    do {
      try persist(session)
    } catch {
      log(
        "session \(session.id): persisting ingest-linked source \(source.rawValue) failed: \(error)"
      )
    }
    await publish(&session)
    sessions[session.id] = session
  }

  /// Claims (and clears) every pending ingest link stashed for `identity`,
  /// sorted for deterministic source order.
  private func claimPendingLinks(for identity: SessionIdentity) -> [SourceID] {
    let claimed = pendingIngestLinks.filter { $0.value == identity }.keys
      .sorted { $0.rawValue < $1.rawValue }
    for source in claimed { pendingIngestLinks[source] = nil }
    return claimed
  }

  // MARK: - App-audio activity tracking (app-idle grace)

  /// The meeting-activity monitor's feed: `active` transitions for one
  /// configured `app:*` source. Drives the app-idle auto-end policy for
  /// `app-detected` sessions; every other trigger ignores it (the daemon
  /// records, it doesn't decide).
  public func appAudioActivity(source: SourceID, active: Bool) {
    // Idempotent on repeated calls with the same state: the monitor reports
    // only confirmed edges, but this API tolerates a level-triggered caller
    // too, so a redundant `active: false` must not restart the grace clock —
    // that would let one keep an idle session alive forever.
    let changed =
      active ? activeAppAudio.insert(source).inserted : activeAppAudio.remove(source) != nil
    guard changed else { return }
    for session in sessions.values
    where session.state != .ended && session.trigger == .appDetected {
      guard appSources(of: session).contains(source) else { continue }
      if active {
        graceGeneration[session.id, default: 0] += 1
        log(
          "app-idle grace cancelled: session=\(session.id) source=\(source.rawValue) "
            + "generation=\(graceGeneration[session.id]!)")
      } else if appAudioIsQuiet(session) {
        scheduleIdleExpiry(sessionID: session.id, watch: .appAudio)
      }
    }
  }

  private func appSources(of session: Session) -> [SourceID] {
    session.sources.filter { $0.sourceClass == .app }
  }

  /// Whether every watched `app:*` source of `session` is currently silent.
  private func appAudioIsQuiet(_ session: Session) -> Bool {
    appSources(of: session).allSatisfy { !activeAppAudio.contains($0) }
  }

  // MARK: - Browser-audio watchdog

  /// Arm one browser-audio check `browserAudioWarnSeconds` from now, unless
  /// one is already pending. Armed at `session.start` and re-armed by every
  /// attendee upsert (a guest who joins mid-session restarts the clock), so
  /// there is no self-rescheduling loop — each check either warns, or waits
  /// for the next roster event to arm the next one.
  ///
  /// The 2026-07-24 Brivo call (browser/dev/captures/
  /// 2026-07-24-meet-collections-drift.md) ran 21 minutes with the extension's
  /// control channel healthy — session started, both names on the roster —
  /// while not one byte of remote audio arrived: Meet had migrated call audio
  /// off the RTP path the extension taps, silently. The daemon-visible shape
  /// of that failure is precise: a browser-triggered session whose roster
  /// proves a multi-party call (≥ 2 named attendees) but whose sources never
  /// gain a single `browser:*` entry. This watchdog makes that shape loud.
  private func scheduleBrowserAudioCheck(sessionID: String) {
    guard browserAudioWarnSeconds > 0,
      !browserAudioWarned.contains(sessionID),
      !browserAudioCheckPending.contains(sessionID)
    else { return }
    browserAudioCheckPending.insert(sessionID)
    let wait = sleep
    let seconds = browserAudioWarnSeconds
    Task { [weak self] in
      await wait(seconds)
      await self?.checkBrowserAudio(sessionID: sessionID)
    }
  }

  private func checkBrowserAudio(sessionID: String) {
    browserAudioCheckPending.remove(sessionID)
    guard let session = sessions[sessionID],
      session.state != .ended,
      session.trigger == .browserExtension,
      !browserAudioWarned.contains(sessionID)
    else { return }
    if session.sources.contains(where: { $0.sourceClass == .browser }) {
      // The extension delivered at least one per-participant stream; a stream
      // that later goes dead is CaptureActor's dry-spell watchdog's job.
      return
    }
    let namedAttendees = session.attendees.filter { !($0.displayName ?? "").isEmpty }.count
    // Fewer than 2 names doesn't prove a multi-party call (guest may still be
    // in the lobby) — stay quiet; the upsert that names them re-arms the check.
    guard namedAttendees >= 2 else { return }
    browserAudioWarned.insert(sessionID)
    log(
      "⚠ session.browser_audio_missing: session=\(sessionID) "
        + "named_attendees=\(namedAttendees) age=\(ageSeconds(session))s — "
        + "roster shows a multi-party call but no browser:* audio source ever opened; "
        + "remote participants are NOT being recorded "
        + "(extension audio path down — see "
        + "browser/dev/captures/2026-07-24-meet-collections-drift.md)")
  }

  // MARK: - Idle grace

  /// The two ways a live session falls quiet on its own. Both arm the same
  /// generation-gated timer and differ only in how long they wait, what
  /// "still quiet" means when it fires, and the reason they end with.
  private enum IdleWatch: Sendable {
    /// A browser-extension session whose `browser:*` streams have all closed.
    case ingest
    /// An app-detected session whose watched apps have all stopped capturing.
    case appAudio

    var reason: EndReason {
      switch self {
      case .ingest: .ingestIdle
      case .appAudio: .appIdle
      }
    }

    /// Log prefix, so the two timers stay distinguishable in the daemon log.
    var label: String {
      switch self {
      case .ingest: "ingest-idle"
      case .appAudio: "app-idle"
      }
    }
  }

  /// Whether `session` still qualifies for `watch`. Re-checked when the timer
  /// fires: the arming condition may have been undone while it slept. The
  /// trigger tests are what keep the two watches off each other's sessions,
  /// structurally rather than by convention.
  private func isIdle(_ session: Session, for watch: IdleWatch) -> Bool {
    switch watch {
    case .ingest:
      session.trigger != .appDetected && session.isBrowserSession && !hasLiveIngest(session)
    case .appAudio:
      session.trigger == .appDetected && appAudioIsQuiet(session)
    }
  }

  private func scheduleIdleExpiry(sessionID: String, watch: IdleWatch) {
    graceGeneration[sessionID, default: 0] += 1
    let generation = graceGeneration[sessionID]!
    let seconds =
      switch watch {
      case .ingest: graceSeconds
      case .appAudio: appIdleGraceSeconds
      }
    log(
      "\(watch.label) grace scheduled: session=\(sessionID) "
        + "deadline=\(ISO8601InstantCodec.format(clock.now().advanced(by: seconds))) "
        + "generation=\(generation)")
    let wait = sleep
    Task { [weak self] in
      await wait(seconds)
      await self?.expireIfStillIdle(sessionID: sessionID, watch: watch, generation: generation)
    }
  }

  private func expireIfStillIdle(sessionID: String, watch: IdleWatch, generation: Int) async {
    guard graceGeneration[sessionID] == generation,
      let session = sessions[sessionID],
      session.state != .ended,
      isIdle(session, for: watch)
    else {
      log(
        "\(watch.label) expiry no-op: session=\(sessionID) generation=\(generation) "
          + "current_generation=\(graceGeneration[sessionID].map(String.init) ?? "-")")
      return
    }
    log("\(watch.label) expiry firing: session=\(sessionID) generation=\(generation)")
    do {
      _ = try await end(id: sessionID, reason: watch.reason)
      log("session \(sessionID) ended: \(watch.label) past grace")
    } catch {
      log("session \(sessionID) \(watch.label) expiry failed: \(error)")
    }
  }

  // MARK: - Internals

  private func knownSession(_ id: String) -> Session? {
    if let session = sessions[id] { return session }
    return try? SessionStore.read(sessionID: id, dataRoot: dataRoot, cache: descriptorCache)
  }

  /// A session a lifecycle verb may still mutate.
  private func liveSession(_ id: String) throws -> Session {
    guard let session = knownSession(id) else {
      throw SessionRegistryError.notFound(id)
    }
    guard session.state != .ended else {
      throw SessionRegistryError.ended(id)
    }
    return session
  }

  /// Closes the open interval, if any. Returns whether one was closed.
  private func closeOpenInterval(of session: inout Session, at now: Instant) -> Bool {
    guard let index = session.intervals.lastIndex(where: { $0.end == nil }) else {
      return false
    }
    session.intervals[index].end = now
    return true
  }

  /// A new session's starting source list: the client-declared sources, plus
  /// (for browser-triggered sessions only) the configured ``localBrowserSources``
  /// that the daemon is actually capturing right now — the host's own mic
  /// joins the session so `transcribe --session` covers both sides. Non-browser
  /// (manual/CLI) sessions are left exactly as declared; a CLI caller names
  /// its own sources. Declared sources keep their order and precede the
  /// injected ones; duplicates are dropped.
  private func initialSources(declared: [SourceID], trigger: TriggerKind) async -> [SourceID] {
    guard trigger == .browserExtension, !localBrowserSources.isEmpty else {
      return declared
    }
    let known = await knownSourceIDs()
    var sources = declared
    for source in localBrowserSources
    where known.contains(source) && !sources.contains(source) {
      sources.append(source)
    }
    return sources
  }

  /// Rejects a declared `on_end_stages` the daemon could not actually run.
  ///
  /// Config entries are resolved leniently — a bad one is dropped with a boot
  /// warning an operator can read — but a *declared* chain arrives on a call
  /// whose caller can be told. So it is honoured exactly or refused: any
  /// entry `OnEndStage.resolveList` would drop fails the call, rather than
  /// the session quietly running a smaller chain than was asked for (a typo
  /// or an LLM-only chain would otherwise resolve to nothing at session end,
  /// with no transcript and no error). `[]` is the explicit opt-out and is
  /// always accepted.
  private static func validateOnEndStages(_ declared: [String]?) throws {
    guard let declared, !declared.isEmpty else { return }
    let problems = OnEndStage.resolveList(declared).problems
    guard problems.isEmpty else {
      throw SessionRegistryError.invalidRequest(
        "on_end_stages \(declared): " + problems.joined(separator: "; "))
    }
  }

  private func mergeSources(_ sources: [SourceID], into session: inout Session) -> Bool {
    var changed = false
    for source in sources where !session.sources.contains(source) {
      session.sources.append(source)
      changed = true
    }
    return changed
  }

  private func persist(_ session: Session) throws {
    try SessionStore.write(session, dataRoot: dataRoot, cache: descriptorCache)
  }

  /// Binding hints recovered from the session's attribution flight-recorder
  /// log (`attribution.jsonl`), for reconciliation. Best-effort by contract:
  /// a session with no log — or an unreadable one — reconciles from the
  /// roster alone, exactly as before hints existed; nothing here may block
  /// `session.end`.
  private func attributionEvidence(
    sessionID: String
  ) -> (hints: [AttributionBindingHint], speech: AttributionSpeechEvidence?) {
    let url = SessionAttributionLog.fileURL(dataRoot: dataRoot, sessionID: sessionID)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], nil) }
    return (
      AttributionBindingHints.parse(jsonl: text),
      AttributionBindingHints.speechEvidence(jsonl: text)
    )
  }

  /// Publishes the session as a revision-tagged state event, stamping the
  /// assigned revision into the object itself (result and notification carry
  /// the same `rev`).
  private func publish(_ session: inout Session) async {
    guard let bus else { return }
    let snapshot = session
    let rev = await bus.publishState { rev in
      var stamped = snapshot
      stamped.rev = rev
      return .session(stamped)
    }
    session.rev = rev
  }

  /// Best-effort `events.jsonl` append — never load-bearing.
  private func appendEvent(
    _ sessionID: String, event: String, at instant: Instant,
    attendee: String? = nil, title: String? = nil, reason: String? = nil
  ) {
    let entry = SessionEventLog.Entry(
      t: ISO8601InstantCodec.format(instant), event: event, attendee: attendee,
      title: title, reason: reason)
    do {
      try SessionEventLog.append(entry, dataRoot: dataRoot, sessionID: sessionID)
    } catch {
      log("session \(sessionID): events.jsonl append failed: \(error)")
    }
  }

  /// Renders an optional string for a log line: the quoted value, or `-` for
  /// nil/empty — so "field absent" and "field present" read distinctly.
  private func logField(_ value: String?) -> String {
    guard let value, !value.isEmpty else { return "-" }
    return "\"\(value)\""
  }

  /// Derives the session's speaker map, warnings, and — when nothing ever
  /// named it — its title, from the final roster.
  ///
  /// Runs at `session.end`, on the last state before anything downstream
  /// reads it: `transcribe` labels turns from ``Session/speakers``, and every
  /// published path interpolates ``Session/title``. Doing it here rather than
  /// live means it sees the *whole* call — an attendee who joins late, a
  /// binding made and then contradicted — instead of deciding on partial
  /// evidence and never revisiting it.
  ///
  /// **Title precedence.** A title anyone else established wins outright, and
  /// the roster is consulted only for a session still carrying the platform's
  /// own default. That default is regenerated and compared rather than
  /// tracked with a flag, so the order needs no extra state: the extension's
  /// meeting-name scrape (`MeetMeetingTitleWatcher` → `session.rename`) and a
  /// manual rename both take precedence simply by having changed the title
  /// away from it. The roster is the last resort before an opaque meeting id.
  private func reconcileRoster(_ session: inout Session) {
    let evidence = attributionEvidence(sessionID: session.id)
    let outcome = RosterReconciler.reconcile(
      attendees: session.attendees, sources: session.sources, sessionStart: session.started,
      hints: evidence.hints, speech: evidence.speech)
    session.speakers = outcome.speakers
    session.warnings = outcome.warnings
    // Stamp which derivation produced this map, so `transcribe` can tell a
    // current map from one a since-fixed reconciler left behind and re-derive
    // the stale one.
    session.reconcilerVersion = RosterReconciler.version
    // The reconciler's local-participant conclusion is written back onto the
    // roster — in both directions. Setting the concluded row records the
    // answer, so `session.toml` carries the conclusion and not just the
    // evidence for it; clearing every other row is what makes the upsert
    // latch above (set-once, so a client omitting `self` can't un-flag
    // anyone) revisable after all: the registry never un-flags on a client's
    // say-so, but a reconciliation that showed the flag impossible does, and
    // its evidence is persisted in `warnings` (``RosterReconciler/LocalResolution/revised``).
    if let localID = outcome.localAttendeeID {
      for index in session.attendees.indices {
        session.attendees[index].isLocal = session.attendees[index].id == localID
      }
    }

    let speakerMap = outcome.speakers
      .map { "\($0.source.rawValue)→\"\($0.name)\"(\($0.confidence.rawValue))" }
      .joined(separator: ",")
    log(
      "session.end reconciled: session=\(session.id) "
        + "local=\(logField(outcome.localAttendeeID))(\(outcome.localResolution.rawValue)) "
        + "speakers=\(speakerMap.isEmpty ? "-" : speakerMap) "
        + "warnings=\(outcome.warnings.count)")
    for warning in outcome.warnings {
      log("session.end warning: session=\(session.id) \(warning)")
    }

    guard session.hasDefaultTitle else { return }
    guard
      let derived = RosterReconciler.derivedTitle(
        attendees: session.attendees, localAttendeeID: outcome.localAttendeeID)
    else { return }
    log(
      "session.end titled from roster: session=\(session.id) "
        + "title=\"\(derived)\" (was the platform default \"\(session.title)\")")
    session.title = derived
    appendEvent(session.id, event: "renamed", at: session.ended ?? session.started, title: derived)
  }

  /// At session end, log which attendees resolved a name and a source and which
  /// are still unresolved (name and/or source missing). This makes an
  /// unresolved attendee an explicit, greppable fact rather than a silent empty
  /// string in session.toml (issue #23's acceptance criterion + roster-summary
  /// logging requirement).
  private func logRosterSummary(_ session: Session) {
    let withName = session.attendees.filter { !($0.displayName ?? "").isEmpty }.count
    let withSource = session.attendees.filter { $0.source != nil }.count
    let unresolved = session.attendees
      .filter { ($0.displayName ?? "").isEmpty || $0.source == nil }
      .map { attendee in
        let hasName = !(attendee.displayName ?? "").isEmpty
        let hasSource = attendee.source != nil
        return "\(attendee.id)(name=\(hasName ? "yes" : "no"),source=\(hasSource ? "yes" : "no"))"
      }
    log(
      "session.end roster summary: session=\(session.id) attendees=\(session.attendees.count) "
        + "with_name=\(withName) with_source=\(withSource) "
        + "unresolved=\(unresolved.isEmpty ? "-" : unresolved.joined(separator: ","))")
  }

  // MARK: - Log helpers

  /// `platform:external_id`, or `-` for a manual session — a stable, greppable
  /// identity token for the supersede/boot logs.
  private func identityLabel(_ session: Session) -> String {
    session.identity.map { "\($0.platform):\($0.externalID)" } ?? "-"
  }

  /// A comma-joined source list, or `-` when empty.
  private func sourceLabel(_ session: Session) -> String {
    session.sources.isEmpty ? "-" : session.sources.map(\.rawValue).joined(separator: ",")
  }

  /// Whole seconds since this session started, at the current clock — how a
  /// weeks-old "active" session reads as anomalous in the boot/supersede logs.
  private func ageSeconds(_ session: Session) -> Int {
    Int(clock.now().interval(since: session.started))
  }

  /// The most recent interval boundary (or `started` if none) — the session's
  /// last observable activity, surfaced alongside age in the supersede/boot logs.
  private func lastActivity(_ session: Session) -> Instant {
    var latest = session.started
    for interval in session.intervals {
      latest = max(latest, interval.start)
      if let end = interval.end {
        latest = max(latest, end)
      }
    }
    return latest
  }
}
