// trackpad-music — live mode for nospeaker
//
// Listens to an audio loopback device (BlackHole) and drives the Force Touch trackpad's haptic motor
// with what it hears: the bass becomes a thump you feel, the melody becomes a faint tone you can hear.
//
//   trackpad-music                     listen to BlackHole, play it on the trackpad
//   trackpad-music --device 16ch      pick another loopback device by name
//   trackpad-music --list             show audio devices and trackpads
//   trackpad-music --demo             send a test song through BlackHole first
//   trackpad-music --help
//
// Set Apple Music (or any app) to output to BlackHole — or to a Multi-Output Device that includes
// BlackHole — then run this. Nothing is played through the speakers: the trackpad is the speaker.
//
// The trackpad's motor is quiet and directional: put the machine on a hard surface, take your hands
// off the glass, and get your ear close. This is a haptic remix, not hi-fi: it follows the bass,
// the melody and the transients, not the full mix.
//
// Private API: MultitouchSupport is undocumented and may change with any macOS update. The motor is
// never driven past its normal maximum. Audio capture uses only public Core Audio APIs.
//
// Haptic driving pattern adapted from nospeaker by Cody Collier (MIT), github.com/os6/nospeaker.

import Accelerate
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Clock, errors, small helpers

let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()
let timeScale = Double(timebase.numer) / Double(timebase.denom) / 1e9

func now() -> Double { Double(mach_absolute_time()) * timeScale }

func waitUntil(_ t: Double) {
    while true {
        let remaining = t - now()
        if remaining <= 0 { return }
        if remaining > 0.0015 { usleep(useconds_t((remaining - 0.0015) * 1_000_000)) }
    }
}

/// Stops with a plain explanation: a headline, then what happened and what to do, indented.
func fail(_ message: String, headline: String = "trackpad-music can't play.", code: Int32 = 1) -> Never {
    let body = message.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    FileHandle.standardError.write(("\n  " + headline + "\n\n" + body + "\n\n").data(using: .utf8)!)
    exit(code)
}

func usageError(_ message: String) -> Never {
    fail(message + "\nSee trackpad-music --help for the options.", headline: "trackpad-music didn't understand that.", code: 64)
}

func clamp(_ x: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, x)) }

// MARK: - Core Audio: devices, formats, capture

func propertyAddress(_ selector: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

func audioDevices() -> [AudioDeviceID] {
    var address = propertyAddress(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func deviceName(_ id: AudioDeviceID) -> String {
    var address = propertyAddress(kAudioObjectPropertyName)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: CFString?
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
    }
    guard status == noErr, let value else { return "Unknown device" }
    return value as String
}

func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
    var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBuffer>.alignment)
    defer { memory.deallocate() }
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, memory) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func streamFormat(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
    var address = propertyAddress(kAudioDevicePropertyStreamFormat, scope)
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var format = AudioStreamBasicDescription()
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format) == noErr else { return nil }
    return format
}

func defaultOutputName() -> String {
    var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return "unknown" }
    return deviceName(device)
}

/// Finds the loopback device by name (case-insensitive substring), preferring "BlackHole".
func findLoopback(preferred: String?) -> AudioDeviceID? {
    let devices = audioDevices()
    if let preferred {
        let needle = preferred.lowercased()
        for id in devices where channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0 && deviceName(id).lowercased().contains(needle) {
            return id
        }
        return nil
    }
    for id in devices where deviceName(id).lowercased().contains("blackhole") && channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0 {
        return id
    }
    return nil
}

/// One capture device, read with an IOProc. The real-time callback only downmixes to mono and
/// appends to a ring buffer; the analysis runs on its own thread.
final class AudioCapture {
    let device: AudioDeviceID
    let name: String
    let sampleRate: Double
    let channels: Int
    let isFloat: Bool
    let isInterleaved: Bool
    let bitsPerChannel: Int

    private var procID: AudioDeviceIOProcID?
    private var lock = os_unfair_lock()
    private var ring = [Float](repeating: 0, count: 1 << 16)
    private var writeIndex = 0
    private var available = 0
    private var running = false

    init(device: AudioDeviceID) {
        self.device = device
        self.name = deviceName(device)
        guard let format = streamFormat(device, scope: kAudioObjectPropertyScopeInput), format.mChannelsPerFrame > 0 else {
            fail("""
            "\(name)" has no usable input channels.
            Run trackpad-music --list to see the audio devices.
            """)
        }
        sampleRate = format.mSampleRate
        channels = Int(format.mChannelsPerFrame)
        isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        isInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        bitsPerChannel = Int(format.mBitsPerChannel)
        guard sampleRate > 0, isFloat, bitsPerChannel == 32 else {
            fail("""
            "\(name)" uses an audio format this doesn't understand (\(Int(sampleRate)) Hz, \(bitsPerChannel) bits).
            BlackHole's default 32-bit float output is the one to use.
            """)
        }
    }

    deinit { stop() }

    func start() {
        guard !running else { return }
        var frames: UInt32 = 512
        var sizeAddress = propertyAddress(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(device, &sizeAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

        let block: AudioDeviceIOBlock = { [weak self] _, input, _, _, _ in
            self?.handle(input)
        }
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil, block)
        guard status == noErr, procID != nil else {
            fail("""
            Couldn't open "\(name)" for listening (Core Audio error \(status)).
            Make sure it's still connected, then try again.
            """)
        }
        status = AudioDeviceStart(device, procID!)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, procID!)
            procID = nil
            fail("""
            Couldn't start listening to "\(name)" (Core Audio error \(status)).
            If macOS asked for microphone access, allow it in System Settings > Privacy & Security > Microphone.
            """)
        }
        running = true
    }

    func stop() {
        guard running, let procID else { return }
        running = false
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// rt-safe: trylock, downmix to mono, push into the ring. Drops a block rather than blocking the
    /// audio thread if the reader is busy.
    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        guard os_unfair_lock_trylock(&lock) else { return }
        defer { os_unfair_lock_unlock(&lock) }

        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))

        if isInterleaved {
            guard let first = list.first, let data = first.mData else { return }
            let stride = max(1, Int(first.mNumberChannels))
            let frameCount = Int(first.mDataByteSize) / (stride * MemoryLayout<Float>.size)
            let samples = data.assumingMemoryBound(to: Float.self)
            let usable = min(2, stride)
            for frame in 0..<frameCount {
                var sum: Float = 0
                for c in 0..<usable { sum += samples[frame * stride + c] }
                push(sum / Float(usable))
            }
        } else {
            guard let first = list.first, let data = first.mData else { return }
            let frameCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let a = data.assumingMemoryBound(to: Float.self)
            let b = list.count > 1 ? list[1].mData?.assumingMemoryBound(to: Float.self) : nil
            for frame in 0..<frameCount {
                let sum = a[frame] + (b?[frame] ?? 0)
                push(sum / (b == nil ? 1 : 2))
            }
        }
    }

    private func push(_ sample: Float) {
        ring[writeIndex] = sample
        writeIndex = (writeIndex + 1) % ring.count
        if available < ring.count { available += 1 }
    }

    /// Takes everything captured since the last call.
    func drain(into out: inout [Float]) {
        os_unfair_lock_lock(&lock)
        var index = (writeIndex - available + ring.count) % ring.count
        let count = available
        available = 0
        os_unfair_lock_unlock(&lock)
        out.reserveCapacity(out.count + count)
        for _ in 0..<count {
            out.append(ring[index])
            index = (index + 1) % ring.count
        }
    }
}

// MARK: - Analysis: spectrum → bass thump + melody tones

struct Peak {
    var hz: Double
    var amp: Double
}

final class Analyzer {
    let sampleRate: Double
    let size = 2048
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let window: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var magnitudes: [Float]

    let voices: Int
    let bassGain: Double
    let midGain: Double
    let highGain: Double
    let clarity: Double

    private var level: Float = 0
    private var punch: Double = 0
    private var previousBass: Double = 0
    private var previousTones: [Peak] = []
    private var peakDb: Double = -120

    init(sampleRate: Double, voices: Int, bassGain: Double, midGain: Double, highGain: Double, clarity: Double) {
        self.sampleRate = sampleRate
        self.voices = voices
        self.bassGain = bassGain
        self.midGain = midGain
        self.highGain = highGain
        self.clarity = clarity
        log2n = vDSP_Length(log2(Double(size)).rounded())
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        var w = [Float](repeating: 0, count: size)
        vDSP_hann_window(&w, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        window = w
        real = [Float](repeating: 0, count: size / 2)
        imag = [Float](repeating: 0, count: size / 2)
        magnitudes = [Float](repeating: 0, count: size / 2)
    }

    deinit { vDSP_destroy_fftsetup(fftSetup) }

    func spectrum(_ samples: [Float]) -> [Float] {
        var windowed = [Float](repeating: 0, count: size)
        samples.withUnsafeBufferPointer { source in
            vDSP_vmul(source.baseAddress!, 1, window, 1, &windowed, 1, vDSP_Length(size))
        }
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) { complex in
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(size / 2))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(size / 2))
            }
        }
        return magnitudes
    }

    /// Spectral flatness in [0, 1]: near 1 is noise-like (cymbals, distortion, breath), near 0 is
    /// tonal (a note, a bass line). The motor turns noise into a buzz, so we use this to stay quiet
    /// on broadband frames instead of amplifying them.
    private func flatness(_ s: [Float], lo: Double, hi: Double) -> Double {
        let binHz = sampleRate / Double(size)
        let a = max(2, Int(lo / binHz)), b = min(size / 2 - 2, Int(hi / binHz))
        guard b > a else { return 1 }
        var logSum = 0.0, sum = 0.0, count = 0.0
        for i in a...b {
            let value = Double(s[i]) + 1e-12
            logSum += log(value)
            sum += value
            count += 1
        }
        let arithmetic = sum / count
        return arithmetic > 0 ? clamp(exp(logSum / count) / arithmetic, 0, 1) : 1
    }

    /// Strongest local maxima in a band, at least `minRatio` apart. A peak must clear both the
    /// band's loudest bin and its average, which rejects the ragged bumps of a noisy spectrum.
    private func peaks(_ spectrum: [Float], lo: Double, hi: Double, count: Int,
                       gain: Double, minRatio: Double, prominence: Double = 2.0) -> [Peak] {
        let binHz = sampleRate / Double(size)
        let loBin = max(2, Int(lo / binHz))
        let hiBin = min(size / 2 - 2, Int(hi / binHz))
        guard hiBin > loBin, count > 0 else { return [] }

        var bandMax: Float = 0
        var bandSum = 0.0
        for i in loBin...hiBin {
            bandMax = max(bandMax, spectrum[i])
            bandSum += Double(spectrum[i])
        }
        guard bandMax > 1e-9 else { return [] }
        let bandMean = bandSum / Double(hiBin - loBin + 1)
        let gate = max(Double(bandMax) * 0.14, bandMean * prominence)

        var candidates: [(hz: Double, amp: Double, score: Double)] = []
        for i in loBin...hiBin {
            let a = spectrum[i - 1], b = spectrum[i], c = spectrum[i + 1]
            guard b >= a, b > c else { continue }
            guard Double(b) >= gate else { continue }
            let denominator = a - 2 * b + c
            var offset = 0.0
            if abs(denominator) > 1e-9 { offset = Double(0.5 * (a - c) / denominator) }
            let hz = clamp((Double(i) + offset) * binHz, lo, hi)
            candidates.append((hz, Double(b) * gain, Double(b) * gain))
        }
        candidates.sort { $0.score > $1.score }

        var chosen: [Peak] = []
        for candidate in candidates {
            if chosen.contains(where: { abs(log(candidate.hz / $0.hz)) < log(minRatio) }) { continue }
            chosen.append(Peak(hz: candidate.hz, amp: candidate.amp))
            if chosen.count == count { break }
        }
        return chosen
    }

    /// True when two notes form a simple interval (octave, fifth, fourth, third). Consonant pairs
    /// beat less on the motor and sound like two notes instead of a growl.
    private func isConsonant(_ a: Double, _ b: Double) -> Bool {
        let ratio = a > b ? a / b : b / a
        let simple = [2.0, 1.5, 4.0 / 3.0, 1.25, 1.2, 3.0]
        return simple.contains { abs(ratio - $0) < 0.045 }
    }

    /// Melody peaks above the bass. Harmonic multiples of the bass are dropped: replaying them only
    /// thickens the low end into mud.
    private func melody(_ spectrum: [Float], bassHz: Double?, count: Int, gain: Double) -> [Peak] {
        guard count > 0 else { return [] }
        var found = peaks(spectrum, lo: 250, hi: 3800, count: count * 3, gain: 1,
                          minRatio: 1.12, prominence: 2.4)
        if let bassHz, bassHz > 0 {
            found.removeAll { peak in
                let multiple = peak.hz / bassHz
                let nearest = multiple.rounded()
                return nearest >= 2 && nearest <= 4 && abs(multiple - nearest) < 0.045
            }
        }
        found.sort { $0.amp > $1.amp }
        guard let first = found.first else { return [] }

        var chosen = [first]
        if count > 1 {
            var pool = Array(found.dropFirst())
            while chosen.count < count, !pool.isEmpty {
                let candidate = pool.removeFirst()
                if chosen.contains(where: { abs(log($0.hz / candidate.hz)) < log(1.06) }) { continue }
                // Take a consonant interval, or a note that is clearly present (not a stray bump).
                if isConsonant(candidate.hz, first.hz) || candidate.amp >= first.amp * 0.55 {
                    chosen.append(candidate)
                }
            }
        }
        return chosen.prefix(count).map {
            Peak(hz: $0.hz, amp: $0.amp * ($0.hz < 1500 ? midGain : highGain) * gain)
        }
    }

    /// Returns tones and an overall level, or nil when the input is silent.
    /// Loopback levels vary enormously between devices (a 64-channel BlackHole can be 40 dB quieter
    /// than a 2-channel one), so the level is mapped relative to a slowly decaying recent peak.
    func analyze(_ samples: [Float], gain: Double) -> (tones: [Peak], level: Float, db: Double)? {
        guard samples.count >= size else { return nil }
        let slice = Array(samples.suffix(size))
        var rms: Float = 0
        slice.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(size)) }
        let db = 20 * log10(max(Double(rms), 1e-7))

        if db > -84 {
            if db > peakDb { peakDb = db } else { peakDb = max(db, peakDb - 0.015) }
        }
        let reference = max(peakDb, db)

        let spectrum = spectrum(slice)

        // Trust tonal frames, stay quiet on noise. `clarity` moves the cutoff: higher clarity is
        // stricter, which is clearer on dense music but drops more of the mix.
        let flat = flatness(spectrum, lo: 150, hi: 4000)
        let limit = 0.50 - 0.30 * clarity
        let tonality = clamp((limit - flat) / max(0.08, limit * 0.9), 0, 1)

        // Loudness relative to the recent peak, scaled by how tonal the frame is. Without the
        // tonality factor, a quiet noisy passage gets amplified to full strength and turns to mush.
        let offset = 20 * log10(max(gain, 0.001))
        let normalized = clamp((db - (reference - 24) + offset) / 24, 0, 1)
        var target = Float(pow(normalized, 1.15) * tonality)

        // Bass: 55–240 Hz, one voice, a little louder because the motor feels it more than it radiates.
        let bass = peaks(spectrum, lo: 55, hi: 240, count: 1, gain: bassGain,
                         minRatio: 1.0, prominence: 2.2)

        // Fewer melody notes when the frame is only partly tonal; none when it is mostly noise.
        var melodyVoices = voices
        if tonality < 0.30 {
            melodyVoices = 0
        } else if tonality < 0.60 {
            melodyVoices = min(1, voices)
        }
        let rest = melody(spectrum, bassHz: bass.first?.hz, count: melodyVoices, gain: 1)

        var tones = bass + rest
        // Avoid two almost-identical notes, which beat into a buzz rather than a chord.
        if tones.count > 1 {
            var unique: [Peak] = []
            for tone in tones {
                if unique.contains(where: { abs(log($0.hz / tone.hz)) < log(1.03) }) { continue }
                unique.append(tone)
            }
            tones = unique
        }

        // Glide toward the new pitch instead of jumping: at most ~6% per frame, so a moving melody
        // is a smooth swoop and a held note stays put.
        let maxStep = log(1.06)
        for i in tones.indices {
            guard let previous = previousTones.min(by: {
                abs(log($0.hz / tones[i].hz)) < abs(log($1.hz / tones[i].hz))
            }), abs(log(previous.hz / tones[i].hz)) < log(1.4) else { continue }
            let step = clamp(log(tones[i].hz / previous.hz), -maxStep, maxStep)
            tones[i].hz = previous.hz * exp(step)
        }
        previousTones = tones

        // Kick detection: a jump in low-frequency energy in this frame.
        let binHz = sampleRate / Double(size)
        let lowA = max(2, Int(55 / binHz)), lowB = min(size / 2 - 1, Int(240 / binHz))
        var lowEnergy: Float = 0
        for i in lowA...lowB { lowEnergy += spectrum[i] }
        let lowDb = 20 * log10(max(Double(lowEnergy), 1e-9))
        if lowDb - previousBass > 3.0 { punch = 1.0 }
        previousBass = lowDb
        punch *= 0.86

        target *= Float(1 + 0.4 * punch)
        level += (target - level) * (target > level ? 0.55 : 0.18)
        level = min(level, 1)

        let floor = max(-88.0, reference - 32)
        if db < floor || level < 0.02 || tones.isEmpty { return nil }
        if tonality < 0.12 && punch < 0.2 { return nil }

        // Balance the mix with a square-root compression: a melody that is much quieter than the
        // bass in the raw spectrum would otherwise be buried, leaving only a thump. The motor
        // re-normalizes the mix, so this only decides how the notes share it.
        let sum = max(tones.reduce(0) { $0 + sqrt(max($1.amp, 0)) }, 1e-9)
        tones = tones.map { Peak(hz: $0.hz, amp: sqrt(max($0.amp, 0)) / sum) }

        return (tones.sorted { $0.hz < $1.hz }, level, db)
    }
}

// MARK: - The haptic motor (MultitouchSupport, resolved at run time)

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let pointer = dlsym(mt, name) else { return nil }
    return unsafeBitCast(pointer, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

struct TrackpadInfo {
    var deviceID: UInt64
    var builtIn: Bool
}

func trackpads() -> [TrackpadInfo] {
    guard let createList, let getID, let list = createList()?.takeRetainedValue() else { return [] }
    var result: [TrackpadInfo] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let device = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(device, &id) == 0 { result.append(TrackpadInfo(deviceID: id, builtIn: isBuiltIn?(device) ?? false)) }
    }
    return result
}

func openMotor(preferExternal: Bool) -> Motor {
    guard let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("""
        This version of macOS doesn't have the trackpad functions this needs.
        Private MultitouchSupport APIs change between releases; this was made for macOS 12 to 27.
        """, headline: "No haptic motor API on this Mac.")
    }
    let found = trackpads()
    guard !found.isEmpty else {
        fail("""
        No trackpad was found.
        Connect a Magic Trackpad (2 or newer, with Force Touch) and run it again.
        """, headline: "No trackpad.")
    }
    let ordered = found.sorted { ($0.builtIn ? 0 : 1) < ($1.builtIn ? 0 : 1) }
    for pad in ordered {
        if preferExternal && pad.builtIn { continue }
        if let ref = actuatorCreate(pad.deviceID)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
            return Motor(ref: ref, pointer: Unmanaged.passUnretained(ref as AnyObject).toOpaque(),
                         builtIn: pad.builtIn, close: actuatorClose)
        }
    }
    if preferExternal {
        fail("""
        --external was given, but no external trackpad was found.
        Turn on your Magic Trackpad (2 or newer) and run it again.
        """, headline: "No external trackpad.")
    }
    fail("""
    Found a trackpad, but it has no haptic motor (Force Touch), so it can't make sound.
    It needs a MacBook from 2015 or later, or a Magic Trackpad 2 or newer.
    """, headline: "This trackpad can't play.")
}

final class Motor {
    static var actuations = 0
    static var failures = 0

    private let ref: CFTypeRef
    private let pointer: UnsafeMutableRawPointer
    let builtIn: Bool
    private let closeFunction: ActuatorClose?
    private var closed = false
    init(ref: CFTypeRef, pointer: UnsafeMutableRawPointer, builtIn: Bool, close: ActuatorClose?) {
        self.ref = ref
        self.pointer = pointer
        self.builtIn = builtIn
        self.closeFunction = close
    }

    /// Releases the actuator exactly once, whether we're shutting down or being deinitialized.
    func shutdown() {
        guard !closed else { return }
        closed = true
        _ = closeFunction?(ref)
    }

    deinit { shutdown() }

    /// One actuation, with the tones mixed together. `ms` is how long the motor is driven.
    func play(tones: [Peak], ms: Double, level: Float) {
        guard !tones.isEmpty, let actuationCreate, let actuationPlay else { return }
        let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
        let shape: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
            "Tones": tones.map {
                ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0,
                 "FrequencykHz": clamp($0.hz, 80, 4000) / 1000]
            },
        ]
        guard let actuation = actuationCreate(shape as CFDictionary, 0) else {
            Motor.failures += 1
            return
        }
        let status = actuationPlay(actuation, pointer, 0, min(1, max(0, level)), 0)
        if status == 0 { Motor.actuations += 1 } else { Motor.failures += 1 }
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
    }
}

// MARK: - Demo song (writes to BlackHole so the whole chain can be tested without any other app)

func renderDemoSong(sampleRate: Double) -> [Float] {
    let bpm = 112.0
    let beat = 60 / bpm
    let bars = 8
    let length = Int(Double(bars * 4) * beat * sampleRate) + 1
    var mono = [Float](repeating: 0, count: length + Int(2 * sampleRate))

    func addTone(start: Double, duration: Double, hz: Double, amp: Double, decay: Double, attack: Double = 0.004) {
        let first = Int(start * sampleRate)
        let count = Int(duration * sampleRate)
        guard count > 0 else { return }
        var phase = 0.0
        let step = 2 * Double.pi * hz / sampleRate
        for i in 0..<count {
            let index = first + i
            guard index >= 0, index < mono.count else { break }
            let t = Double(i) / sampleRate
            let envelope = exp(-decay * t) * min(1, t / attack)
            mono[index] += Float(sin(phase) * amp * envelope)
            phase += step
        }
    }

    func addNoise(start: Double, duration: Double, amp: Double, decay: Double) {
        let first = Int(start * sampleRate)
        let count = Int(duration * sampleRate)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<count {
            let index = first + i
            guard index >= 0, index < mono.count else { break }
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Int64(seed >> 40) % 2001) / 1000 - 1
            let t = Double(i) / sampleRate
            mono[index] += noise * Float(amp * exp(-decay * t))
        }
    }

    func kick(start: Double, amp: Double = 0.9) {
        let first = Int(start * sampleRate)
        let count = Int(0.22 * sampleRate)
        var phase = 0.0
        for i in 0..<count {
            let index = first + i
            guard index >= 0, index < mono.count else { break }
            let t = Double(i) / sampleRate
            let hz = 45 + 110 * exp(-t / 0.028)
            mono[index] += Float(sin(phase) * amp * exp(-t / 0.08))
            phase += 2 * Double.pi * hz / sampleRate
        }
    }

    // A minor: Am – F – C – G, two bars each.
    let roots = [110.0, 87.31, 130.81, 98.0]
    let melody: [Double] = [659.25, 880.0, 1046.5, 880.0, 783.99, 659.25, 587.33, 659.25,
                            698.46, 880.0, 783.99, 698.46, 659.25, 587.33, 523.25, 587.33,
                            523.25, 659.25, 783.99, 659.25, 880.0, 1046.5, 880.0, 783.99,
                            783.99, 698.46, 659.25, 587.33, 523.25, 587.33, 659.25, 783.99]

    for bar in 0..<bars {
        let barStart = Double(bar * 4) * beat
        let root = roots[(bar / 2) % roots.count]
        for e in 0..<8 {
            let t = barStart + Double(e) * beat / 2
            if e % 2 == 0 { kick(start: t) }
            if e % 2 == 1 { addNoise(start: t, duration: 0.14, amp: 0.22, decay: 26) }
            addNoise(start: t, duration: 0.045, amp: 0.06, decay: 80)
        }
        for b in 0..<4 {
            addTone(start: barStart + Double(b) * beat, duration: beat * 0.9, hz: root, amp: 0.30, decay: 3.2)
        }
        for n in 0..<4 {
            let index = (bar * 4 + n) % melody.count
            addTone(start: barStart + Double(n) * beat, duration: beat * 0.85, hz: melody[index], amp: 0.17, decay: 2.6)
        }
    }

    // Normalize and make stereo.
    var peak: Float = 0
    for value in mono { peak = max(peak, abs(value)) }
    let scale = peak > 0 ? 0.55 / peak : 1
    var stereo = [Float](repeating: 0, count: mono.count * 2)
    for i in mono.indices {
        let value = mono[i] * scale
        stereo[i * 2] = value
        stereo[i * 2 + 1] = value
    }
    return stereo
}

final class DemoOutput {
    let unit: AudioUnit
    private let buffer: [Float]
    private var index = 0
    private var running = true

    init(device: AudioDeviceID, song: [Float], sampleRate: Double) {
        buffer = song

        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            fail("Couldn't create the demo output.", headline: "Demo failed.")
        }
        var newUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &newUnit) == noErr, let newUnit else {
            fail("Couldn't create the demo output.", headline: "Demo failed.")
        }
        unit = newUnit

        var deviceID = device
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                             &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))

        var format = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                                 mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
                             UInt32(MemoryLayout<AudioStreamBasicDescription>.size))

        var callback = AURenderCallbackStruct(inputProc: demoCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        let initStatus = AudioUnitInitialize(unit)
        if initStatus != noErr { fail("Couldn't start the demo output (error \(initStatus)).", headline: "Demo failed.") }
    }

    deinit { stop() }

    func start() {
        let startStatus = AudioOutputUnitStart(unit)
        if startStatus != noErr { fail("Couldn't start the demo output (error \(startStatus)).", headline: "Demo failed.") }
    }

    func stop() {
        guard running else { return }
        running = false
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    fileprivate func render(into data: UnsafeMutablePointer<AudioBufferList>, frames: UInt32) -> OSStatus {
        let list = UnsafeMutableAudioBufferListPointer(data)
        var written = 0
        while written < Int(frames) {
            if index >= buffer.count / 2 { index = 0 }
            let value = buffer[index * 2]
            index += 1
            for buffer in list {
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                // The client format is interleaved stereo: one buffer, two floats per frame.
                samples[written * 2] = value
                samples[written * 2 + 1] = value
            }
            written += 1
        }
        return noErr
    }
}

let demoCallback: AURenderCallback = { refCon, _, _, _, frames, data in
    guard let data else { return noErr }
    let output = Unmanaged<DemoOutput>.fromOpaque(refCon).takeUnretainedValue()
    return output.render(into: data, frames: frames)
}

// MARK: - Status line

var statusWidth = 0
var statusEnabled = isatty(STDERR_FILENO) == 1

func status(_ text: String) {
    guard statusEnabled else { return }
    let padding = max(0, statusWidth - text.count)
    let line = "\r\u{001B}[2K" + text + String(repeating: " ", count: padding)
    statusWidth = text.count
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

func answer(_ text: String) {
    status("")
    FileHandle.standardError.write(("  " + text + "\n").data(using: .utf8)!)
}

// MARK: - Command line

var args = Array(CommandLine.arguments.dropFirst())

func option(_ flag: String, example: String) -> String? {
    guard let index = args.firstIndex(of: flag) else { return nil }
    guard index + 1 < args.count else { usageError("\(flag) needs a value, like \(flag) \(example)") }
    let value = args[index + 1]
    args.removeSubrange(index...(index + 1))
    return value
}

func flag(_ name: String) -> Bool {
    if let index = args.firstIndex(of: name) { args.remove(at: index); return true }
    return false
}

func usage() -> Never {
    print("""
    trackpad-music — play what BlackHole hears on your trackpad's haptic motor.

    usage
      trackpad-music [options]

    options
      --device <name>    listen to the audio device whose name contains <name>
                         (default: the first BlackHole device)
      --list             list audio devices and trackpads, then exit
      --demo             play a short test song through BlackHole (loops until Ctrl-C)
      --gain <x>         input gain before the haptic mapping (default 1.0, try 0.5–2)
      --voices <n>       melody notes per frame, 1–4 (default 2)
      --rate <hz>        haptic frames per second, 40–140 (default 95)
      --bass <x>         bass emphasis (default 1.2)
      --mid <x>          mid emphasis (default 0.9)
      --high <x>         high emphasis (default 0.55)
      --clarity <x>      tonal strictness, 0–1 (default 0.6; higher = cleaner, drops more noise)
      --external         play through an external Magic Trackpad, not the built-in one
      --quiet            no status line
      --help             this

    how to use it
      1. Install BlackHole (brew install blackhole-2ch) and set your music app's output to it,
         or to a Multi-Output Device that includes it, so you still hear the speakers.
      2. Run trackpad-music.
      3. Put the laptop on a hard table, hands off the glass, ear near the trackpad. Ctrl-C stops.

    The trackpad is a quiet, haptic speaker: it follows the bass, the melody and the transients,
    not the whole mix. Audio is captured locally and never leaves the Mac.
    """)
    exit(0)
}

if flag("--help") || args.contains("-h") { usage() }

let listOnly = flag("--list")
let demo = flag("--demo")
let quiet = flag("--quiet")
let external = flag("--external")
if quiet { statusEnabled = false }

let deviceOption = option("--device", example: "BlackHole")
let gain = Double(option("--gain", example: "1.2") ?? "1.0") ?? 1.0
let voices = Int(option("--voices", example: "2") ?? "2") ?? 2
let rate = Double(option("--rate", example: "95") ?? "95") ?? 95
let bassGain = Double(option("--bass", example: "1.2") ?? "1.2") ?? 1.2
let midGain = Double(option("--mid", example: "0.9") ?? "0.9") ?? 0.9
let highGain = Double(option("--high", example: "0.55") ?? "0.55") ?? 0.55
let clarity = Double(option("--clarity", example: "0.6") ?? "0.6") ?? 0.6

if !args.isEmpty && !listOnly {
    usageError("unknown option: \(args[0])")
}
guard (1...4).contains(voices) else { usageError("--voices must be between 1 and 4.") }
guard (40...140).contains(rate) else { usageError("--rate must be between 40 and 140.") }
guard gain > 0, gain <= 4 else { usageError("--gain must be greater than 0 and at most 4.") }
guard clarity >= 0, clarity <= 1 else { usageError("--clarity must be between 0 and 1.") }

if listOnly {
    print("")
    print("  audio devices")
    for id in audioDevices() {
        let name = deviceName(id)
        let inputs = channelCount(id, scope: kAudioObjectPropertyScopeInput)
        let outputs = channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        let format = streamFormat(id, scope: kAudioObjectPropertyScopeInput)
        let sampleRate = format.map { Int($0.mSampleRate) } ?? 0
        let mark = name.lowercased().contains("blackhole") ? "  ← loopback" : ""
        print(String(format: "    %-30@  in %2d  out %2d  %5d Hz%@", name as NSString, inputs, outputs, sampleRate, mark))
    }
    print("")
    print("  trackpads")
    for pad in trackpads() {
        print("    id \(pad.deviceID)  \(pad.builtIn ? "built-in" : "external")")
    }
    print("")
    print("  default output: \(defaultOutputName())")
    print("")
    exit(0)
}

let captureDevice = findLoopback(preferred: deviceOption) ?? {
    if let deviceOption {
        fail("""
        No audio device matching "\(deviceOption)" with inputs was found.
        Run trackpad-music --list to see the names.
        """, headline: "No such audio device.")
    }
    fail("""
    BlackHole wasn't found.
    Install it once (brew install blackhole-2ch, or existential.audio/blackhole), then:
      System Settings > Sound > Output and pick BlackHole (or a Multi-Output Device with it).
    Run trackpad-music --list to see what's installed.
    """, headline: "No BlackHole loopback.")
}()

let motor = openMotor(preferExternal: external)
let capture = AudioCapture(device: captureDevice)
let analyzer = Analyzer(sampleRate: capture.sampleRate, voices: voices,
                        bassGain: bassGain, midGain: midGain, highGain: highGain,
                        clarity: clarity)

let hop = 1 / rate
let hopMilliseconds = hop * 1000

answer("trackpad-music · \(capture.name) → \(motor.builtIn ? "built-in trackpad" : "Magic Trackpad")")
answer("put your ear near the trackpad. Ctrl-C stops.")

capture.start()

var demoOutput: DemoOutput?
if demo {
    let song = renderDemoSong(sampleRate: capture.sampleRate)
    demoOutput = DemoOutput(device: captureDevice, song: song, sampleRate: capture.sampleRate)
    demoOutput?.start()
    answer("demo: a small song is playing into \(capture.name).")
}

var stop = false
signal(SIGINT) { _ in stop = true }
signal(SIGTERM) { _ in stop = true }

let analysis = Thread {
    var pending: [Float] = []
    pending.reserveCapacity(8192)
    var next = now()
    var lastStatus = 0.0
    var silentSince = now()

    while !stop {
        next += hop
        let remaining = next - now()
        if remaining > 0 {
            waitUntil(next)
        } else if -remaining > 2 * hop {
            next = now() + hop
        }

        capture.drain(into: &pending)
        if pending.count > 16384 { pending.removeFirst(pending.count - 8192) }
        guard pending.count >= analyzer.size else { continue }

        guard let frame = analyzer.analyze(pending, gain: gain) else {
            let t = now()
            if t - silentSince > 2, t - lastStatus > 0.5 {
                lastStatus = t
                status("  silent — waiting for audio on \(capture.name)")
            }
            continue
        }
        silentSince = now()

        motor.play(tones: frame.tones, ms: hopMilliseconds, level: frame.level)

        if now() - lastStatus > 0.12 {
            lastStatus = now()
            let level = Double(frame.level)
            let width = 20
            let filled = max(0, min(width, Int((level * Double(width)).rounded())))
            let graph = String(repeating: "█", count: filled) + String(repeating: "·", count: width - filled)
            let tones = frame.tones.prefix(3).map { tone -> String in
                tone.hz >= 1000 ? String(format: "%.1fk", tone.hz / 1000) : String(format: "%.0f", tone.hz)
            }.joined(separator: " + ")
            status(String(format: "  %@  %3.0f%%  %@ Hz", graph, level * 100, tones))
        }
    }
}
analysis.stackSize = 1 << 20
analysis.start()

while !stop { usleep(50_000) }

capture.stop()
demoOutput?.stop()
motor.shutdown()
status("")
FileHandle.standardError.write("\n  stopped. \(Motor.actuations) haptic frames, \(Motor.failures) rejected.\n".data(using: .utf8)!)
