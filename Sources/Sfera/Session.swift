import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import SferaCore
import Synchronization

/// One listening session: a private aggregate device clocked by your headphones/DAC,
/// plus the source (BlackHole, or a process tap on every other app). A single IOProc
/// reads the source, spatialises it and writes the result straight to the headphones.
/// No second thread, no ring buffer, no AVAudioEngine.
final class Session: @unchecked Sendable {
    enum Source: Equatable {
        /// BlackHole: every channel apps play (Atmos as a 9.1.6 bed, 5.1, stereo).
        case loopback(AudioDeviceID)
        /// Process tap: stereo mix of every app except Sfera (no BlackHole needed).
        case tap
    }

    enum Failure: LocalizedError {
        case coreAudio(String, OSStatus)
        case noChannels
        case sampleRate(Double)

        var errorDescription: String? {
            switch self {
            case .coreAudio(let step, let status): "Couldn't \(step) (Core Audio error \(status))."
            case .noChannels: "The source offered no input channels."
            case .sampleRate(let rate): rate > 0 ? "The output reported an unusable sample rate (\(rate) Hz)." : "Couldn't read the output's sample rate."
            }
        }

        /// Rates the DSP is built for (every filter, delay and FFT is designed from it).
        static let usableRates = 8000.0...768_000.0
    }

    /// Device properties mutated when opening a loopback session, so they can be restored
    /// on open failure or when Sfera hands the route back.
    struct DeviceProperties: Sendable {
        let outputUID: String
        let outputRate: Double?
        let loopbackUID: String
        let loopbackRate: Double?
        let loopbackLayout: LoopbackLayout.Saved?
    }

    /// Everything the IOProc touches, owned by the IOProc block.
    private final class Engine: @unchecked Sendable {
        let spatializer: Spatializer
        let channels: Int
        /// First aggregate input stream that belongs to the source.
        let inputStream: Int
        /// Aggregate output streams that belong to the headphones.
        let outputStreams: Int
        let callbacks = Atomic<Int>(0)
        let droppedOutputs = Atomic<Int>(0)
        let overloads = Atomic<Int>(0)
        let outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>
        var probe: ProbeRecorder?

        init(spatializer: Spatializer, channels: Int, inputStream: Int, outputStreams: Int) {
            self.spatializer = spatializer
            self.channels = channels
            self.inputStream = inputStream
            self.outputStreams = outputStreams
            outL = .allocate(capacity: spatializer.maxFrames)
            outR = .allocate(capacity: spatializer.maxFrames)
        }

        deinit { outL.deallocate(); outR.deallocate() }

        func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
            var one: Float = 1
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outs = UnsafeMutableAudioBufferListPointer(output)
            let bytes = MemoryLayout<Float>.size

            // Never echo anything back into the loopback (even if headphone buffers are missing).
            func zeroLoopbackOutputs() {
                if outs.count > outputStreams {
                    for i in outputStreams..<outs.count {
                        if let d = outs[i].mData { memset(d, 0, Int(outs[i].mDataByteSize)) }
                    }
                }
            }

            // Locate usable headphone output stream(s) within 0..<min(outputStreams, outs.count).
            let outLimit = min(outputStreams, outs.count)
            var first: UnsafeMutablePointer<Float>?
            var outStride = 1, total = 0, firstIndex = -1
            for i in 0..<outLimit {
                if let d = outs[i].mData {
                    let stride = Int(max(1, outs[i].mNumberChannels))
                    let frames = Int(outs[i].mDataByteSize) / (stride * bytes)
                    if frames > 0 {
                        first = d.assumingMemoryBound(to: Float.self)
                        outStride = stride
                        total = frames
                        firstIndex = i
                        break
                    }
                }
            }
            guard let first, total > 0 else {
                droppedOutputs.add(1, ordering: .relaxed)
                zeroLoopbackOutputs()
                return
            }

            // Planar headphones: R goes to the next usable headphone output stream, within its own size.
            var outRight: UnsafeMutablePointer<Float>?
            var outRightStride = 1, outRightFrames = 0
            if outStride == 1, firstIndex + 1 < outLimit {
                for i in (firstIndex + 1)..<outLimit {
                    if let d = outs[i].mData {
                        let stride = Int(max(1, outs[i].mNumberChannels))
                        let frames = Int(outs[i].mDataByteSize) / (stride * bytes)
                        if frames > 0 {
                            outRight = d.assumingMemoryBound(to: Float.self)
                            outRightStride = stride
                            outRightFrames = frames
                            break
                        }
                    }
                }
            }

            let sp = spatializer
            var done = 0
            while done < total {
                let n = min(total - done, sp.maxFrames)

                // Map every source stream starting at `inputStream` sequentially across 0..<channels.
                // Handles 1 interleaved stream, planar mono streams, or multi-stream stereo/surround.
                var ch = 0
                var totalSourceChannels = 0
                if inputStream < ins.count {
                    for s in inputStream..<ins.count {
                        let streamChannels = Int(ins[s].mNumberChannels)
                        guard streamChannels > 0 else { continue }
                        totalSourceChannels += streamChannels
                        let data = ins[s].mData?.assumingMemoryBound(to: Float.self)
                        let streamFrames = data == nil ? 0 : Int(ins[s].mDataByteSize) / (streamChannels * bytes)
                        let have = data == nil ? 0 : min(n, max(0, streamFrames - done))
                        for c in 0..<streamChannels {
                            guard ch < channels else { break }
                            let dst = sp.inputs[ch]
                            if let data, have > 0 {
                                vDSP_vsmul(data + (done * streamChannels + c), streamChannels, &one, dst, 1, vDSP_Length(have))
                                if have < n { vDSP_vclr(dst + have, 1, vDSP_Length(n - have)) }
                            } else {
                                vDSP_vclr(dst, 1, vDSP_Length(n))
                            }
                            ch += 1
                        }
                        if ch >= channels { break }
                    }
                }
                if totalSourceChannels == 1, channels >= 2 {
                    // True mono source → duplicate into R so stereo upmix stays centred.
                    sp.inputs[1].update(from: sp.inputs[0], count: n)
                    ch = max(ch, 2)
                }
                while ch < channels {
                    vDSP_vclr(sp.inputs[ch], 1, vDSP_Length(n))
                    ch += 1
                }

                probe?.record(sp.inputs, frames: n)
                sp.process(frames: n, outL: outL, outR: outR)

                // Headphones: L/R into the first stream (interleaved), or two planar streams.
                let base = first + done * outStride
                if outStride >= 2 {
                    if outStride > 2 { vDSP_vclr(base, 1, vDSP_Length(n * outStride)) }
                    vDSP_vsmul(outL, 1, &one, base, outStride, vDSP_Length(n))
                    vDSP_vsmul(outR, 1, &one, base + 1, outStride, vDSP_Length(n))
                } else if let outRight {
                    base.update(from: outL, count: n)
                    let room = min(n, max(0, outRightFrames - done))
                    if room > 0 {
                        vDSP_vsmul(outR, 1, &one, outRight + done * outRightStride, outRightStride, vDSP_Length(room))
                    }
                } else {
                    var half: Float = 0.5
                    vDSP_vasm(outL, 1, outR, 1, &half, base, 1, vDSP_Length(n))
                }
                done += n
            }
            zeroLoopbackOutputs()
            callbacks.add(1, ordering: .relaxed)
        }
    }

    let source: Source
    let output: AudioDeviceID
    let sampleRate: Double
    let channels: Int
    /// Properties of shared devices before this session mutated them (loopback only).
    let priorProperties: DeviceProperties?
    /// True if disabling unused IOProc streams failed (e.g. headset mic or loopback echo stream).
    private(set) var streamUsageWarning = false
    var spatializer: Spatializer { engine.spatializer }
    var callbacks: Int { engine.callbacks.load(ordering: .relaxed) }
    /// Callbacks where Core Audio delivered no usable headphone output buffer.
    var droppedOutputs: Int { engine.droppedOutputs.load(ordering: .relaxed) }
    /// IO deadlines the aggregate missed (each one is a dropout).
    var overloads: Int { engine.overloads.load(ordering: .relaxed) }
    /// Which device's clock drives the session (for the log).
    let clockedBy: String

    private let engine: Engine
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var overloadListener: Devices.Listener?
    private let queue = DispatchQueue(label: "dev.sfera.io", qos: .userInteractive)

    /// Builds the device and starts playing. Throws if any step fails (nothing is left behind).
    init(source: Source, output: AudioDeviceID, settings: LiveSettings, probe: ProbeRecorder? = nil) throws {
        self.source = source
        self.output = output
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
        ]
        guard let outputUID = Devices.uid(output) else { throw Failure.coreAudio("read the output device", -1) }
        var channels = 2
        var tap = AudioObjectID(kAudioObjectUnknown)
        var clock = Devices.name(output)
        var capturedProps: DeviceProperties?

        func rollbackProperties() {
            guard let p = capturedProps else { return }
            Self.restoreDeviceProperties(p)
        }

        switch source {
        case .loopback(let loop):
            channels = min(Layout.loopback.count, Devices.channels(loop, scope: kAudioObjectPropertyScopeInput))
            guard channels >= 2, let loopUID = Devices.uid(loop) else { throw Failure.noChannels }
            let prevOutRate = Devices.nominalRate(output)
            let prevLoopRate = Devices.nominalRate(loop)
            let prevLayout = channels >= 6 ? LoopbackLayout.capture(from: loop) : nil
            var changedLayout: LoopbackLayout.Saved?
            if channels >= 6 {
                if LoopbackLayout.install(on: loop) {
                    changedLayout = prevLayout
                } else {
                    Log.write(.route, "warning: couldn't install preferred multichannel layout on \(Devices.name(loop))")
                }
            }
            // Same nominal rate on both, so the aggregate only corrects clock drift. Follow
            // the player's rate when the headphones can.
            let wanted = prevLoopRate
            let targetRate = wanted > 0 && Devices.supports(rate: wanted, device: output) ? wanted : prevOutRate
            var changedOutRate: Double?
            var changedLoopRate: Double?
            if targetRate > 0 {
                if abs(prevOutRate - targetRate) >= 0.5 {
                    if Devices.setNominalRate(targetRate, device: output) {
                        changedOutRate = prevOutRate > 0 ? prevOutRate : nil
                    } else {
                        Log.write(.route, "warning: couldn't set \(Devices.name(output)) rate to \(Int(targetRate)) Hz (remains \(Int(Devices.nominalRate(output))) Hz)")
                    }
                }
                let actualOutRate = Devices.nominalRate(output)
                let matchRate = actualOutRate > 0 ? actualOutRate : targetRate
                if abs(Devices.nominalRate(loop) - matchRate) >= 0.5 {
                    if Devices.setNominalRate(matchRate, device: loop) {
                        changedLoopRate = prevLoopRate > 0 ? prevLoopRate : nil
                    } else {
                        Log.write(.route, "warning: couldn't match \(Devices.name(loop)) rate to \(Int(matchRate)) Hz (remains \(Int(Devices.nominalRate(loop))) Hz)")
                    }
                }
                let finalOut = Devices.nominalRate(output), finalLoop = Devices.nominalRate(loop)
                if finalOut > 0, finalLoop > 0, abs(finalOut - finalLoop) >= 0.5 {
                    Log.write(.route, "warning: rate mismatch after setup (\(Devices.name(loop)) \(Int(finalLoop)) Hz vs \(Devices.name(output)) \(Int(finalOut)) Hz)")
                }
            }
            if changedOutRate != nil || changedLoopRate != nil || changedLayout != nil {
                capturedProps = DeviceProperties(outputUID: outputUID, outputRate: changedOutRate,
                                                 loopbackUID: loopUID, loopbackRate: changedLoopRate,
                                                 loopbackLayout: changedLayout)
            }
            aggregate[kAudioAggregateDeviceNameKey] = "Sfera"
            aggregate[kAudioAggregateDeviceUIDKey] = "dev.sfera.session.\(UUID().uuidString)"
            // Who clocks the session. A wired DAC does (its output is never resampled) and
            // BlackHole follows it. A Bluetooth headphone's clock is too unsteady for that:
            // after a few seconds the aggregate's read position in BlackHole slides off the
            // part the player writes and Sfera reads silence (seen with WH-1000XM5). There
            // BlackHole clocks it and the headphones follow; the stream is re-encoded anyway.
            let loopbackClocks = Devices.isWireless(output)
            if loopbackClocks { clock = Devices.name(loop) }
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = loopbackClocks ? loopUID : outputUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [
                [kAudioSubDeviceUIDKey: outputUID, kAudioSubDeviceDriftCompensationKey: loopbackClocks ? 1 : 0],
                [kAudioSubDeviceUIDKey: loopUID, kAudioSubDeviceDriftCompensationKey: loopbackClocks ? 0 : 1],
            ]

        case .tap:
            // Never create a global muting tap without excluding Sfera itself, or Sfera
            // would mute or recirculate its own output.
            let (own, pidStatus) = Devices.processObject(pid: getpid())
            guard pidStatus == noErr, own != kAudioObjectUnknown else {
                let err = pidStatus != noErr ? pidStatus : OSStatus(kAudioHardwareBadObjectError)
                throw Failure.coreAudio("identify Sfera for the audio tap", err)
            }
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
            description.name = "Sfera"
            description.uuid = UUID()
            description.isPrivate = true
            description.muteBehavior = .mutedWhenTapped
            let status = AudioHardwareCreateProcessTap(description, &tap)
            guard status == noErr else { throw Failure.coreAudio("create the audio tap", status) }
            aggregate[kAudioAggregateDeviceNameKey] = "Sfera"
            aggregate[kAudioAggregateDeviceUIDKey] = "dev.sfera.session.\(UUID().uuidString)"
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
            aggregate[kAudioAggregateDeviceTapAutoStartKey] = true
            aggregate[kAudioAggregateDeviceTapListKey] = [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]]
        }

        var device = AudioObjectID(kAudioObjectUnknown)
        let created = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard created == noErr else {
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            rollbackProperties()
            throw Failure.coreAudio("create Sfera's audio device", created)
        }
        // Read once: a second query could fail where the first succeeded. A zero or absurd
        // rate would turn every filter coefficient into NaN/Inf, so refuse to start instead.
        let aggregateRate = Devices.nominalRate(device)
        let rate = aggregateRate > 0 ? aggregateRate : Devices.nominalRate(output)
        guard Failure.usableRates.contains(rate) else {
            AudioHardwareDestroyAggregateDevice(device)
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            rollbackProperties()
            throw Failure.sampleRate(rate)
        }
        self.channels = channels
        clockedBy = clock
        sampleRate = rate
        priorProperties = capturedProps
        tapID = tap
        aggregateID = device

        // The headphones' own inputs (a headset mic) come first; they stay closed.
        let skipIn = Devices.streamCount(output, scope: kAudioObjectPropertyScopeInput)
        let ownOut = max(1, Devices.streamCount(output, scope: kAudioObjectPropertyScopeOutput))
        let spatializer = Spatializer(sampleRate: sampleRate, channels: channels, settings: settings, maxFrames: 4096)
        engine = Engine(spatializer: spatializer, channels: channels, inputStream: skipIn, outputStreams: ownOut)
        engine.probe = probe

        let engine = self.engine
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, output, _ in
            engine.render(input: input, output: output)
        }
        do {
            guard status == noErr, let proc else { throw Failure.coreAudio("attach to the audio device", status) }
            procID = proc
            let inStatus = Self.setStreamUsage(device, proc: proc, scope: kAudioObjectPropertyScopeInput) { $0 >= skipIn }
            if inStatus != noErr {
                streamUsageWarning = true
                Log.write(.health, "warning: couldn't disable unused input streams on aggregate (Core Audio error \(inStatus)); headset mic may stay open")
            }
            let outStatus = Self.setStreamUsage(device, proc: proc, scope: kAudioObjectPropertyScopeOutput) { $0 < ownOut }
            if outStatus != noErr {
                streamUsageWarning = true
                Log.write(.health, "warning: couldn't disable loopback output streams on aggregate (Core Audio error \(outStatus))")
            }
            let started = AudioDeviceStart(device, proc)
            guard started == noErr else { throw Failure.coreAudio("start playing", started) }
            overloadListener = Devices.onOverload(device) { [engine] in engine.overloads.add(1, ordering: .relaxed) }
        } catch {
            teardown()
            rollbackProperties()
            throw error
        }
    }

    static func restoreDeviceProperties(_ props: DeviceProperties) {
        if let outRate = props.outputRate, let out = Devices.device(uid: props.outputUID) {
            _ = Devices.setNominalRate(outRate, device: out)
        }
        if let loop = Devices.device(uid: props.loopbackUID), Devices.otherCapturers(of: loop).isEmpty {
            if let loopRate = props.loopbackRate {
                _ = Devices.setNominalRate(loopRate, device: loop)
            }
            if let layout = props.loopbackLayout {
                _ = LoopbackLayout.restore(layout, on: loop)
            }
        }
    }

    deinit { teardown() }

    func update(_ settings: LiveSettings) { engine.spatializer.update(settings) }

    func stop() { teardown() }

    private func teardown() {
        overloadListener = nil
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Switches streams on or off for this IOProc only (kAudioDevicePropertyIOProcStreamUsage),
    /// so unused hardware inputs never start and nothing is written to the loopback.
    @discardableResult
    private static func setStreamUsage(_ device: AudioObjectID, proc: AudioDeviceIOProcID,
                                       scope: AudioObjectPropertyScope, on: (Int) -> Bool) -> OSStatus {
        let total = Devices.streamCount(device, scope: scope)
        guard total > 0, (0..<total).contains(where: { !on($0) }) else { return noErr }
        var address = Devices.address(kAudioDevicePropertyIOProcStreamUsage, scope)
        let size = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + max(0, total - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(total)
        let flags = raw.advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
            .assumingMemoryBound(to: UInt32.self)
        for i in 0..<total { flags[i] = on(i) ? 1 : 0 }
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), raw)
    }
}

/// Records the first seconds of a session's input (probes only).
final class ProbeRecorder: @unchecked Sendable {
    let channels: Int, capacity: Int
    let data: [UnsafeMutablePointer<Float>]
    private let position = Atomic<Int>(0)

    init(channels: Int, frames: Int) {
        self.channels = channels
        capacity = frames
        data = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            return p
        }
    }

    deinit { data.forEach { $0.deallocate() } }

    var frames: Int { position.load(ordering: .acquiring) }

    func record(_ inputs: [UnsafeMutablePointer<Float>], frames n: Int) {
        let at = position.load(ordering: .relaxed)
        let count = min(n, capacity - at)
        guard count > 0 else { return }
        for ch in 0..<min(channels, inputs.count) { (data[ch] + at).update(from: inputs[ch], count: count) }
        position.store(at + count, ordering: .releasing)
    }
}
