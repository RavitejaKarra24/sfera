import CoreAudio
import Foundation

/// Which apps are playing sound right now and to which devices ("Safari → BlackHole 16ch").
/// It's what tells "the video's audio went somewhere else" apart from "Sfera dropped it".
///
/// Event-driven: listeners on Core Audio's process list and on each process's "running
/// output". The scan itself is slow (one query per process, ≈ 8 ms), so it runs off the
/// main thread, a moment after the last change.
@MainActor
final class PlayerWatch {
    private(set) var players: [Devices.Player] = []
    /// Called with the old and new list after each change.
    var onChange: (([Devices.Player], [Devices.Player]) -> Void)?

    private var listListener: Devices.Listener?
    private var processListeners: [AudioObjectID: Devices.Listener] = [:]
    private let queue = DispatchQueue(label: "dev.sfera.players", qos: .utility)
    private var scanning = false
    private var dirty = false
    private var running = false
    private var generation = 0

    var isRunning: Bool { running }

    func start() {
        guard !running else { return }
        running = true
        generation += 1
        listListener = Devices.onProcessListChange { [weak self] in Task { @MainActor in self?.processesChanged() } }
        processesChanged()
    }

    func stop() {
        generation += 1
        running = false
        scanning = false
        dirty = false
        listListener = nil
        processListeners = [:]
        players = []
    }

    /// Re-queries player output destinations (e.g. after a default-output or device-list change).
    func refresh() {
        guard running else { return }
        scan()
    }

    /// Everyone playing into `device`.
    func players(on device: AudioDeviceID) -> [Devices.Player] { players.filter { $0.devices.contains(device) } }

    /// "Music → BlackHole 16ch, Zen → BlackHole 16ch", or "nothing".
    nonisolated static func describe(_ players: [Devices.Player]) -> String {
        guard !players.isEmpty else { return "nothing" }
        return players.map { p in
            "\(p.name) → \(p.devices.isEmpty ? "?" : p.devices.map(Devices.name).joined(separator: " + "))"
        }.joined(separator: ", ")
    }

    private func processesChanged() {
        guard running else { return }
        let objects = Set(Devices.processObjects())
        for gone in processListeners.keys where !objects.contains(gone) { processListeners[gone] = nil }
        for process in objects where processListeners[process] == nil {
            processListeners[process] = Devices.onRunningOutputChange(process) { [weak self] in
                Task { @MainActor in self?.scan() }
            }
        }
        scan()
    }

    private func scan() {
        guard running else { return }
        dirty = true
        guard !scanning else { return }
        scanning = true
        dirty = false
        let gen = generation
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            let found = Devices.playingProcesses()
            Task { @MainActor in self?.scanned(found, generation: gen) }
        }
    }

    private func scanned(_ found: [Devices.Player], generation: Int) {
        guard generation == self.generation, running else { return }
        scanning = false
        let old = players
        if found != old {
            players = found
            onChange?(old, found)
        }
        if dirty { scan() }
    }
}
