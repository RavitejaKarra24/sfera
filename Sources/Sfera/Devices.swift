import Accelerate
import AppKit
import CoreAudio
import Foundation
import Synchronization

/// Core Audio device helpers: lookup, routing, rates, volume, listeners.
enum Devices {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func all() -> [AudioDeviceID] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func name(_ device: AudioDeviceID) -> String { string(device, kAudioObjectPropertyName) ?? "Device \(device)" }
    static func uid(_ device: AudioDeviceID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }

    private static func string(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func device(uid: String) -> AudioDeviceID? { all().first { Self.uid($0) == uid } }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var a = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func transport(_ device: AudioDeviceID) -> UInt32 { uint32(device, kAudioDevicePropertyTransportType) ?? 0 }

    static func isAlive(_ device: AudioDeviceID) -> Bool { (uint32(device, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0 }

    static func channels(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func streamCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    // MARK: Other renderers

    /// Other apps reading `device` right now (another renderer such as Downmix): running
    /// input IO on it directly or through an aggregate. Sfera itself is left out.
    static func otherCapturers(of device: AudioDeviceID) -> [String] {
        let me = ProcessInfo.processInfo.processIdentifier
        return objects(system, kAudioHardwarePropertyProcessObjectList).compactMap { process in
            guard let pid = uint32(process, kAudioProcessPropertyPID).map({ pid_t(bitPattern: $0) }),
                  pid > 0, pid != me, uint32(process, kAudioProcessPropertyIsRunningInput) == 1 else { return nil }
            let inputs = objects(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)
            guard inputs.contains(where: {
                $0 == device || objects($0, kAudioAggregateDevicePropertyActiveSubDeviceList).contains(device)
            }) else { return nil }
            return NSRunningApplication(processIdentifier: pid)?.localizedName
                ?? string(process, kAudioProcessPropertyBundleID) ?? "another app"
        }
    }

    // MARK: Kinds

    /// A loopback driver (BlackHole, Loopback): what apps play into it comes back out of
    /// its input, so Sfera can read every channel. Other virtual devices are left alone.
    static func isLoopback(_ device: AudioDeviceID) -> Bool {
        guard transport(device) == kAudioDeviceTransportTypeVirtual else { return false }
        let name = name(device)
        guard name.localizedCaseInsensitiveContains("BlackHole") || name.hasPrefix("Loopback") else { return false }
        return channels(device, scope: kAudioObjectPropertyScopeInput) >= 2
            && channels(device, scope: kAudioObjectPropertyScopeOutput) >= 2
    }

    /// The best loopback for surround: the one with the most channels (BlackHole 16ch).
    static func loopback() -> AudioDeviceID? {
        all().filter(isLoopback).max {
            channels($0, scope: kAudioObjectPropertyScopeInput) < channels($1, scope: kAudioObjectPropertyScopeInput)
        }
    }

    /// Headphones, DACs, speakers.
    static func isPhysicalOutput(_ device: AudioDeviceID) -> Bool {
        let t = transport(device)
        guard t != kAudioDeviceTransportTypeVirtual, t != kAudioDeviceTransportTypeAggregate,
              t != kAudioDeviceTransportTypeUnknown else { return false }
        return channels(device, scope: kAudioObjectPropertyScopeOutput) >= 1
    }

    /// Bluetooth (and AirPlay) outputs: their clock can't drive the session.
    static func isWireless(_ device: AudioDeviceID) -> Bool {
        [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
         kAudioDeviceTransportTypeAirPlay].contains(transport(device))
    }

    /// Speakers you don't wear: the Mac's own speakers and a display's (HDMI/DisplayPort).
    /// Sfera renders for headphones, so these are where it ends up when headphones go
    /// away, not where it goes when headphones are connected. The built-in headphone jack
    /// (data source 'hdpn') is not one of them.
    static func isSpeakerOutput(_ device: AudioDeviceID) -> Bool {
        switch transport(device) {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return true
        case kAudioDeviceTransportTypeBuiltIn:
            if let source = uint32(device, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) {
                return source != fourCC("hdpn")
            }
            return !name(device).localizedCaseInsensitiveContains("headphone")
        default: return false
        }
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    static func transportName(_ device: AudioDeviceID) -> String {
        switch transport(device) {
        case kAudioDeviceTransportTypeBuiltIn:
            channels(device, scope: kAudioObjectPropertyScopeOutput) == 0 ? "built-in"
                : isSpeakerOutput(device) ? "built-in speakers" : "built-in headphones"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeBluetooth: "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: "Bluetooth LE"
        case kAudioDeviceTransportTypeHDMI: "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        case kAudioDeviceTransportTypeAggregate: "aggregate"
        case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        default: "other"
        }
    }

    /// "FIIO KA13 (USB, 48000 Hz)" for log lines.
    static func describe(_ device: AudioDeviceID) -> String {
        let rate = nominalRate(device)
        return "\(name(device)) (\(transportName(device))\(rate > 0 ? ", \(Int(rate)) Hz" : "")\(isAlive(device) ? "" : ", not alive"))"
    }

    // MARK: Who is playing

    struct Player: Equatable, Sendable {
        let pid: pid_t
        let name: String
        /// Output devices its IO runs on.
        let devices: [AudioDeviceID]
    }

    static func processObjects() -> [AudioObjectID] { objects(system, kAudioHardwarePropertyProcessObjectList) }

    /// Apps whose audio output is running now and where to (Sfera itself left out).
    /// Slow (≈ 8 ms: one query per process), so never on the main thread.
    static func playingProcesses() -> [Player] {
        let me = ProcessInfo.processInfo.processIdentifier
        return processObjects().compactMap { process in
            guard uint32(process, kAudioProcessPropertyIsRunningOutput) == 1,
                  let pid = uint32(process, kAudioProcessPropertyPID).map({ pid_t(bitPattern: $0) }), pid > 0, pid != me
            else { return nil }
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName
                ?? string(process, kAudioProcessPropertyBundleID) ?? "pid \(pid)"
            return Player(pid: pid, name: name, devices: objects(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput))
        }.sorted { $0.name < $1.name }
    }

    /// Reads `device`'s input directly (not through Sfera's aggregate) for `seconds` and
    /// returns the peak, or nil if it couldn't be read. Tells "the player sends silence"
    /// apart from "BlackHole carries sound but Sfera's route reads silence". Blocks.
    static func directInputPeak(_ device: AudioDeviceID, seconds: Double) -> Float? {
        // Lock-free aggregation on the diagnostic IOProc thread.
        final class Peak: @unchecked Sendable {
            private let bits = Atomic<UInt32>(0)
            private let cycleCount = Atomic<Int>(0)
            func raise(_ x: Float) {
                cycleCount.add(1, ordering: .relaxed)
                guard x > 0, x.isFinite else { return }
                let desired = x.bitPattern
                var current = bits.load(ordering: .relaxed)
                while desired > current {
                    let (exchanged, original) = bits.compareExchange(expected: current, desired: desired, ordering: .relaxed)
                    if exchanged { return }
                    current = original
                }
            }
            var result: (Float, Int) {
                (Float(bitPattern: bits.load(ordering: .acquiring)), cycleCount.load(ordering: .acquiring))
            }
        }
        let peak = Peak()
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, DispatchQueue(label: "dev.sfera.check", qos: .userInitiated)) { _, input, _, output, _ in
            var p: Float = 0
            for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                var m: Float = 0
                vDSP_maxmgv(data, 1, &m, vDSP_Length(Int(buffer.mDataByteSize) / MemoryLayout<Float>.size))
                p = max(p, m)
            }
            // Add nothing to what BlackHole carries.
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let d = buffer.mData { memset(d, 0, Int(buffer.mDataByteSize)) }
            }
            peak.raise(p)
        }
        guard status == noErr, let proc else { return nil }
        defer { AudioDeviceDestroyIOProcID(device, proc) }
        guard AudioDeviceStart(device, proc) == noErr else { return nil }
        Thread.sleep(forTimeInterval: seconds)
        AudioDeviceStop(device, proc)
        let (value, cycles) = peak.result
        return cycles > 0 ? value : nil
    }

    static func physicalOutputs() -> [AudioDeviceID] { all().filter(isPhysicalOutput) }

    // MARK: Default output

    static func defaultOutput() -> AudioDeviceID? {
        guard let d = uint32(system, kAudioHardwarePropertyDefaultOutputDevice), d != kAudioObjectUnknown else { return nil }
        return d
    }

    @discardableResult
    static func setDefaultOutput(_ device: AudioDeviceID) -> Bool {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        return AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }

    // MARK: Rates

    static func nominalRate(_ device: AudioDeviceID) -> Double {
        var a = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        // 0 means unknown: a failed read, or a value no device runs at.
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &rate) == noErr, rate.isFinite, rate > 0 else { return 0 }
        return rate
    }

    static func supports(rate: Double, device: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &ranges) == noErr else { return false }
        return ranges.contains { rate >= $0.mMinimum - 0.5 && rate <= $0.mMaximum + 0.5 }
    }

    /// Sets the rate and waits (≤ 1 s) for the device to report it.
    @discardableResult
    static func setNominalRate(_ rate: Double, device: AudioDeviceID) -> Bool {
        if abs(nominalRate(device) - rate) < 0.5 { return true }
        guard supports(rate: rate, device: device) else { return false }
        var a = address(kAudioDevicePropertyNominalSampleRate)
        var value = Float64(rate)
        guard AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &value) == noErr else { return false }
        for _ in 0..<50 {
            if abs(nominalRate(device) - rate) < 0.5 { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return abs(nominalRate(device) - rate) < 0.5
    }

    // MARK: Volume

    /// Saved volume and mute controls for one specific device UID (both scopes, main and per-channel).
    struct VolumeState: Codable, Equatable, Sendable {
        struct ScopeState: Codable, Equatable, Sendable {
            var volumes: [UInt32: Float32] = [:]
            var mutes: [UInt32: Bool] = [:]
            var isEmpty: Bool { volumes.isEmpty && mutes.isEmpty }
        }
        let uid: String
        var output = ScopeState()
        var input = ScopeState()
        var isEmpty: Bool { output.isEmpty && input.isEmpty }
    }

    private static func volumeElements(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> [AudioObjectPropertyElement] {
        let count = channels(device, scope: scope)
        return [kAudioObjectPropertyElementMain] + (count > 0 ? (1...UInt32(count)).map { $0 } : [])
    }

    private static func isSettable(_ device: AudioDeviceID, _ addr: inout AudioObjectPropertyAddress) -> Bool {
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &addr)
            && AudioObjectIsPropertySettable(device, &addr, &settable) == noErr
            && settable.boolValue
    }

    static func volumeDB(_ device: AudioDeviceID) -> Double? {
        for element in volumeElements(device, scope: kAudioObjectPropertyScopeOutput) {
            var a = address(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, element)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectHasProperty(device, &a),
               AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr {
                return Double(value)
            }
        }
        return nil
    }

    static func volumeScalar(_ device: AudioDeviceID) -> Float32? {
        for element in volumeElements(device, scope: kAudioObjectPropertyScopeOutput) {
            var a = address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, element)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectHasProperty(device, &a),
               AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr {
                return value
            }
        }
        return nil
    }

    /// Captures all settable volume and mute controls (main + per-channel) across output and input scopes.
    static func captureVolumeState(_ device: AudioDeviceID) -> VolumeState? {
        guard let uid = uid(device) else { return nil }
        func capture(scope: AudioObjectPropertyScope) -> VolumeState.ScopeState {
            var s = VolumeState.ScopeState()
            for element in volumeElements(device, scope: scope) {
                var v = address(kAudioDevicePropertyVolumeScalar, scope, element)
                if isSettable(device, &v) {
                    var value: Float32 = 0
                    var size = UInt32(MemoryLayout<Float32>.size)
                    if AudioObjectGetPropertyData(device, &v, 0, nil, &size, &value) == noErr, value.isFinite {
                        s.volumes[element] = value
                    }
                }
                var m = address(kAudioDevicePropertyMute, scope, element)
                if isSettable(device, &m) {
                    var muted: UInt32 = 0
                    var size = UInt32(MemoryLayout<UInt32>.size)
                    if AudioObjectGetPropertyData(device, &m, 0, nil, &size, &muted) == noErr {
                        s.mutes[element] = muted != 0
                    }
                }
            }
            return s
        }
        var state = VolumeState(uid: uid)
        state.output = capture(scope: kAudioObjectPropertyScopeOutput)
        state.input = capture(scope: kAudioObjectPropertyScopeInput)
        return state
    }

    /// Sets the volume slider (0…1) and unmutes, on every scope (falling back to per-channel
    /// controls when the main element isn't settable). Returns true if no settable write failed.
    @discardableResult
    static func setVolume(_ scalar: Float32, unmute device: AudioDeviceID) -> Bool {
        let clamped = min(max(scalar, 0), 1)
        var ok = true
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput] {
            let elements = volumeElements(device, scope: scope)
            var mainVol = address(kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain)
            let volTargets: [AudioObjectPropertyElement] = isSettable(device, &mainVol) ? [kAudioObjectPropertyElementMain] : Array(elements.dropFirst())
            for el in volTargets {
                var v = address(kAudioDevicePropertyVolumeScalar, scope, el)
                guard isSettable(device, &v) else { continue }
                var value = clamped
                if AudioObjectSetPropertyData(device, &v, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) != noErr {
                    ok = false
                }
            }
            // Unmute main AND any per-channel mute controls so individual channels can't stay muted.
            for el in elements {
                var m = address(kAudioDevicePropertyMute, scope, el)
                guard isSettable(device, &m) else { continue }
                var off: UInt32 = 0
                if AudioObjectSetPropertyData(device, &m, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off) != noErr {
                    ok = false
                }
            }
        }
        return ok
    }

    /// Restores a previously captured VolumeState (exact volumes and mute states per scope/element).
    @discardableResult
    static func restoreVolumeState(_ state: VolumeState, on device: AudioDeviceID) -> Bool {
        var ok = true
        func restore(_ s: VolumeState.ScopeState, scope: AudioObjectPropertyScope) {
            // Apply main element first, then per-channel overrides.
            for element in s.volumes.keys.sorted() {
                guard let saved = s.volumes[element] else { continue }
                var v = address(kAudioDevicePropertyVolumeScalar, scope, element)
                guard isSettable(device, &v) else { continue }
                var value = min(max(saved, 0), 1)
                if AudioObjectSetPropertyData(device, &v, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) != noErr {
                    ok = false
                }
            }
            for element in s.mutes.keys.sorted() {
                guard let saved = s.mutes[element] else { continue }
                var m = address(kAudioDevicePropertyMute, scope, element)
                guard isSettable(device, &m) else { continue }
                var val: UInt32 = saved ? 1 : 0
                if AudioObjectSetPropertyData(device, &m, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) != noErr {
                    ok = false
                }
            }
        }
        restore(state.output, scope: kAudioObjectPropertyScopeOutput)
        restore(state.input, scope: kAudioObjectPropertyScopeInput)
        return ok
    }

    // MARK: Listeners (delivered on the main queue)

    final class Listener {
        private let object: AudioObjectID
        private var addr: AudioObjectPropertyAddress
        private let block: AudioObjectPropertyListenerBlock
        init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
              handler: @escaping @Sendable () -> Void) {
            self.object = object
            addr = Devices.address(selector, scope)
            block = { _, _ in handler() }
            guard AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr else { return nil }
        }
        deinit { AudioObjectRemovePropertyListenerBlock(object, &addr, .main, block) }
    }

    static func onDefaultOutputChange(_ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: system, selector: kAudioHardwarePropertyDefaultOutputDevice, handler: h)
    }
    static func onDeviceListChange(_ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: system, selector: kAudioHardwarePropertyDevices, handler: h)
    }
    static func onRateChange(_ device: AudioDeviceID, _ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: device, selector: kAudioDevicePropertyNominalSampleRate, handler: h)
    }
    static func onAliveChange(_ device: AudioDeviceID, _ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: device, selector: kAudioDevicePropertyDeviceIsAlive, handler: h)
    }
    static func onDataSourceChange(_ device: AudioDeviceID, _ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: device, selector: kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, handler: h)
    }
    /// The device missed an IO deadline (a dropout).
    static func onOverload(_ device: AudioDeviceID, _ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: device, selector: kAudioDeviceProcessorOverload, handler: h)
    }
    static func onProcessListChange(_ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: system, selector: kAudioHardwarePropertyProcessObjectList, handler: h)
    }
    static func onRunningOutputChange(_ process: AudioObjectID, _ h: @escaping @Sendable () -> Void) -> Listener? {
        Listener(object: process, selector: kAudioProcessPropertyIsRunningOutput, handler: h)
    }

    // MARK: Process objects

    static func processObject(pid: pid_t) -> (object: AudioObjectID, status: OSStatus) {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr else { return (AudioObjectID(kAudioObjectUnknown), status) }
        return (object, status)
    }
}

/// The 16-channel layout installed on the loopback, so players (Music, IINA, …) send every
/// bed channel instead of a stereo fallback: L R C LFE Ls Rs Lrs Rrs Lw Rw Ltf Rtf Ts Vhc
/// Ltr Rtr. Same labels as the Downmix app, so the two never fight over the device.
enum LoopbackLayout {
    struct Saved: Sendable {
        let output: Data?
        let input: Data?
    }

    static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
        kAudioChannelLabel_LeftWide, kAudioChannelLabel_RightWide,
        kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
        kAudioChannelLabel_TopCenterSurround, kAudioChannelLabel_VerticalHeightCenter,
        kAudioChannelLabel_TopBackLeft, kAudioChannelLabel_TopBackRight,
    ]

    static func capture(from device: AudioDeviceID) -> Saved {
        func read(_ scope: AudioObjectPropertyScope) -> Data? {
            var a = Devices.address(kAudioDevicePropertyPreferredChannelLayout, scope)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return nil }
            var data = Data(count: Int(size))
            let status = data.withUnsafeMutableBytes { AudioObjectGetPropertyData(device, &a, 0, nil, &size, $0.baseAddress!) }
            return status == noErr ? data.prefix(Int(size)) : nil
        }
        return Saved(output: read(kAudioObjectPropertyScopeOutput), input: read(kAudioObjectPropertyScopeInput))
    }

    @discardableResult
    static func restore(_ saved: Saved, on device: AudioDeviceID) -> Bool {
        var ok = true
        for (scope, data) in [(kAudioObjectPropertyScopeOutput, saved.output), (kAudioObjectPropertyScopeInput, saved.input)] {
            guard let data, !data.isEmpty else { continue }
            var a = Devices.address(kAudioDevicePropertyPreferredChannelLayout, scope)
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(device, &a, &settable) == noErr, settable.boolValue else { ok = false; continue }
            let status = data.withUnsafeBytes { AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(data.count), $0.baseAddress!) }
            if status != noErr { ok = false }
        }
        return ok
    }

    @discardableResult
    static func install(on device: AudioDeviceID) -> Bool {
        let count = min(labels.count, Devices.channels(device, scope: kAudioObjectPropertyScopeOutput))
        guard count >= 6 else { return false }
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        var payload = Data(count: offset + count * MemoryLayout<AudioChannelDescription>.size)
        payload.withUnsafeMutableBytes { raw in
            let layout = raw.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self)
            layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
            layout.pointee.mChannelBitmap = []
            layout.pointee.mNumberChannelDescriptions = UInt32(count)
            let d = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
            for i in 0..<count { d[i] = AudioChannelDescription(mChannelLabel: labels[i], mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        }
        var ok = true
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput] {
            var a = Devices.address(kAudioDevicePropertyPreferredChannelLayout, scope)
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(device, &a, &settable) == noErr, settable.boolValue else { ok = false; continue }
            let status = payload.withUnsafeBytes { AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(payload.count), $0.baseAddress!) }
            if status != noErr { ok = false }
        }
        return ok
    }
}
