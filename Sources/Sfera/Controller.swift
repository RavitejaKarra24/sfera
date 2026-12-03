import AppKit
import AVFoundation
import CoreAudio
import Observation
import SferaCore
import ServiceManagement
import Synchronization

/// Listens to everything the Mac plays and spatialises it for headphones.
///
/// - **With BlackHole:** the Mac's output is pointed at BlackHole and Sfera reads all of its
///   channels, so Apple Music's Atmos (a 9.1.6 bed), a film's 5.1 and plain stereo arrive as
///   they are. Your previous output comes back when Sfera stops or quits.
/// - **Without:** a process tap captures every app's stereo mix.
///
/// Event-driven: Core Audio listeners for the default output, the device list and rates.
/// The only timer is a 1 Hz watchdog while listening (and the meters while the panel is open).
///
/// Sessions are built and torn down on a background queue: Core Audio can block for minutes
/// while macOS shows a permission prompt, and the menu bar (and Quit) must keep working.
@MainActor
@Observable
final class Controller {
    enum Route: Equatable { case none, loopback, tap }

    static let blackHoleURL = URL(string: "https://existential.audio/blackhole/")!
    /// BlackHole's slider when a session starts: the middle (−32 dB), so the volume keys
    /// have room both ways.
    static let loopbackStartVolume: Float32 = 0.5

    // MARK: Preferences

    var settings = LiveSettings() {
        didSet {
            session?.update(settings)
            persist()
            if settings != oldValue { noteSettingsChange(from: oldValue) }
        }
    }
    var listenOnLaunch = true {
        didSet {
            persist()
            if oldValue != listenOnLaunch { Log.write(.user, "listen when Sfera opens: \(listenOnLaunch ? "on" : "off")") }
        }
    }
    /// Use BlackHole (when installed) so surround and Atmos keep every channel.
    var useLoopback = true {
        didSet {
            persist()
            guard oldValue != useLoopback else { return }
            Log.write(.user, "BlackHole route: \(useLoopback ? "on" : "off")")
            if useLoopback { failedLoopbackUID = nil; loopbackFailures = 0 }
            if wantsOn { restart("the BlackHole switch changed") }
        }
    }

    // MARK: State

    private(set) var wantsOn = false
    private(set) var route: Route = .none
    private(set) var outputName: String?
    private(set) var loopbackName: String?
    /// Name of the loopback device the running session actually reads (may differ from best available).
    private(set) var activeLoopbackName: String?
    /// What is arriving: "Atmos", "7.1", "5.1", "3.1" or "Stereo".
    private(set) var incoming = "Stereo"
    private(set) var activeChannels: UInt32 = 0
    private(set) var receiving = false
    private(set) var everReceived = false
    private(set) var tapSilenceHint = false
    private(set) var microphoneDenied = false
    /// You picked a real output while on BlackHole: stay stereo until BlackHole is picked again.
    private(set) var loopbackDeclined = false
    private(set) var awaitingPermission = false
    /// Output level 0…1, only updated while the panel is open.
    private(set) var level: Float = 0
    var errorMessage: String?
    private(set) var loginErrorMessage: String?

    /// The panel is on screen: meters run at 20 Hz; otherwise nothing ticks but the watchdog.
    /// Which page of the panel is showing (UI only, not persisted).
    var panelPage: PanelPage = .main
    enum PanelPage { case main, settings }

    var panelVisible = false { didSet { if oldValue != panelVisible { scheduleTimer() } } }

    @ObservationIgnored private var session: Session?
    /// IO cycles of the running session (probes).
    var ioCycles: Int { session?.callbacks ?? 0 }
    /// The device Sfera is playing to (probes).
    var sessionOutput: AudioDeviceID? { session?.output }
    /// Peak of what the running session reads from its source (probes).
    var sessionInputPeak: Float { session?.spatializer.inputPeak ?? 0 }
    @ObservationIgnored private var listeners: [Devices.Listener] = []
    @ObservationIgnored private var routeListeners: [Devices.Listener] = []
    @ObservationIgnored private var dataSourceListeners: [AudioDeviceID: Devices.Listener] = [:]
    @ObservationIgnored private var knownSpeakerState: [AudioDeviceID: Bool] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCallbacks = 0
    @ObservationIgnored private var stalledTicks = 0
    @ObservationIgnored private var lastAudio = Date.distantPast
    @ObservationIgnored private var startedAt = Date.distantPast
    /// Builds and tears down sessions, in order, off the main thread.
    @ObservationIgnored private let routing = DispatchQueue(label: "dev.sfera.routing", qos: .userInitiated)
    /// Bumped by every teardown; a session that finishes opening for an older one is discarded.
    @ObservationIgnored private var generation = 0
    private final class AtomicInt: @unchecked Sendable {
        private let value = Atomic<Int>(0)
        func store(_ v: Int) { value.store(v, ordering: .releasing) }
        func load() -> Int { value.load(ordering: .acquiring) }
    }
    /// Cross-thread mirror of `generation` so stale builds are skipped before creating Core Audio I/O.
    @ObservationIgnored private let activeGeneration = AtomicInt()
    /// A session is being built on `routing`.
    @ObservationIgnored private var opening = false
    @ObservationIgnored private var openingSince = Date.distantPast
    /// The Mac's output changed while a session was opening; re-check once it's open.
    @ObservationIgnored private var outputChangedWhileOpening = false
    /// Opening has taken more than a few seconds (usually a permission prompt).
    private(set) var openingSlow = false
    /// The watchdog stopped a dead session (or an initial open failed) and is waiting to try again.
    private(set) var waitingToRetry = false
    private enum RetryReason: Equatable { case none, initialOpen, audioStopped }
    @ObservationIgnored private var retryReason: RetryReason = .none
    @ObservationIgnored private var nextAttempt = Date.distantPast
    /// Consecutive watchdog restarts without a healthy session in between.
    @ObservationIgnored private var watchdogRestarts = 0
    /// Waits before each watchdog retry; after the last one Sfera stops and says why.
    static let retryDelays: [TimeInterval] = [3, 10, 30]
    @ObservationIgnored private var lastStatusLog = Date.distantPast
    @ObservationIgnored private var persisting = true
    /// In-memory recovery/preference state for non-persisting controllers (probes), so they
    /// never touch or corrupt the live app's UserDefaults.
    @ObservationIgnored private var localRestoreUID: String?
    @ObservationIgnored private var localRestoreVolume: Devices.VolumeState?
    @ObservationIgnored private var localPreferredUID: String?
    /// Pre-Sfera rates/layout to restore when leaving loopback (Off / Quit / tap handoff).
    @ObservationIgnored private var priorDeviceProperties: Session.DeviceProperties?
    /// BlackHole routes that failed in a row; the first failure is retried before stereo.
    @ObservationIgnored private var loopbackFailures = 0
    /// UID of the loopback device that failed twice and fell back to tap, so unrelated device
    /// events don't keep interrupting working stereo to reopen the same failing device.
    @ObservationIgnored private var failedLoopbackUID: String?
    @ObservationIgnored private var revertingOpenAtLogin = false

    // Diagnostics: see `Log`. None of this runs on the audio thread.
    @ObservationIgnored private let playerWatch = PlayerWatch()
    /// Devices seen so far and when they appeared (to tell a plug-in from your choice).
    @ObservationIgnored private var knownDevices: [AudioDeviceID: (name: String, since: Date)] = [:]
    @ObservationIgnored private var lastMacOutput: AudioDeviceID?
    /// The Mac output Sfera itself just set (so the listener doesn't log it as yours).
    @ObservationIgnored private var expectedMacOutput: AudioDeviceID?
    @ObservationIgnored private var health = Health()
    /// When the health monitor rebuilt the route (at most 3 in 5 minutes).
    @ObservationIgnored private var heals: [Date] = []
    @ObservationIgnored private var systemObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var settingsLogFrom: LiveSettings?
    @ObservationIgnored private var settingsLogTask: Task<Void, Never>?
    @ObservationIgnored private var openRequested = Date.distantPast

    /// What the health monitor knows about the running session (reset per session).
    private struct Health {
        var sound = false
        var silentSeconds = 0
        /// Seconds with sound in and nothing out.
        var mutedSeconds = 0
        var inMax: Float = 0, outMax: Float = 0
        var lastBeat = Date()
        var beatCycles = 0
        var faults = 0, inputFaults = 0
        var overloadsLogged = 0
        var droppedOutputsLogged = 0
        var lastOverloadLog = Date.distantPast
        var checking = false
        var nextCheck = Date.distantPast
        var checkDelay: TimeInterval = 0
        var gaveUp = false
    }
    /// Anything above −120 dBFS is sound.
    static let silence: Float = 1e-6
    /// Seconds of digital silence before the monitor calls it silence.
    static let silentAfter = 3

    private enum Key {
        static let settings = "listen.settings", autostart = "listen.autostart", loopback = "listen.useLoopback"
        /// Device to hand the Mac's output back to (also after a crash).
        static let restore = "listen.restoreOutputUID"
        /// BlackHole's volume before Sfera set it to the middle (also after a crash). The
        /// slider is shared: another app reading BlackHole (Downmix) hears it too.
        static let restoreVolume = "listen.restoreLoopbackVolume"
        /// The device you listen on: the one you picked or plugged in. A fallback to the
        /// speakers (headphones unplugged) never overwrites it.
        static let preferred = "listen.preferredOutputUID"
        /// Set while running; still set at launch means the last run didn't quit normally.
        static let running = "listen.running"
        static let lastLaunch = "listen.lastLaunch"
    }

    init(persisting: Bool = true) {
        self.persisting = persisting
        guard persisting else { return }
        let d = UserDefaults.standard
        if let data = d.data(forKey: Key.settings), let saved = try? JSONDecoder().decode(LiveSettings.self, from: data) {
            settings = saved
        }
        if d.object(forKey: Key.autostart) != nil { listenOnLaunch = d.bool(forKey: Key.autostart) }
        if d.object(forKey: Key.loopback) != nil { useLoopback = d.bool(forKey: Key.loopback) }
    }

    private func persist() {
        guard persisting else { return }
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(settings) { d.set(data, forKey: Key.settings) }
        d.set(listenOnLaunch, forKey: Key.autostart)
        d.set(useLoopback, forKey: Key.loopback)
    }

    // MARK: - Recovery & preference storage (persisted for app, in-memory for probes)

    private func savedRestoreUID() -> String? {
        persisting ? UserDefaults.standard.string(forKey: Key.restore) : localRestoreUID
    }

    private func setSavedRestoreUID(_ uid: String?) {
        if persisting {
            if let uid { UserDefaults.standard.set(uid, forKey: Key.restore) }
            else { UserDefaults.standard.removeObject(forKey: Key.restore) }
        } else {
            localRestoreUID = uid
        }
    }

    private func savedRestoreVolume() -> Devices.VolumeState? {
        guard persisting else { return localRestoreVolume }
        let d = UserDefaults.standard
        if let data = d.data(forKey: Key.restoreVolume),
           let state = try? JSONDecoder().decode(Devices.VolumeState.self, from: data) {
            return state
        }
        // Backwards compatibility with older float-only recovery records.
        if d.object(forKey: Key.restoreVolume) is NSNumber, let loop = Devices.loopback(), let uid = Devices.uid(loop) {
            let v = d.float(forKey: Key.restoreVolume)
            var state = Devices.VolumeState(uid: uid)
            state.output.volumes[kAudioObjectPropertyElementMain] = v
            state.input.volumes[kAudioObjectPropertyElementMain] = v
            return state
        }
        return nil
    }

    private func setSavedRestoreVolume(_ state: Devices.VolumeState?) {
        if persisting {
            let d = UserDefaults.standard
            if let state, let data = try? JSONEncoder().encode(state) {
                d.set(data, forKey: Key.restoreVolume)
            } else {
                d.removeObject(forKey: Key.restoreVolume)
            }
        } else {
            localRestoreVolume = state
        }
    }

    private func savedPreferredUID() -> String? {
        persisting ? UserDefaults.standard.string(forKey: Key.preferred) : localPreferredUID
    }

    private func setSavedPreferredUID(_ uid: String?) {
        if persisting {
            if let uid { UserDefaults.standard.set(uid, forKey: Key.preferred) }
            else { UserDefaults.standard.removeObject(forKey: Key.preferred) }
        } else {
            localPreferredUID = uid
        }
    }

    private func bumpGeneration() -> Int {
        generation += 1
        activeGeneration.store(generation)
        return generation
    }

    deinit {
        timer?.invalidate()
        let center = NSWorkspace.shared.notificationCenter
        for observer in systemObservers { center.removeObserver(observer) }
    }

    /// App launched.
    func launch() {
        loopbackName = Devices.loopback().map(Devices.name)
        logLaunch()
        for d in Devices.all() where Devices.transport(d) != kAudioDeviceTransportTypeAggregate {
            knownDevices[d] = (Devices.name(d), .distantPast)
        }
        syncDataSourceListeners()
        lastMacOutput = Devices.defaultOutput()
        listeners = [
            Devices.onDefaultOutputChange { [weak self] in Task { @MainActor in self?.defaultOutputChanged() } },
            Devices.onDeviceListChange { [weak self] in Task { @MainActor in self?.deviceListChanged() } },
        ].compactMap { $0 }
        playerWatch.onChange = { [weak self] old, new in self?.playersChanged(from: old, to: new) }
        let center = NSWorkspace.shared.notificationCenter
        systemObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                Log.write(.system, "Mac going to sleep")
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wokeUp() }
            },
        ]
        if listenOnLaunch { start() } else {   // e.g. after a crash on BlackHole
            restoreMacOutput()
            restoreLoopbackVolume()
        }
    }

    /// App is quitting: hand the Mac's output back, and give the session up to 2 s to close.
    func shutdown() {
        Log.write(.app, "quit")
        stop()
        settingsLogTask?.cancel()
        settingsLogTask = nil
        listeners = []
        dataSourceListeners = [:]
        let center = NSWorkspace.shared.notificationCenter
        for observer in systemObservers { center.removeObserver(observer) }
        systemObservers = []
        let closed = DispatchSemaphore(value: 0)
        routing.async { closed.signal() }
        _ = closed.wait(timeout: .now() + 2)
        if persisting { UserDefaults.standard.set(false, forKey: Key.running) }
        Log.flush()
    }

    // MARK: - Commands

    func setOn(_ on: Bool) {
        Log.write(.user, on ? "turned on" : "turned off")
        watchdogRestarts = 0
        loopbackFailures = 0
        failedLoopbackUID = nil
        on ? start() : stop()
    }

    func toggleSpatial() { settings.spatial.toggle() }

    func resetTuning() {
        Log.write(.user, "reset tuning")
        let spatial = settings.spatial, room = settings.renderMode, renderer = settings.renderer
        settings = LiveSettings()
        settings.spatial = spatial
        settings.renderMode = room
        settings.renderer = renderer
    }

    // MARK: - What the panel shows

    /// Big line: what is arriving.
    var headline: String {
        guard wantsOn else { return "Off" }
        guard route != .none else { return awaitingPermission ? "Allow access" : "Starting…" }
        guard receiving else { return "Ready" }
        return incoming
    }

    /// One short line under it.
    var detail: String {
        guard wantsOn else { return "Turn on to spatialise everything you play" }
        guard route != .none else {
            if awaitingPermission { return "macOS counts BlackHole as a microphone. Nothing is recorded." }
            if waitingToRetry {
                return retryReason == .initialOpen
                    ? "Couldn't open \(outputName ?? "your output") · trying again"
                    : "Audio stopped on \(outputName ?? "your output") · trying again"
            }
            if openingSlow { return "Waiting for macOS · if a permission prompt is open, answer it" }
            return "Connecting to your output…"
        }
        if !receiving {
            if tapSilenceHint {
                return "No sound yet? Allow Sfera under Privacy & Security › Screen & System Audio Recording"
            }
            return "Play something in any app"
        }
        let what = incoming == "Stereo"
            ? (settings.upmix.generateLFE ? "Upmixed to 7.1.4" : "Upmixed to 7.0.4")
            : Layout.describeBed(activeChannels: activeChannels)
        return settings.spatial ? "\(what) · rendered for headphones" : "Original · loudness-matched"
    }

    /// Where the sound goes, or why it's stereo only.
    var routeNote: String? {
        guard route != .none else { return nil }
        switch route {
        case .loopback: return "\(activeLoopbackName ?? loopbackName ?? "BlackHole") → \(outputName ?? "output")"
        case .tap:
            if loopbackName == nil { return "Stereo only · install BlackHole 16ch for Atmos and surround" }
            if !useLoopback { return "Stereo only · BlackHole is off in Settings" }
            if loopbackDeclined { return "Stereo to \(outputName ?? "your output") · pick \(loopbackName ?? "BlackHole") in Sound for surround" }
            if microphoneDenied { return "Stereo only · allow Sfera under Privacy & Security › Microphone for surround" }
            return "Stereo → \(outputName ?? "output")"
        case .none: return nil
        }
    }

    var routeNeedsAttention: Bool {
        route == .tap && (loopbackName == nil || microphoneDenied || loopbackDeclined)
    }

    // MARK: - Routing

    func start() {
        wantsOn = true
        errorMessage = nil
        waitingToRetry = false
        retryReason = .none
        loopbackName = Devices.loopback().map(Devices.name)
        playerWatch.start()
        if useLoopback, !loopbackDeclined, let loop = Devices.loopback(),
           Devices.uid(loop) != failedLoopbackUID {
            startLoopback(loop)
        } else {
            startTap()
        }
        scheduleTimer()
    }

    func stop() {
        wantsOn = false
        loopbackDeclined = false
        waitingToRetry = false
        retryReason = .none
        watchdogRestarts = 0
        teardown()
        playerWatch.stop()
        restoreMacOutput()
        restoreLoopbackVolume()
        restoreDeviceProperties()
        scheduleTimer()
    }

    /// Tears the route down and builds it again; every caller says why.
    private func restart(_ why: String) {
        Log.write(.route, "rebuilding: \(why)")
        teardown()
        start()
    }

    private func teardown() {
        _ = bumpGeneration()
        opening = false
        openingSlow = false
        if let old = session {
            Log.write(.route, "closed route to \(Devices.name(old.output)) after \(LogFormat.seconds(Date().timeIntervalSince(startedAt))) · IO cycles \(old.callbacks) · overloads \(old.overloads)\(old.spatializer.faults > 0 ? " · DSP resets \(old.spatializer.faults)" : "")")
            session = nil
            routing.async { old.stop() }
        }
        routeListeners = []
        route = .none
        activeLoopbackName = nil
        receiving = false
        everReceived = false
        tapSilenceHint = false
        lastAudio = .distantPast
        activeChannels = 0
        level = 0
    }

    /// Surround: the Mac plays into BlackHole; Sfera reads every channel and plays the
    /// binaural result to your headphones.
    private func startLoopback(_ loop: AudioDeviceID) {
        // Coexistence policy: never open or alter a loopback already read by another renderer
        // (e.g. Downmix) — applies on launch, manual start, and background rebuilds alike.
        let others = Devices.otherCapturers(of: loop)
        if !others.isEmpty {
            let who = ListFormatter.localizedString(byJoining: others)
            Log.write(.route, "not opening \(Devices.name(loop)): \(who) is using it")
            errorMessage = "\(who) is using \(Devices.name(loop)). Turn it off, then turn Sfera on."
            wantsOn = false
            waitingToRetry = false
            retryReason = .none
            playerWatch.stop()
            scheduleTimer()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            guard !awaitingPermission else { return }
            awaitingPermission = true
            let permGen = generation
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.awaitingPermission = false
                    guard permGen == self.generation, self.wantsOn, self.session == nil, !self.opening else { return }
                    self.start()
                }
            }
            return
        case .denied, .restricted:
            microphoneDenied = true
            Log.write(.route, "microphone permission denied; BlackHole can't be read, using stereo")
            startTap()
            return
        default:
            microphoneDenied = false
        }
        guard let (out, why) = chooseRealOutput(excluding: loop) else {
            Log.write(.route, "no headphones or speakers to play to")
            errorMessage = "Sfera couldn't find headphones or speakers to play to."
            startTap()
            return
        }
        outputName = Devices.name(out)
        if !Devices.isSpeakerOutput(out) { remember(out) }
        // Don't switch the Mac's default output to BlackHole until the session is actually open
        // and ready (so open failures or slow prompts never mute the Mac).
        Log.write(.route, "opening \(Devices.name(loop)) → \(Devices.describe(out)) · \(why)")
        open(.loopback(loop, output: out))
    }

    /// Stereo: tap every app except Sfera and play to the real output.
    private func startTap() {
        restoreMacOutput()
        restoreLoopbackVolume()
        restoreDeviceProperties()
        let loop = Devices.loopback()
        let current = Devices.defaultOutput().flatMap { Devices.isLoopback($0) ? nil : $0 }
        // A virtual output you picked (not a loopback) is kept; real devices follow the policy.
        let picked = current.flatMap { Devices.isPhysicalOutput($0) ? nil : ($0, "the Mac's output (virtual)") }
            ?? chooseRealOutput(excluding: loop ?? AudioDeviceID(kAudioObjectUnknown))
        guard let (target, why) = picked else {
            Log.write(.route, "no headphones or speakers to play to; turning off")
            errorMessage = "Sfera couldn't find headphones or speakers to play to."
            wantsOn = false
            playerWatch.stop()
            scheduleTimer()
            return
        }
        outputName = Devices.name(target)
        if Devices.isPhysicalOutput(target), !Devices.isSpeakerOutput(target) { remember(target) }
        if Devices.defaultOutput() != target {
            if !setMacOutput(target) {
                Log.write(.route, "warning: couldn't move Mac default output to \(Devices.name(target)) for tap")
            }
        }
        Log.write(.route, "opening stereo tap → \(Devices.describe(target)) · \(why)")
        open(.tap(output: target))
    }

    private enum Opening: Sendable {
        case loopback(AudioDeviceID, output: AudioDeviceID)
        case tap(output: AudioDeviceID)
    }

    /// Builds the session on `routing`, then finishes on the main actor.
    private func open(_ what: Opening) {
        let generation = bumpGeneration()
        let activeGen = activeGeneration
        opening = true
        openingSince = Date()
        openRequested = openingSince
        outputChangedWhileOpening = false
        let settings = self.settings
        routing.async { [weak self] in
            // Skip stale opens before touching Core Audio at all.
            guard activeGen.load() == generation else { return }
            let result = Result<Session, any Error> {
                switch what {
                case .loopback(let loop, let out): try Session(source: .loopback(loop), output: out, settings: settings)
                case .tap(let out): try Session(source: .tap, output: out, settings: settings)
                }
            }
            // If superseded while building, tear down immediately on the routing queue.
            if activeGen.load() != generation {
                if case .success(let stale) = result {
                    stale.stop()
                    if let props = stale.priorProperties { Session.restoreDeviceProperties(props) }
                }
                return
            }
            Task { @MainActor in self?.opened(what, result, generation: generation) }
        }
    }

    private func opened(_ what: Opening, _ result: Result<Session, any Error>, generation: Int) {
        guard generation == self.generation, wantsOn else {
            // Stopped or rerouted while this one was opening.
            if case .success(let stale) = result {
                routing.async {
                    stale.stop()
                    if let props = stale.priorProperties { Session.restoreDeviceProperties(props) }
                }
            }
            return
        }
        opening = false
        openingSlow = false
        switch (what, result) {
        case (.loopback(let loop, let out), .failure(let error)):
            handleLoopbackFailure(loop: loop, output: out, reason: error.localizedDescription)
        case (.tap, .failure(let error)):
            Log.write(.route, "tap route failed: \(error.localizedDescription) · turning off")
            errorMessage = "Sfera couldn't start: \(error.localizedDescription) Allow Sfera under Privacy & Security › Screen & System Audio Recording."
            wantsOn = false
            playerWatch.stop()
            scheduleTimer()
        case (.loopback(let loop, let out), .success(let session)):
            // Claim volume ownership per loopback UID before redirecting system audio to it.
            let loopUID = Devices.uid(loop)
            var tookVolumeOwnership = false
            if let existing = savedRestoreVolume(), existing.uid != loopUID {
                restoreLoopbackVolume()
            }
            if let loopUID, savedRestoreVolume()?.uid != loopUID {
                if let captured = Devices.captureVolumeState(loop) {
                    setSavedRestoreVolume(captured)
                    tookVolumeOwnership = true
                }
                if !Devices.setVolume(Self.loopbackStartVolume, unmute: loop) {
                    Log.write(.route, "warning: couldn't set \(Devices.name(loop)) volume/mute")
                }
            }

            // Record the pre-Sfera default output (not `out`, unless Mac is already on a loopback)
            // only when taking ownership, never overwriting an existing recovery record on rebuild.
            let preExistingRestore = savedRestoreUID()
            if preExistingRestore == nil {
                if let current = Devices.defaultOutput(), !Devices.isLoopback(current), let uid = Devices.uid(current) {
                    setSavedRestoreUID(uid)
                } else if let uid = Devices.uid(out) {
                    setSavedRestoreUID(uid)
                }
            }

            // Now that the session is live and volume is set, switch the Mac's output to BlackHole.
            if Devices.defaultOutput() != loop {
                if !setMacOutput(loop) {
                    if preExistingRestore == nil { setSavedRestoreUID(nil) }
                    if tookVolumeOwnership { restoreLoopbackVolume() }
                    let props = session.priorProperties
                    routing.async {
                        session.stop()
                        if let props { Session.restoreDeviceProperties(props) }
                    }
                    handleLoopbackFailure(loop: loop, output: out, reason: "couldn't switch the Mac's output to \(Devices.name(loop))")
                    return
                }
            }

            if priorDeviceProperties == nil, let props = session.priorProperties {
                priorDeviceProperties = props
            }
            self.session = session
            session.update(settings)
            route = .loopback
            activeLoopbackName = Devices.name(loop)
            loopbackFailures = 0
            failedLoopbackUID = nil
            began(output: out)
            routeListeners += [
                Devices.onRateChange(loop) { [weak self] in Task { @MainActor in self?.rateChanged() } },
                Devices.onAliveChange(loop) { [weak self] in Task { @MainActor in self?.deviceListChanged() } },
            ].compactMap { $0 }
            Log.write(.route, String(format: "BlackHole route open: %@ → %@ at %.0f Hz, %d channels, clocked by %@ (%.2f s to open)",
                                     Devices.name(loop), Devices.name(out), session.sampleRate, session.channels,
                                     session.clockedBy, Date().timeIntervalSince(openRequested)))
            if outputChangedWhileOpening { defaultOutputChanged() }
        case (.tap(let target), .success(let session)):
            self.session = session
            session.update(settings)
            route = .tap
            activeLoopbackName = nil
            loopbackFailures = 0
            began(output: target)
            Log.write(.route, String(format: "tap route open → %@ at %.0f Hz (%.2f s to open)",
                                     Devices.name(target), session.sampleRate, Date().timeIntervalSince(openRequested)))
            if outputChangedWhileOpening { defaultOutputChanged() }
        }
    }

    private func handleLoopbackFailure(loop: AudioDeviceID, output out: AudioDeviceID, reason: String) {
        loopbackFailures += 1
        // Restore direct playback immediately so the Mac is never muted during retry or fallback.
        restoreMacOutput()
        if loopbackFailures == 1 {
            // Often a device that was just plugged in and isn't ready yet: try again
            // before settling for stereo.
            Log.write(.route, "BlackHole route to \(Devices.describe(out)) failed: \(reason) · trying again in 2 s")
            outputName = Devices.name(out)
            nextAttempt = Date().addingTimeInterval(2)
            retryReason = .initialOpen
            waitingToRetry = true
            return
        }
        failedLoopbackUID = Devices.uid(loop)
        Log.write(.route, "BlackHole route to \(Devices.describe(out)) failed again: \(reason) · falling back to stereo")
        startTap()
    }

    private func began(output: AudioDeviceID) {
        outputName = Devices.name(output)
        startedAt = Date()
        lastAudio = .distantPast
        tapSilenceHint = false
        lastCallbacks = 0
        stalledTicks = 0
        health = Health()
        routeListeners += [
            Devices.onRateChange(output) { [weak self] in Task { @MainActor in self?.rateChanged() } },
            Devices.onAliveChange(output) { [weak self] in Task { @MainActor in self?.deviceListChanged() } },
        ].compactMap { $0 }
    }

    /// The real device to play to, and why (for the log). Sfera renders for headphones, so
    /// speakers and displays get it only when you picked them or nothing else is there:
    /// 1. the Mac's output, unless it's the loopback or a speaker/display;
    /// 2. the device you listened on last (picked or plugged in), if it's connected;
    /// 3. connected headphones or a DAC (USB, then Bluetooth, then the rest);
    /// 4. the Mac's output even if it's a speaker, else the built-in speakers, else anything.
    ///
    /// Before, a fallback to the speakers (headphones unplugged) became "the device used
    /// last", so Sfera kept playing to the speakers after the IEMs' DAC was back.
    private func chooseRealOutput(excluding loop: AudioDeviceID) -> (AudioDeviceID, String)? {
        let outputs = Devices.physicalOutputs().filter { $0 != loop }
        let current = Devices.defaultOutput().flatMap { outputs.contains($0) ? $0 : nil }
        if let current, !Devices.isSpeakerOutput(current) { return (current, "the Mac's output") }
        if let uid = savedPreferredUID(),
           let d = outputs.first(where: { Devices.uid($0) == uid }) { return (d, "the device you listened on last") }
        let wearable = outputs.filter { !Devices.isSpeakerOutput($0) }
        for transport in [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE] {
            if let d = wearable.first(where: { Devices.transport($0) == transport }) { return (d, "connected headphones/DAC") }
        }
        if let d = wearable.first { return (d, "connected headphones/DAC") }
        if let current { return (current, "the Mac's output (speakers; no headphones connected)") }
        if let d = outputs.first(where: { Devices.transport($0) == kAudioDeviceTransportTypeBuiltIn }) ?? outputs.first {
            return (d, "speakers (no headphones connected)")
        }
        return nil
    }

    /// The device you listen on from now on (see `Key.preferred`).
    private func remember(_ device: AudioDeviceID) {
        guard let uid = Devices.uid(device) else { return }
        guard savedPreferredUID() != uid else { return }
        setSavedPreferredUID(uid)
        Log.write(.route, "\(Devices.name(device)) is now the device Sfera prefers")
    }

    /// Sets the Mac's output and logs it as Sfera's doing.
    @discardableResult
    private func setMacOutput(_ device: AudioDeviceID) -> Bool {
        expectedMacOutput = device
        let ok = Devices.setDefaultOutput(device)
        if !ok { expectedMacOutput = nil }
        Log.write(.device, "Sfera set the Mac's output to \(Devices.name(device))\(ok ? "" : " (FAILED)")")
        return ok
    }

    /// Hands the Mac's output back to the pre-Sfera device if Sfera left it on a loopback.
    /// Retains the recovery record until restoration succeeds or ownership is handed off.
    private func restoreMacOutput() {
        guard let uid = savedRestoreUID() else { return }
        guard let current = Devices.defaultOutput() else { return }
        guard Devices.isLoopback(current) else {
            // The Mac is already routed away from any loopback.
            setSavedRestoreUID(nil)
            return
        }
        let others = Devices.otherCapturers(of: current)
        guard others.isEmpty else {
            Log.write(.route, "left the Mac's output on \(Devices.name(current)): \(others.joined(separator: ", ")) is using it")
            setSavedRestoreUID(nil)
            return
        }
        // Prefer the saved pre-Sfera device; if disconnected, fall back to any available physical output
        // so the Mac isn't stranded on an unread BlackHole.
        let target = Devices.device(uid: uid) ?? chooseRealOutput(excluding: current)?.0
        guard let target else {
            Log.write(.route, "couldn't restore Mac output: saved device \(uid) not connected and no fallback available")
            return
        }
        if setMacOutput(target) {
            setSavedRestoreUID(nil)
        }
    }

    /// Puts the owned loopback device's volume and mute controls back to where they were before
    /// Sfera changed them. Retains the record until restoration succeeds.
    private func restoreLoopbackVolume() {
        guard let state = savedRestoreVolume() else { return }
        guard let device = Devices.device(uid: state.uid) else {
            Log.write(.route, "couldn't restore volume for \(state.uid): device not connected")
            return
        }
        if Devices.restoreVolumeState(state, on: device) {
            setSavedRestoreVolume(nil)
            if let scalar = Devices.volumeScalar(device) {
                Log.write(.route, String(format: "%@ volume restored (%.0f %%)", Devices.name(device), scalar * 100))
            } else {
                Log.write(.route, "\(Devices.name(device)) volume/mute state restored")
            }
        } else {
            Log.write(.route, "warning: couldn't fully restore volume/mute for \(Devices.name(device))")
        }
    }

    private func restoreDeviceProperties() {
        guard let props = priorDeviceProperties else { return }
        priorDeviceProperties = nil
        routing.async { Session.restoreDeviceProperties(props) }
    }

    // MARK: - Events

    /// The Mac's Sound menu is the switch while Sfera runs:
    /// - a real device chosen while on BlackHole → stereo to it, the output stays where you put it;
    /// - BlackHole chosen while on stereo → surround again;
    /// - on stereo, another real device → follow it.
    ///
    /// A device that appeared seconds ago and became the output was plugged in (macOS
    /// switches to it), not picked: Sfera moves to it and stays spatial. Before, that read
    /// as "you picked it" and dropped to stereo until BlackHole was picked again.
    private func defaultOutputChanged() {
        noteDeviceChanges()
        playerWatch.refresh()
        let current = Devices.defaultOutput()
        let wasExpected = current != nil && current == expectedMacOutput
        if current != lastMacOutput {
            if !wasExpected {
                Log.write(.device, "Mac output: \(lastMacOutput.map(Devices.name) ?? "none") → \(current.map(Devices.describe) ?? "none")")
            }
            lastMacOutput = current
        }
        if wasExpected { expectedMacOutput = nil }
        if opening { outputChangedWhileOpening = true; return }
        guard wantsOn, let now = current else { return }
        // Never chase our own private aggregate if it somehow surfaced.
        if Devices.uid(now)?.hasPrefix("dev.sfera.") == true { return }
        let nowIsLoopback = Devices.isLoopback(now)
        let pluggedIn = justConnected(now)

        // If waiting to retry with no active session, honor an explicit user output choice so
        // the pending retry doesn't overwrite it.
        guard let session else {
            guard !wasExpected else { return }
            if nowIsLoopback {
                if useLoopback {
                    loopbackDeclined = false
                    failedLoopbackUID = nil
                    loopbackFailures = 0
                }
            } else {
                setSavedRestoreUID(nil)
                if Devices.isPhysicalOutput(now) {
                    if !Devices.isSpeakerOutput(now) { remember(now) }
                    if !pluggedIn, waitingToRetry, retryReason == .initialOpen {
                        loopbackDeclined = true
                    }
                } else {
                    // User chose a non-loopback virtual/aggregate device during retry.
                    loopbackDeclined = true
                }
            }
            return
        }

        switch route {
        case .loopback:
            guard case .loopback(let loop) = session.source, now != loop, !nowIsLoopback else { return }
            if Devices.isPhysicalOutput(now) {
                remember(now)
                if pluggedIn {
                    restart("\(Devices.name(now)) was just connected and macOS made it the output · staying spatial, playing to it")
                    return
                }
            }
            setSavedRestoreUID(nil)
            restoreLoopbackVolume()
            restoreDeviceProperties()
            loopbackDeclined = true
            restart("you chose \(Devices.name(now)) as the Mac's output · leaving BlackHole, stereo only")
        case .tap:
            if nowIsLoopback {
                guard useLoopback else { return }
                loopbackDeclined = false
                failedLoopbackUID = nil
                loopbackFailures = 0
                restart("you chose \(Devices.name(now)) · surround on")
            } else if pluggedIn, Devices.isPhysicalOutput(now), useLoopback, !microphoneDenied,
                      let loop = Devices.loopback(), Devices.uid(loop) != failedLoopbackUID {
                remember(now)
                loopbackDeclined = false
                restart("\(Devices.name(now)) was just connected · surround on it")
            } else if now != session.output {
                if Devices.isPhysicalOutput(now) { remember(now) }
                restart("you chose \(Devices.name(now)) · stereo to it")
            }
        case .none:
            return
        }
    }

    /// Appeared within the last 5 s.
    private func justConnected(_ device: AudioDeviceID) -> Bool {
        guard let seen = knownDevices[device] else { return false }
        return Date().timeIntervalSince(seen.since) < 5
    }

    /// Logs devices that came and went since the last call.
    private func noteDeviceChanges() {
        let now = Date()
        let present = Set(Devices.all().filter { Devices.transport($0) != kAudioDeviceTransportTypeAggregate })
        for (id, known) in knownDevices where !present.contains(id) {
            Log.write(.device, "disconnected: \(known.name)")
            knownDevices[id] = nil
        }
        // If the previously failing loopback is no longer present, allow retrying if it returns.
        if let failedUID = failedLoopbackUID, Devices.device(uid: failedUID) == nil {
            failedLoopbackUID = nil
            loopbackFailures = 0
        }
        for id in present where knownDevices[id] == nil {
            knownDevices[id] = (Devices.name(id), now)
            Log.write(.device, "connected: \(Devices.describe(id))")
        }
        syncDataSourceListeners()
    }

    /// Watches output data-source changes on built-in devices (3.5mm headphone jack plug/unplug
    /// on Macs that keep the same AudioDeviceID and switch only kAudioDevicePropertyDataSource).
    private func syncDataSourceListeners() {
        let builtIn = Set(Devices.all().filter {
            Devices.transport($0) == kAudioDeviceTransportTypeBuiltIn
                && Devices.channels($0, scope: kAudioObjectPropertyScopeOutput) >= 1
        })
        for gone in dataSourceListeners.keys where !builtIn.contains(gone) {
            dataSourceListeners[gone] = nil
            knownSpeakerState[gone] = nil
        }
        for id in builtIn where dataSourceListeners[id] == nil {
            knownSpeakerState[id] = Devices.isSpeakerOutput(id)
            dataSourceListeners[id] = Devices.onDataSourceChange(id) { [weak self] in
                Task { @MainActor in self?.dataSourceChanged(id) }
            }
        }
    }

    private func dataSourceChanged(_ device: AudioDeviceID) {
        let wasSpeaker = knownSpeakerState[device]
        let nowSpeaker = Devices.isSpeakerOutput(device)
        knownSpeakerState[device] = nowSpeaker
        guard wasSpeaker != nowSpeaker else { return }
        Log.write(.device, "output data source changed: \(Devices.describe(device))")
        guard wantsOn, let session else { return }
        if device == session.output {
            outputName = Devices.name(device)
            if !nowSpeaker {
                remember(device)
            } else if let other = Devices.physicalOutputs().first(where: { $0 != device && !Devices.isSpeakerOutput($0) }) {
                restart("\(Devices.name(device)) switched to speakers · moving to \(Devices.name(other))")
            }
        } else if !nowSpeaker {
            remember(device)
            loopbackDeclined = false
            restart("\(Devices.name(device)) headphones connected · moving to it")
        }
    }

    /// Headphones plugged/unplugged, BlackHole installed/removed.
    /// Headphones plugged in while Sfera plays to the speakers move it to them (it used to
    /// stay on the speakers until you switched outputs by hand).
    private func deviceListChanged() {
        noteDeviceChanges()
        playerWatch.refresh()
        let bestLoop = Devices.loopback()
        loopbackName = bestLoop.map(Devices.name)
        guard wantsOn else { return }
        guard let session else {
            if !opening, !waitingToRetry, !awaitingPermission { start() }
            return
        }
        let all = Set(Devices.all())
        if !all.contains(session.output) || !Devices.isAlive(session.output) {
            restart("\(Devices.name(session.output)) went away")
        } else if case .loopback(let loop) = session.source, (!all.contains(loop) || !Devices.isAlive(loop)) {
            restart("\(activeLoopbackName ?? Devices.name(loop)) went away")
        } else if Devices.isSpeakerOutput(session.output),
                  let headphones = knownDevices.keys.first(where: {
                      justConnected($0) && Devices.isPhysicalOutput($0) && !Devices.isSpeakerOutput($0) && !Devices.isLoopback($0)
                  }) {
            remember(headphones)
            loopbackDeclined = false
            restart("\(Devices.name(headphones)) connected · moving from \(Devices.name(session.output)) to it")
        } else if route == .tap, useLoopback, !loopbackDeclined, !microphoneDenied,
                  let loop = bestLoop, Devices.uid(loop) != failedLoopbackUID {
            restart("BlackHole appeared · switching to surround")
        }
    }

    /// A player switched BlackHole's rate (a 44.1 or 96 kHz track), or the DAC's rate changed.
    private func rateChanged() {
        guard let session else { return }
        var rates = [Devices.nominalRate(session.output)]
        if case .loopback(let loop) = session.source { rates.append(Devices.nominalRate(loop)) }
        // 0 is a failed read (a device going away), not a new rate; the alive listener handles that.
        if rates.contains(where: { $0 > 0 && abs($0 - session.sampleRate) > 0.5 }) {
            restart("sample rate changed (session \(Int(session.sampleRate)) Hz, devices now \(rates.map { Int($0) }))")
        }
    }

    // MARK: - Timer

    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard wantsOn else { level = 0; return }
        let interval = panelVisible ? 1.0 / 20 : 1.0
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = panelVisible ? 0.01 : 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func tick() {
        guard wantsOn else { return }
        guard let session else {
            if opening {
                let slow = Date().timeIntervalSince(openingSince) > 5
                if slow != openingSlow {
                    openingSlow = slow
                    // If a rebuild stalled while the Mac was left on BlackHole, restore direct
                    // playback so audio isn't muted while waiting for macOS.
                    if slow { restoreMacOutput() }
                }
                return
            }
            // Retry a failed start every few seconds (e.g. right after a device change), or
            // after the watchdog's back-off.
            if !awaitingPermission, Date() >= nextAttempt {
                nextAttempt = Date().addingTimeInterval(3)
                start()
            }
            return
        }
        let sp = session.spatializer
        let peak = sp.inputPeak
        if peak > 1e-5 { lastAudio = Date(); everReceived = true }
        let nowReceiving = Date().timeIntervalSince(lastAudio) < 1.5
        if nowReceiving != receiving { receiving = nowReceiving }
        let showTapHint = route == .tap && !everReceived && !nowReceiving && Date().timeIntervalSince(startedAt) > 8
        if showTapHint != tapSilenceHint { tapSilenceHint = showTapHint }
        let mask = sp.activeChannels
        if mask != activeChannels { activeChannels = mask }
        let kind = sp.incoming
        if kind != incoming {
            if nowReceiving { Log.write(.audio, "content: \(incoming) → \(kind)") }
            incoming = kind
        }
        if panelVisible {
            let out = sp.outputPeak
            level = max(out, level * 0.82)
        }

        // Watchdog: the IOProc stopped (device died or was reconfigured under us).
        let now = Date()
        if now.timeIntervalSince(lastStatusLog) >= 1 {
            lastStatusLog = now
            let callbacks = session.callbacks
            stalledTicks = callbacks == lastCallbacks ? stalledTicks + 1 : 0
            lastCallbacks = callbacks
            if stalledTicks == 0, now.timeIntervalSince(startedAt) > 10 { watchdogRestarts = 0 }
            if stalledTicks >= 3, now.timeIntervalSince(startedAt) > 3 { audioStopped(neverStarted: callbacks == 0); return }
            if stalledTicks == 0 { healthTick(session, now: now) }
        }
    }

    /// The IOProc stopped (or never ran). Back off between retries instead of rebuilding the
    /// route every few seconds forever, and after the last retry stop and say why.
    private func audioStopped(neverStarted: Bool) {
        let name = outputName ?? "output"
        let wasTap = route == .tap
        watchdogRestarts += 1
        teardown()
        // Let the Mac play directly meanwhile (it's silent while left on BlackHole).
        restoreMacOutput()
        guard watchdogRestarts <= Self.retryDelays.count else {
            Log.write(.health, "IO stopped (no callbacks for 3 s) · audio stopped on \(name) again\(neverStarted ? " (no audio ever arrived)" : ""); giving up after \(Self.retryDelays.count) retries")
            stop()
            errorMessage = wasTap && neverStarted
                ? "macOS isn't sending system audio to Sfera. If you just allowed it under Privacy & Security, quit and reopen Sfera."
                : "Audio stopped on \(name) and didn't come back. Turn Sfera on to try again."
            return
        }
        let delay = Self.retryDelays[watchdogRestarts - 1]
        Log.write(.health, "IO stopped (no callbacks for 3 s) · audio stopped on \(name)\(neverStarted ? " (no audio ever arrived)" : ""); retry \(watchdogRestarts) of \(Self.retryDelays.count) in \(Int(delay)) s")
        nextAttempt = Date().addingTimeInterval(delay)
        retryReason = .audioStopped
        waitingToRetry = true
    }

    // MARK: - Health monitor (once a second while the IO runs)

    /// Watches what the watchdog can't see: the IO keeps running but you hear nothing.
    /// - **Silent read:** Sfera reads digital silence while an app plays into BlackHole.
    ///   BlackHole is then read directly (not through Sfera's device): if it carries sound,
    ///   Sfera's route has lost it (the aggregate's read position, as with the XM5) and is
    ///   rebuilt, which is what turning Sfera off and on did by hand. If BlackHole is silent
    ///   too, the player is sending silence (paused) and nothing is done.
    /// - **Stuck engine:** sound in, exact silence out, for 3 s: rebuilt.
    /// - **DSP faults** (NaN/Inf, reset inside the engine) and **overloads** are logged.
    /// At most 3 rebuilds in 5 minutes, so a real fault can't loop.
    private func healthTick(_ session: Session, now: Date) {
        let sp = session.spatializer
        let peaks = sp.takePeaks()
        health.inMax = max(health.inMax, peaks.input)
        health.outMax = max(health.outMax, peaks.output)

        if peaks.input > Self.silence {
            if !health.sound {
                Log.write(.audio, "sound arriving: \(sp.incoming) · in \(LogFormat.db(peaks.input)) · \(LogFormat.seconds(now.timeIntervalSince(startedAt))) after the route opened")
            } else if health.silentSeconds >= Self.silentAfter {
                Log.write(.audio, "sound back after \(health.silentSeconds) s of silence")
            }
            health.sound = true
            health.silentSeconds = 0
            health.checkDelay = 0
            health.nextCheck = .distantPast
        } else {
            health.silentSeconds += 1
            if health.silentSeconds == Self.silentAfter, health.sound {
                Log.write(.audio, "input silent · apps playing: \(PlayerWatch.describe(playerWatch.players))")
            }
        }

        if sp.faults > health.faults {
            Log.write(.health, "DSP output went NaN/Inf; the engine reset itself (\(sp.faults) this session)")
            health.faults = sp.faults
        }
        if sp.inputFaults > health.inputFaults {
            Log.write(.health, "input carried NaN/Inf in \(sp.inputFaults - health.inputFaults) block(s); zeroed")
            health.inputFaults = sp.inputFaults
        }
        let overloads = session.overloads
        if overloads > health.overloadsLogged, now.timeIntervalSince(health.lastOverloadLog) >= 10 {
            Log.write(.health, "IO overload ×\(overloads - health.overloadsLogged) on \(outputName ?? "output") (missed deadlines: clicks/dropouts)")
            health.overloadsLogged = overloads
            health.lastOverloadLog = now
        }
        let dropped = session.droppedOutputs
        if dropped > health.droppedOutputsLogged {
            Log.write(.health, "IO callback delivered no usable output buffer ×\(dropped - health.droppedOutputsLogged) on \(outputName ?? "output")")
            health.droppedOutputsLogged = dropped
        }

        // Sound in, nothing out.
        if peaks.input > Spatializer.activityThreshold, !(peaks.output > 0), !sp.isDormant {
            health.mutedSeconds += 1
        } else {
            health.mutedSeconds = 0
        }
        if health.mutedSeconds >= 3 {
            heal("sound arrives (\(LogFormat.db(peaks.input))) but Sfera's output has been silent for \(health.mutedSeconds) s")
            return
        }

        // Silence in while an app plays into BlackHole.
        if route == .loopback, health.silentSeconds >= Self.silentAfter, !health.checking, now >= health.nextCheck,
           case .loopback(let loop) = session.source {
            let feeding = playerWatch.players(on: loop)
            if !feeding.isEmpty { checkLoopback(loop, feeding: feeding) }
        } else if route == .tap, health.sound, health.silentSeconds >= 5, now >= health.nextCheck,
                  !playerWatch.players.isEmpty {
            // Tap had previously delivered sound, so capture permission is granted; sustained
            // silence while apps are actively outputting indicates a lost process tap.
            let who = PlayerWatch.describe(playerWatch.players)
            heal("tap has read silence for \(health.silentSeconds) s while \(who)")
            return
        }

        let interval: TimeInterval = health.inMax > Self.silence ? 60 : 300
        if now.timeIntervalSince(health.lastBeat) >= interval { beat(session, now: now) }
    }

    private func checkLoopback(_ loop: AudioDeviceID, feeding: [Devices.Player]) {
        health.checking = true
        let generation = self.generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let peak = Devices.directInputPeak(loop, seconds: 0.3)
            Task { @MainActor in self?.loopbackChecked(peak, feeding: feeding, generation: generation) }
        }
    }

    private func loopbackChecked(_ peak: Float?, feeding: [Devices.Player], generation: Int) {
        guard generation == self.generation, wantsOn, session != nil else { return }
        health.checking = false
        let who = PlayerWatch.describe(feeding)
        guard let peak else {
            Log.write(.health, "Sfera reads silence while \(who); couldn't read BlackHole directly to check")
            health.nextCheck = Date().addingTimeInterval(60)
            return
        }
        if peak > Self.silence, health.silentSeconds > 0 {
            heal("Sfera has read silence for \(health.silentSeconds) s while \(who), and BlackHole itself carries sound (\(LogFormat.db(peak)))")
        } else {
            // The player is sending silence (paused, or between tracks): look again later.
            health.checkDelay = health.checkDelay == 0 ? 10 : min(health.checkDelay * 2, 120)
            health.nextCheck = Date().addingTimeInterval(health.checkDelay)
            if health.checkDelay == 10 { Log.write(.audio, "\(who), sending silence (BlackHole read directly is silent too: paused?)") }
        }
    }

    /// Rebuilds the route, as turning Sfera off and on would.
    private func heal(_ why: String) {
        let now = Date()
        heals = heals.filter { now.timeIntervalSince($0) < 300 }
        guard heals.count < 3 else {
            if !health.gaveUp {
                Log.write(.health, "\(why) · NOT rebuilding again (3 rebuilds in 5 min). Use “Log a Problem Now” in Sfera's menu.")
                health.gaveUp = true
            }
            health.nextCheck = now.addingTimeInterval(60)
            return
        }
        heals.append(now)
        Log.write(.health, "\(why) · self-heal \(heals.count) of 3 in 5 min")
        restart("self-heal")
    }

    /// One summary line: every minute with sound, every 5 minutes without.
    private func beat(_ session: Session, now: Date) {
        let elapsed = max(1, now.timeIntervalSince(health.lastBeat))
        let cycles = session.callbacks
        let sp = session.spatializer
        let mac = Devices.defaultOutput().map(Devices.name) ?? "none"
        Log.write(.beat, String(format: "%@ → %@ · Mac → %@ · IO %.0f/s · in max %@ · out max %@ · %@%@ · overloads %ld · %@ · playing: %@",
                                "\(route)", outputName ?? "?", mac, Double(cycles - health.beatCycles) / elapsed,
                                LogFormat.db(health.inMax), LogFormat.db(health.outMax), incoming,
                                sp.isDormant ? " (dormant)" : "", session.overloads, settingsSummary,
                                PlayerWatch.describe(playerWatch.players)))
        health.lastBeat = now
        health.beatCycles = cycles
        health.inMax = 0
        health.outMax = 0
    }

    private func playersChanged(from old: [Devices.Player], to new: [Devices.Player]) {
        let before = Dictionary(old.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(new.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for p in new where before[p.pid] != p {
            Log.write(.device, "playing: \(PlayerWatch.describe([p]))")
        }
        for p in old where after[p.pid] == nil {
            Log.write(.device, "stopped playing: \(p.name)")
        }
    }

    private func wokeUp() {
        Log.write(.system, "Mac woke up · Sfera \(wantsOn ? "on, route \(route) → \(outputName ?? "?")" : "off") · Mac → \(Devices.defaultOutput().map(Devices.name) ?? "none")")
        noteDeviceChanges()
        playerWatch.refresh()
        guard wantsOn else { return }
        if session == nil {
            if !opening, !awaitingPermission { start() }
            return
        }
        // Verify route liveness, device presence, sample rates, and default output after wake.
        deviceListChanged()
        rateChanged()
        defaultOutputChanged()
    }

    // MARK: - Log: launch, settings, snapshots

    private var settingsSummary: String {
        let s = settings
        var parts = [s.spatial ? "spatial" : "original", s.renderer.label, s.renderMode.label]
        if s.renderer == .refined { parts.append("room \(s.room.size.label)") }
        if s.outputGainDB != 0 { parts.append(String(format: "trim %.1f dB", s.outputGainDB)) }
        return parts.joined(separator: " ")
    }

    private func logLaunch() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev build"
        let commit = info?["SferaCommit"] as? String ?? "?"
        Log.write(.app, "launch · Sfera \(version) (\(commit)) · \(ProcessInfo.processInfo.operatingSystemVersionString) · pid \(getpid())\(persisting ? "" : " · probe")")
        if persisting {
            let d = UserDefaults.standard
            if d.bool(forKey: Key.running) { Log.write(.app, "the previous run didn't quit normally (crash, force quit or logout)") }
            if let last = d.object(forKey: Key.lastLaunch) as? Date {
                for report in Self.crashReports(since: last) { Log.write(.app, "crash report since the last launch: \(report)") }
            }
            d.set(true, forKey: Key.running)
            d.set(Date(), forKey: Key.lastLaunch)
        }
        Log.write(.app, "listen on launch \(listenOnLaunch ? "on" : "off") · BlackHole route \(useLoopback ? "on" : "off") · \(settingsSummary)")
        let devices = Devices.all().filter { Devices.transport($0) != kAudioDeviceTransportTypeAggregate }
        Log.write(.device, "devices: \(devices.map(Devices.describe).joined(separator: ", "))")
        let preferred = savedPreferredUID().map { uid in Devices.device(uid: uid).map(Devices.name) ?? "\(uid) (not connected)" }
        Log.write(.device, "Mac output: \(Devices.defaultOutput().map(Devices.describe) ?? "none") · preferred: \(preferred ?? "none yet")")
    }

    private static func crashReports(since: Date) -> [String] {
        let fm = FileManager.default
        let dirs = [fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
                    URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")]
        return dirs.flatMap { dir -> [String] in
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return files.filter { url in
                url.lastPathComponent.hasPrefix("Sfera")
                    && ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > since
            }.map(\.path)
        }
    }

    /// Settings changes are logged once they settle (a slider drag is one line).
    private func noteSettingsChange(from old: LiveSettings) {
        if settingsLogFrom == nil { settingsLogFrom = old }
        settingsLogTask?.cancel()
        settingsLogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, !Task.isCancelled, let from = self.settingsLogFrom else { return }
            self.settingsLogFrom = nil
            let changes = Self.differences(from, self.settings)
            if !changes.isEmpty { Log.write(.user, "settings: \(changes.joined(separator: ", "))") }
        }
    }

    private static func differences(_ a: LiveSettings, _ b: LiveSettings) -> [String] {
        func flatten(_ s: LiveSettings) -> [String: String] {
            guard let data = try? JSONEncoder().encode(s),
                  let object = try? JSONSerialization.jsonObject(with: data) else { return [:] }
            var out: [String: String] = [:]
            func walk(_ path: String, _ value: Any) {
                if let dict = value as? [String: Any] {
                    for (k, v) in dict { walk(path.isEmpty ? k : "\(path).\(k)", v) }
                } else if let n = value as? NSNumber {
                    out[path] = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "on" : "off") : String(format: "%g", n.doubleValue)
                } else {
                    out[path] = "\(value)"
                }
            }
            walk("", object)
            return out
        }
        let x = flatten(a), y = flatten(b)
        return Set(x.keys).union(y.keys).sorted().compactMap { k in
            x[k] == y[k] ? nil : "\(k) \(x[k] ?? "–") → \(y[k] ?? "–")"
        }
    }

    /// "Log a Problem Now" (menu): everything Sfera knows, plus a direct read of BlackHole
    /// and whether the IO is moving, so the moment you heard the problem is in the log.
    func logProblem() {
        Log.write(.user, "⚑ you reported a problem")
        Log.write(.mark, "snapshot", lines: snapshotLines())
        guard let session else { return }
        let loop: AudioDeviceID? = if case .loopback(let l) = session.source { l } else { nil }
        let before = session.callbacks
        let sp = session.spatializer
        _ = sp.takeSnapshotPeaks()
        DispatchQueue.global(qos: .userInitiated).async {
            let direct = loop.flatMap { Devices.directInputPeak($0, seconds: 0.5) }
            if loop == nil { Thread.sleep(forTimeInterval: 0.5) }
            let after = session.callbacks
            let peaks = sp.takeSnapshotPeaks()
            var line = "over 0.5 s: IO cycles +\(after - before) · Sfera read \(LogFormat.db(peaks.input)) · Sfera played \(LogFormat.db(peaks.output))"
            if loop != nil { line += " · BlackHole read directly \(direct.map(LogFormat.db) ?? "unreadable")" }
            Log.write(.mark, line)
        }
    }

    private func snapshotLines() -> [String] {
        var lines: [String] = []
        lines.append("Sfera \(wantsOn ? "on" : "off") · route \(route) · “\(headline)” · “\(detail)”\(errorMessage.map { " · error: \($0)" } ?? "")")
        lines.append("flags: opening \(opening) · waitingToRetry \(waitingToRetry) · loopbackDeclined \(loopbackDeclined) · microphoneDenied \(microphoneDenied) · awaitingPermission \(awaitingPermission) · watchdog retries \(watchdogRestarts) · self-heals (5 min) \(heals.filter { Date().timeIntervalSince($0) < 300 }.count)")
        if let session {
            let sp = session.spatializer
            let source: String = if case .loopback(let l) = session.source { Devices.describe(l) } else { "process tap" }
            lines.append("session: \(source) → \(Devices.describe(session.output)) · clocked by \(session.clockedBy) · \(Int(session.sampleRate)) Hz · \(session.channels) ch · up \(LogFormat.seconds(Date().timeIntervalSince(startedAt)))")
            lines.append("IO cycles \(session.callbacks) · dropped outputs \(session.droppedOutputs) · overloads \(session.overloads) · DSP resets \(sp.faults) · input NaN blocks \(sp.inputFaults)\(session.streamUsageWarning ? " · stream-usage warning" : "")")
            lines.append("now: in \(LogFormat.db(sp.inputPeak)) · out \(LogFormat.db(sp.outputPeak)) · \(sp.incoming) · channels 0x\(String(sp.activeChannels, radix: 16)) · dormant \(sp.isDormant) · silent for \(health.silentSeconds) s · sound this session \(health.sound)")
        } else {
            lines.append("session: none")
        }
        lines.append("Mac output: \(Devices.defaultOutput().map(Devices.describe) ?? "none")")
        if let loop = Devices.loopback() {
            let volume = Devices.volumeScalar(loop).map { String(format: "%.0f %%", $0 * 100) } ?? "?"
            let others = Devices.otherCapturers(of: loop)
            lines.append("BlackHole: \(Devices.describe(loop)) · volume \(volume)\(others.isEmpty ? "" : " · also read by \(others.joined(separator: ", "))")")
        }
        lines.append("apps playing: \(PlayerWatch.describe(playerWatch.players))")
        let preferred = savedPreferredUID().flatMap { Devices.device(uid: $0) }.map(Devices.name)
        lines.append("preferred output: \(preferred ?? "none connected")")
        let devices = Devices.all().filter { Devices.transport($0) != kAudioDeviceTransportTypeAggregate }
        lines.append("devices: \(devices.map(Devices.describe).joined(separator: ", "))")
        lines.append("settings: \(settingsSummary)")
        return lines
    }

    // MARK: - Login item

    /// Only meaningful for the bundled app.
    var openAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard oldValue != openAtLogin, persisting, !revertingOpenAtLogin else { return }
            do {
                if openAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginErrorMessage = nil
            } catch {
                let message = "Couldn't change Open at Login: \(error.localizedDescription)"
                loginErrorMessage = message
                errorMessage = message
                revertingOpenAtLogin = true
                openAtLogin = SMAppService.mainApp.status == .enabled
                revertingOpenAtLogin = false
            }
        }
    }

    // MARK: - Previews (snapshots)

    func preview(_ page: String) {
        wantsOn = page != "off"
        loopbackName = "BlackHole 16ch"
        activeLoopbackName = page == "stereo-tap" ? nil : "BlackHole 16ch"
        outputName = "FIIO KA13"
        route = page == "stereo-tap" ? .tap : .loopback
        receiving = page != "off"
        everReceived = receiving
        switch page {
        case "film": incoming = "5.1"; activeChannels = 0b111111
        case "stereo", "stereo-tap": incoming = "Stereo"; activeChannels = 0b11
        default: incoming = "Atmos"; activeChannels = 0xFFFF
        }
        if page == "off" { route = .none }
        if page == "stereo-tap" { loopbackName = nil }
        if page == "original" { settings.spatial = false }
        if page == "settings-refined" { settings.renderer = .refined; settings.renderMode = .far }
        level = page == "off" ? 0 : 0.42
    }
}
