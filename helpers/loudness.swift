#!/usr/bin/env swift
//
//  loudness.swift — EBU R128 loudness of an audio file (ITU-R BS.1770-4).
//
//  Decodes a time range of a file's audio with AVAssetReader (out of Final Cut Pro's
//  process, like audio-levels) and measures, per the standards:
//    - K-weighting: BS.1770-4's two biquads (high shelf + high pass), coefficients
//      computed for the file's own sample rate (the libebur128 derivation);
//    - momentary loudness (400 ms windows) and short-term loudness (3 s windows), on a
//      100 ms grid;
//    - integrated loudness: 400 ms blocks with 75% overlap, gated at -70 LUFS
//      (absolute) and 10 LU below the absolutely gated mean (relative);
//    - loudness range (LRA, EBU Tech 3342): short-term values gated at -70 LUFS and
//      20 LU below their mean, 95th minus 10th percentile;
//    - true peak (4x oversampling below 96 kHz, 2x below 192 kHz; a 49-tap Hann
//      windowed-sinc polyphase interpolator) and sample peak.
//  Channel weights: 1.0 for each channel, except 5 / 6-channel files read as
//  L R C (LFE) Ls Rs: surrounds 1.41, LFE 0. A mono file is one channel (as ffmpeg's
//  ebur128 reads it by default), so a mono file reads 3 LU below the same signal on
//  both channels of a stereo file.
//
//  On top of the measurement it reports what an editor checks a mix for:
//    - clipping: ranges where the true peak exceeds --clip-dbtp (default -1 dBTP);
//    - level jumps: times where the short-term loudness moves by more than --jump-lu
//      (default 6 LU) within 400 ms (rises are read on the 3 s window ending at the
//      time, drops on the 3 s window starting at it), unless the quieter side is below
//      --jump-floor (default -50 LUFS: the start or end of sound, not a jump);
//    - the integrated loudness against --target (default -14 LUFS);
//    - with --voice and --music (two stems of the same range): the voice-minus-music
//      gap in LU wherever the voice speaks (its 400 ms momentary loudness at or above
//      --speech-lufs, else 15 LU below its integrated loudness), each stem's loudness
//      taken over the voiced 100 ms blocks of the 3 s window centred there; its
//      minimum, median and the ranges where it is below --min-gap (default 10 LU).
//
//  Usage: loudness [<file>] [--voice <file> --music <file>] [--start sec] [--end sec]
//                  [--target -14] [--target-tolerance 1] [--clip-dbtp -1] [--jump-lu 6]
//                  [--jump-floor -50] [--min-gap 10] [--speech-below 15]
//                  [--speech-lufs <lufs>] [--max-points 600]
//  Output: JSON on stdout. Failures exit non-zero with a line starting "Error:" on
//  stderr; anything worth knowing along the way is a "note:" line.
//

import AVFoundation
import Accelerate
import Foundation

// MARK: - Constants and small helpers

let absoluteGateLufs = -70.0
let curveFloorLufs = -70.0       // curve values below the absolute gate are reported as -70
let peakFloorDb = -120.0         // the peak reported for digital silence
let subBlockSeconds = 0.1        // the measurement grid: 100 ms sub-blocks
let momentarySubBlocks = 4       // 400 ms
let shortTermSubBlocks = 30      // 3 s
let jumpSubBlocks = 4            // "within 400 ms"
let maxReportedRanges = 100

func fail(_ message: String, _ code: Int32) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(code)
}

func note(_ message: String) { fputs("note: \(message)\n", stderr) }

/// BS.1770 loudness of a channel-weighted mean square.
func lufs(_ power: Double) -> Double { power > 0 ? -0.691 + 10.0 * log10(power) : -Double.infinity }
func power(forLufs l: Double) -> Double { pow(10.0, (l + 0.691) / 10.0) }
func peakDb(_ linear: Float) -> Double {
    linear > 0 ? max(peakFloorDb, 20.0 * log10(Double(linear))) : peakFloorDb
}
func r2(_ x: Double) -> Double { (x * 100).rounded() / 100 }
func r3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
func num(_ x: Double?) -> Any {
    guard let x = x, x.isFinite else { return NSNull() }
    return r2(x)
}
func floored(_ l: Double) -> Double { l.isFinite ? max(curveFloorLufs, l) : curveFloorLufs }

// MARK: - Arguments

var mixPath: String?
var voicePath: String?
var musicPath: String?
var startTime: Double?
var endTime: Double?
var targetLufs = -14.0
var targetTolerance = 1.0
var clipDbtp = -1.0
var jumpLu = 6.0
var jumpFloorLufs = -50.0
var minGapLu = 10.0
var speechBelowLu = 15.0
var speechLufs: Double?
var maxPoints = 600

let usage = """
Usage: loudness [<file>] [options]

Measures EBU R128 / ITU-R BS.1770-4 loudness of <file>; with --voice and --music, also the
voice-minus-music gap of two stems of the same range. <file> may be left out when both
stems are given.

Options:
  --start <sec> / --end <sec>   The analysed range of the file(s) (default: the whole file)
  --target <lufs>               Integrated-loudness target (default -14, YouTube)
  --target-tolerance <lu>       Off target when further than this from it (default 1)
  --clip-dbtp <db>              True peak above this is a clipping range (default -1)
  --jump-lu <lu>                Short-term change within 400 ms that is a level jump (default 6)
  --jump-floor <lufs>           No jump when the quieter side is below this (default -50)
  --voice <file> --music <file> Stems for the voice/music gap
  --min-gap <lu>                Voice-minus-music gap below this is flagged (default 10)
  --speech-below <lu>           Voice counts as speaking within this many LU of its
                                integrated loudness (default 15)
  --speech-lufs <lufs>          An absolute speech threshold instead
  --max-points <n>              Curve points at most (default 600)
"""

func doubleArg(_ args: [String], _ i: inout Int, _ name: String) -> Double {
    i += 1
    guard i < args.count, let v = Double(args[i]), v.isFinite else { fail("\(name) needs a number", 1) }
    return v
}

func stringArg(_ args: [String], _ i: inout Int, _ name: String) -> String {
    i += 1
    guard i < args.count else { fail("\(name) needs a file path", 1) }
    return args[i]
}

let cliArgs = Array(CommandLine.arguments.dropFirst())
var argIndex = 0
while argIndex < cliArgs.count {
    let arg = cliArgs[argIndex]
    switch arg {
    case "--start": startTime = doubleArg(cliArgs, &argIndex, arg)
    case "--end": endTime = doubleArg(cliArgs, &argIndex, arg)
    case "--target": targetLufs = doubleArg(cliArgs, &argIndex, arg)
    case "--target-tolerance": targetTolerance = abs(doubleArg(cliArgs, &argIndex, arg))
    case "--clip-dbtp": clipDbtp = doubleArg(cliArgs, &argIndex, arg)
    case "--jump-lu": jumpLu = abs(doubleArg(cliArgs, &argIndex, arg))
    case "--jump-floor": jumpFloorLufs = doubleArg(cliArgs, &argIndex, arg)
    case "--min-gap": minGapLu = doubleArg(cliArgs, &argIndex, arg)
    case "--speech-below": speechBelowLu = abs(doubleArg(cliArgs, &argIndex, arg))
    case "--speech-lufs": speechLufs = doubleArg(cliArgs, &argIndex, arg)
    case "--max-points": maxPoints = max(10, Int(doubleArg(cliArgs, &argIndex, arg)))
    case "--voice": voicePath = stringArg(cliArgs, &argIndex, arg)
    case "--music": musicPath = stringArg(cliArgs, &argIndex, arg)
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        if arg.hasPrefix("-") { fail("unknown option \(arg)", 1) }
        if mixPath != nil { fail("only one <file> (use --voice / --music for stems)", 1) }
        mixPath = arg
    }
    argIndex += 1
}

if (voicePath == nil) != (musicPath == nil) { fail("--voice and --music go together", 1) }
if mixPath == nil && voicePath == nil { fail("usage: loudness <file> [--voice <file> --music <file>] [options]", 1) }
if let s = startTime, s < 0 { fail("--start must not be negative", 1) }
if let s = startTime, let e = endTime, e <= s { fail("--end must be after --start", 1) }
for p in [mixPath, voicePath, musicPath].compactMap({ $0 }) where !FileManager.default.fileExists(atPath: p) {
    fail("file not found: \(p)", 1)
}

// MARK: - K-weighting and the true-peak interpolator

/// BS.1770-4's K-weighting for any sample rate: stage 1, a high shelf (+4 dB above
/// about 1.7 kHz, the head's acoustic effect); stage 2, the RLB high pass (about 38 Hz).
/// The analogue prototypes and their bilinear transform follow libebur128; at 48 kHz
/// they give the standard's tabulated coefficients.
struct KWeighting {
    let b1: (Double, Double, Double)
    let a1: (Double, Double)
    let b2: (Double, Double, Double)
    let a2: (Double, Double)

    init(sampleRate fs: Double) {
        var f0 = 1681.974450955533
        let gain = 3.999843853973347
        var q = 0.7071752369554196
        var k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, gain / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1.0 + k / q + k * k
        b1 = ((vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0)
        a1 = (2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0)

        f0 = 38.13547087602444
        q = 0.5003270373238773
        k = tan(Double.pi * f0 / fs)
        a0 = 1.0 + k / q + k * k
        b2 = (1.0, -2.0, 1.0)
        a2 = (2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0)
    }
}

/// Polyphase phases of a Hann-windowed sinc low pass for `factor`x oversampling. Phase f
/// of output n is sum_k phase[f][k] * x[n - k]; phase 0 is the input delayed by
/// (taps - 1) / 2 / factor samples.
func truePeakPhases(factor: Int, taps: Int = 49) -> [[Float]] {
    var h = [Double](repeating: 0, count: taps)
    let half = Double(taps - 1) / 2.0
    for j in 0..<taps {
        let m = Double(j) - half
        let x = Double.pi * m / Double(factor)
        let sinc = m == 0 ? 1.0 : sin(x) / x
        let window = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(j) / Double(taps - 1)))
        h[j] = sinc * window
    }
    let phaseLength = (taps + factor - 1) / factor
    return (0..<factor).map { f in
        (0..<phaseLength).map { k in
            let j = f + k * factor
            return j < taps ? Float(h[j]) : 0
        }
    }
}

// MARK: - The meter

/// Streams a file's audio in 100 ms sub-blocks: per sub-block the channel-weighted mean
/// square of the K-weighted signal, the true peak and the sample peak.
final class Meter {
    let sampleRate: Double
    let channels: Int
    let weights: [Double]
    let subFrames: Int
    let factor: Int
    let phases: [[Float]]
    let phaseLength: Int
    let k: KWeighting
    private var kState: [Double]                       // per channel: x1 x2 y1 y2 (stage 1), y1' y2' (stage 2)
    private var history: UnsafeMutablePointer<Float>   // per channel: the last phaseLength-1 input samples
    private let work: UnsafeMutablePointer<Float>      // history + one sub-block of one channel
    private let convOut: UnsafeMutablePointer<Float>

    var subEnergy = [Double]()     // full sub-blocks only
    var subTruePeak = [Float]()    // every sub-block, the last partial one included
    var subSamplePeak = [Float]()
    var framesTotal = 0

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        subFrames = max(1, Int((sampleRate * subBlockSeconds).rounded()))
        switch channels {
        case 5: weights = [1, 1, 1, 1.41, 1.41]
        case 6: weights = [1, 1, 1, 0, 1.41, 1.41]
        default: weights = [Double](repeating: 1, count: channels)
        }
        factor = sampleRate < 96000 ? 4 : (sampleRate < 192000 ? 2 : 1)
        phases = factor > 1 ? truePeakPhases(factor: factor) : [[1]]
        phaseLength = phases[0].count
        k = KWeighting(sampleRate: sampleRate)
        kState = [Double](repeating: 0, count: channels * 6)
        let h = phaseLength - 1
        history = .allocate(capacity: max(1, h * channels))
        history.initialize(repeating: 0, count: max(1, h * channels))
        work = .allocate(capacity: h + subFrames)
        convOut = .allocate(capacity: subFrames)
    }

    /// One sub-block of `frames` interleaved frames (`frames` < subFrames only for the last).
    func process(_ base: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let h = phaseLength - 1
        var energy = 0.0
        var truePeak: Float = 0
        var samplePeak: Float = 0
        let (b10, b11, b12) = k.b1, (a11, a12) = k.a1
        let (b20, b21, b22) = k.b2, (a21, a22) = k.a2
        for c in 0..<channels {
            let hist = history + c * h
            for i in 0..<h { work[i] = hist[i] }
            let x = work + h
            for i in 0..<frames { x[i] = base[i * channels + c] }

            var peak: Float = 0
            vDSP_maxmgv(x, 1, &peak, vDSP_Length(frames))
            samplePeak = max(samplePeak, peak)

            if weights[c] > 0 {
                let s = c * 6
                var x1 = kState[s], x2 = kState[s + 1], y1 = kState[s + 2], y2 = kState[s + 3]
                var w1 = kState[s + 4], w2 = kState[s + 5]
                var sum = 0.0
                for i in 0..<frames {
                    let xi = Double(x[i])
                    let st1 = b10 * xi + b11 * x1 + b12 * x2 - a11 * y1 - a12 * y2
                    x2 = x1; x1 = xi
                    let st2 = b20 * st1 + b21 * y1 + b22 * y2 - a21 * w1 - a22 * w2
                    y2 = y1; y1 = st1
                    w2 = w1; w1 = st2
                    sum += st2 * st2
                }
                kState[s] = x1; kState[s + 1] = x2; kState[s + 2] = y1; kState[s + 3] = y2
                kState[s + 4] = w1; kState[s + 5] = w2
                energy += weights[c] * sum / Double(frames)
            }

            var tp = peak
            if factor > 1 {
                for f in 0..<factor {
                    phases[f].withUnsafeBufferPointer { fp in
                        // Convolution: the filter pointer at its last tap, walked backwards.
                        vDSP_conv(work, 1, fp.baseAddress! + (phaseLength - 1), -1,
                                  convOut, 1, vDSP_Length(frames), vDSP_Length(phaseLength))
                    }
                    var m: Float = 0
                    vDSP_maxmgv(convOut, 1, &m, vDSP_Length(frames))
                    tp = max(tp, m)
                }
            }
            truePeak = max(truePeak, tp)
            // The last h input samples (with a short last block, partly the old history).
            for i in 0..<h { hist[i] = work[frames + i] }
        }
        if frames == subFrames { subEnergy.append(energy) }
        subTruePeak.append(truePeak)
        subSamplePeak.append(samplePeak)
        framesTotal += frames
    }
}

// MARK: - Decoding

func nativeFormat(of track: AVAssetTrack) -> (rate: Double, channels: Int) {
    var rate: Double = 0
    var channels = 0
    if let fd = track.formatDescriptions.first,
       CFGetTypeID(fd as CFTypeRef) == CMFormatDescriptionGetTypeID() {
        let desc = unsafeBitCast(fd as AnyObject, to: CMFormatDescription.self)
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            if asbd.mSampleRate > 0 { rate = asbd.mSampleRate }
            if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
        }
    }
    return (rate, channels)
}

struct Measured {
    let path: String
    let meter: Meter
    let audioTracks: Int
    let fileDuration: Double
    let rangeStart: Double
}

/// Decode `path` (all its audio, one track at its own channel count or several mixed by
/// AVFoundation) over the analysed range and run it through a meter.
func measure(_ path: String) -> Measured {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let semaphore = DispatchSemaphore(value: 0)
    var tracks: [AVAssetTrack] = []
    asset.loadTracks(withMediaType: .audio) { loaded, _ in
        tracks = loaded ?? []
        semaphore.signal()
    }
    semaphore.wait()
    guard !tracks.isEmpty else { fail("no audio track found in \(path)", 2) }

    let fileDuration = CMTimeGetSeconds(asset.duration)
    let rangeStart = max(0, startTime ?? 0)
    var rangeEnd = endTime ?? fileDuration
    if fileDuration.isFinite && fileDuration > 0 { rangeEnd = min(rangeEnd, fileDuration) }
    guard rangeEnd > rangeStart else {
        fail("empty range \(rangeStart)..\(rangeEnd) in \(path) (file duration \(r3(fileDuration)) s)", 3)
    }

    let format = nativeFormat(of: tracks[0])
    let rate = format.rate > 0 ? format.rate : 48000
    let reader: AVAssetReader
    do { reader = try AVAssetReader(asset: asset) } catch { fail("cannot read \(path): \(error.localizedDescription)", 4) }
    let timescale = Int32(max(1000, min(rate, 192_000)))
    reader.timeRange = CMTimeRange(start: CMTimeMakeWithSeconds(rangeStart, preferredTimescale: timescale),
                                   end: CMTimeMakeWithSeconds(rangeEnd, preferredTimescale: timescale))
    var settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: rate,
    ]
    let output: AVAssetReaderOutput
    if tracks.count > 1 {
        let channels = min(2, max(1, format.channels))
        settings[AVNumberOfChannelsKey] = channels
        note("\(path): \(tracks.count) audio tracks, mixed to \(channels) channel(s) by AVFoundation")
        output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
    } else {
        output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: settings)
    }
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { fail("cannot decode the audio of \(path)", 4) }
    reader.add(output)
    guard reader.startReading() else {
        fail("reader did not start for \(path): \(reader.error?.localizedDescription ?? "unknown")", 4)
    }

    var meter: Meter?
    var carry = [Float]()
    while let sampleBuffer = output.copyNextSampleBuffer() {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
        if meter == nil {
            var channels = max(1, format.channels)
            if let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
               asbd.mChannelsPerFrame > 0 {
                channels = Int(asbd.mChannelsPerFrame)
            }
            meter = Meter(sampleRate: rate, channels: channels)
        }
        let m = meter!
        let length = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = length / MemoryLayout<Float>.size
        guard floatCount > 0 else { continue }
        let start = carry.count
        carry.append(contentsOf: repeatElement(0, count: floatCount))
        let status = carry.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: floatCount * MemoryLayout<Float>.size,
                                       destination: raw.baseAddress! + start * MemoryLayout<Float>.size)
        }
        guard status == kCMBlockBufferNoErr else {
            carry.removeLast(floatCount)
            continue
        }
        let blockSamples = m.subFrames * m.channels
        var consumed = 0
        carry.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            while buf.count - consumed >= blockSamples {
                m.process(base + consumed, frames: m.subFrames)
                consumed += blockSamples
            }
        }
        if consumed > 0 { carry.removeFirst(consumed) }
    }
    if reader.status == .failed {
        fail("decoding \(path) failed: \(reader.error?.localizedDescription ?? "unknown")", 4)
    }
    guard let m = meter else { fail("no audio decoded from \(path) in \(rangeStart)..\(rangeEnd) s", 4) }
    let remaining = carry.count / m.channels
    if remaining > 0 {
        carry.withUnsafeBufferPointer { buf in m.process(buf.baseAddress!, frames: remaining) }
    }
    return Measured(path: path, meter: m, audioTracks: tracks.count,
                    fileDuration: fileDuration, rangeStart: rangeStart)
}

// MARK: - Analysis

/// Windowed loudness over the sub-block energies, by prefix sums.
struct Series {
    let energy: [Double]
    let prefix: [Double]
    var count: Int { energy.count }

    init(_ energy: [Double]) {
        self.energy = energy
        var p = [Double](repeating: 0, count: energy.count + 1)
        for (i, e) in energy.enumerated() { p[i + 1] = p[i] + e }
        prefix = p
    }

    /// Mean power of sub-blocks [a, b) clipped to the series; nil when fewer than `minimum`.
    func power(_ a: Int, _ b: Int, minimum: Int = 1) -> Double? {
        let lo = max(0, a), hi = min(count, b)
        guard hi - lo >= max(1, minimum) else { return nil }
        return max(0, prefix[hi] - prefix[lo]) / Double(hi - lo)
    }

    func loudness(_ a: Int, _ b: Int, minimum: Int = 1) -> Double? {
        power(a, b, minimum: minimum).map(lufs)
    }

    /// The short-term loudness centred on grid point j (the boundary before sub-block j):
    /// sub-blocks [j-15, j+15), truncated at the ends of the range.
    func centredShortTerm(_ j: Int) -> Double {
        loudness(j - shortTermSubBlocks / 2, j + shortTermSubBlocks / 2) ?? -Double.infinity
    }

    func centredMomentary(_ j: Int) -> Double {
        loudness(j - momentarySubBlocks / 2, j + momentarySubBlocks / 2) ?? -Double.infinity
    }
}

/// Gated mean power: blocks above the absolute gate, then above (their loudness - offset).
func gatedPower(_ blocks: [Double], relativeOffset: Double) -> (power: Double, relativeGate: Double)? {
    let absPower = power(forLufs: absoluteGateLufs)
    let aboveAbs = blocks.filter { $0 > absPower }
    guard !aboveAbs.isEmpty else { return nil }
    let relGate = lufs(aboveAbs.reduce(0, +) / Double(aboveAbs.count)) - relativeOffset
    let relPower = power(forLufs: relGate)
    let gated = aboveAbs.filter { $0 > relPower }
    guard !gated.isEmpty else { return nil }
    return (gated.reduce(0, +) / Double(gated.count), relGate)
}

struct Range { var start: Int; var end: Int }   // grid indices, inclusive

/// Consecutive true indices (holes up to `bridge` long joined) as inclusive ranges.
func runs(_ flags: [Bool], bridge: Int = 0) -> [Range] {
    var out = [Range]()
    for (i, f) in flags.enumerated() where f {
        if var last = out.last, i - last.end <= bridge + 1 {
            last.end = i
            out[out.count - 1] = last
        } else {
            out.append(Range(start: i, end: i))
        }
    }
    return out
}

func downsample(count: Int, maxPoints: Int) -> (step: Int, buckets: [(Int, Int)]) {
    let step = max(1, Int((Double(count) / Double(maxPoints)).rounded(.up)))
    var buckets = [(Int, Int)]()
    var a = 0
    while a < count {
        buckets.append((a, min(count, a + step)))
        a += step
    }
    return (step, buckets)
}

func analyse(_ measured: Measured) -> [String: Any] {
    let m = measured.meter
    let series = Series(m.subEnergy)
    let n = series.count
    let t0 = measured.rangeStart
    let grid = { (j: Int) -> Double in t0 + Double(j) * Double(m.subFrames) / m.sampleRate }

    // Momentary blocks (400 ms, every 100 ms): the gating blocks.
    var momentary = [Double]()
    if n >= momentarySubBlocks {
        for j in momentarySubBlocks...n { momentary.append(series.power(j - momentarySubBlocks, j)!) }
    }
    let integrated = gatedPower(momentary, relativeOffset: 10)
    var momentaryMax: (Double, Int)? = nil
    for (i, p) in momentary.enumerated() where momentaryMax == nil || p > momentaryMax!.0 { momentaryMax = (p, i) }

    // Short-term (3 s, every 100 ms) and LRA.
    var shortTerm = [Double]()
    if n >= shortTermSubBlocks {
        for j in shortTermSubBlocks...n { shortTerm.append(series.power(j - shortTermSubBlocks, j)!) }
    }
    var shortTermMax: (Double, Int)? = nil
    for (i, p) in shortTerm.enumerated() where shortTermMax == nil || p > shortTermMax!.0 { shortTermMax = (p, i) }
    var lra: Double? = nil, lraLow: Double? = nil, lraHigh: Double? = nil
    if let gate = gatedPower(shortTerm, relativeOffset: 20) {
        let relPower = power(forLufs: gate.relativeGate)
        let absPower = power(forLufs: absoluteGateLufs)
        let values = shortTerm.filter { $0 > absPower && $0 > relPower }.map(lufs).sorted()
        if !values.isEmpty {
            let lo = values[Int(Double(values.count - 1) * 0.10 + 0.5)]
            let hi = values[Int(Double(values.count - 1) * 0.95 + 0.5)]
            lra = hi - lo; lraLow = lo; lraHigh = hi
        }
    }

    // Peaks.
    var truePeak: Float = 0, truePeakIndex = 0, samplePeak: Float = 0
    for (i, p) in m.subTruePeak.enumerated() where p > truePeak { truePeak = p; truePeakIndex = i }
    for p in m.subSamplePeak { samplePeak = max(samplePeak, p) }

    // Clipping ranges (true peak above the threshold, per sub-block).
    let clipFlags = m.subTruePeak.map { peakDb($0) > clipDbtp }
    let clipRuns = runs(clipFlags, bridge: 1)
    let clipRanges: [[String: Any]] = clipRuns.prefix(maxReportedRanges).map { r in
        let maxPeak = m.subTruePeak[r.start...r.end].max() ?? 0
        return ["start": r3(grid(r.start)), "end": r3(min(grid(r.end + 1), t0 + Double(m.framesTotal) / m.sampleRate)),
                "maxDbtp": r2(peakDb(maxPeak))]
    }

    // Level jumps: rises on the trailing 3 s window, drops on the leading one. The score is
    // the change of that window within 400 ms; a run of flagged grid points is one jump,
    // placed where the score peaks (where the new level starts).
    var rises = [Bool](repeating: false, count: n + 1)
    var drops = [Bool](repeating: false, count: n + 1)
    var score = [Double](repeating: 0, count: n + 1)
    var before = [Double](repeating: 0, count: n + 1)
    var after = [Double](repeating: 0, count: n + 1)
    let minWindow = 10   // at least 1 s on each side
    if n >= 2 * minWindow {
        for j in 0...n {
            guard let b = series.loudness(j - shortTermSubBlocks, j, minimum: minWindow),
                  let a = series.loudness(j, j + shortTermSubBlocks, minimum: minWindow),
                  b.isFinite, a.isFinite else { continue }
            before[j] = b; after[j] = a
            guard abs(a - b) >= jumpLu, min(a, b) >= jumpFloorLufs else { continue }
            if a > b, let later = series.loudness(j + jumpSubBlocks - shortTermSubBlocks, j + jumpSubBlocks, minimum: minWindow),
               later - b > jumpLu {
                rises[j] = true; score[j] = later - b
            }
            if a < b, let earlier = series.loudness(j - jumpSubBlocks, j - jumpSubBlocks + shortTermSubBlocks, minimum: minWindow),
               earlier - a > jumpLu {
                drops[j] = true; score[j] = earlier - a
            }
        }
    }
    var jumpIndices = [Int]()
    for flags in [rises, drops] {
        for r in runs(flags, bridge: 5) {
            var best = r.start
            for j in r.start...r.end where flags[j] && score[j] > score[best] { best = j }
            jumpIndices.append(best)
        }
    }
    jumpIndices.sort()
    let jumpEvents: [[String: Any]] = jumpIndices.prefix(maxReportedRanges).map { j in
        ["time": r3(grid(j)), "beforeLufs": r2(before[j]), "afterLufs": r2(after[j]),
         "changeLu": r2(after[j] - before[j])]
    }

    // The curve: centred short-term on the 100 ms grid, bucketed to at most maxPoints.
    let points = n + 1
    let (stepCount, buckets) = downsample(count: points, maxPoints: maxPoints)
    var times = [Double](), stValues = [Double](), mMax = [Double]()
    for (a, b) in buckets {
        let mid = (a + b - 1) / 2
        times.append(r3(grid(mid)))
        var p = 0.0
        var mm = -Double.infinity
        for j in a..<b {
            p += series.power(j - shortTermSubBlocks / 2, j + shortTermSubBlocks / 2) ?? 0
            mm = max(mm, series.centredMomentary(j))
        }
        stValues.append(r2(floored(lufs(p / Double(b - a)))))
        mMax.append(r2(floored(mm)))
    }

    let integratedLufs = integrated.map { lufs($0.power) }
    var target: [String: Any] = ["targetLufs": r2(targetLufs), "toleranceLu": r2(targetTolerance)]
    if let i = integratedLufs {
        target["deltaLu"] = r2(i - targetLufs)
        target["offTarget"] = abs(i - targetLufs) > targetTolerance
    } else {
        target["deltaLu"] = NSNull()
        target["offTarget"] = NSNull()
    }

    let analysedSeconds = Double(m.framesTotal) / m.sampleRate
    return [
        "filePath": measured.path,
        "sampleRate": m.sampleRate,
        "channels": m.channels,
        "channelWeights": m.weights,
        "audioTracks": measured.audioTracks,
        "fileDuration": measured.fileDuration.isFinite ? r3(measured.fileDuration) : NSNull(),
        "analysisStart": r3(t0),
        "analysisEnd": r3(t0 + analysedSeconds),
        "analysedSeconds": r3(analysedSeconds),
        "integratedLufs": num(integratedLufs),
        "relativeGateLufs": num(integrated?.relativeGate),
        "loudnessRangeLu": num(lra),
        "loudnessRangeLowLufs": num(lraLow),
        "loudnessRangeHighLufs": num(lraHigh),
        "momentaryMaxLufs": num(momentaryMax.map { lufs($0.0) }),
        "momentaryMaxAt": momentaryMax.map { r3(grid($0.1 + momentarySubBlocks / 2)) } as Any? ?? NSNull(),
        "shortTermMaxLufs": num(shortTermMax.map { lufs($0.0) }),
        "shortTermMaxAt": shortTermMax.map { r3(grid($0.1 + shortTermSubBlocks / 2)) } as Any? ?? NSNull(),
        "truePeakDbtp": r2(peakDb(truePeak)),
        "truePeakAt": r3(grid(truePeakIndex)),
        "truePeakOversampling": m.factor,
        "samplePeakDbfs": r2(peakDb(samplePeak)),
        "target": target,
        "clipping": ["thresholdDbtp": r2(clipDbtp), "count": clipRuns.count,
                     "truncated": clipRuns.count > maxReportedRanges, "ranges": clipRanges],
        "levelJumps": ["thresholdLu": r2(jumpLu), "count": jumpIndices.count,
                       "truncated": jumpIndices.count > maxReportedRanges, "withinSeconds": Double(jumpSubBlocks) * subBlockSeconds,
                       "floorLufs": r2(jumpFloorLufs), "events": jumpEvents],
        "curve": ["gridSeconds": subBlockSeconds, "pointSeconds": r3(Double(stepCount) * subBlockSeconds),
                  "floorLufs": curveFloorLufs, "times": times,
                  "shortTermLufs": stValues, "momentaryMaxLufs": mMax],
        "_series": series,   // removed before output
    ]
}

/// The voice-minus-music gap of two stems on their common 100 ms grid. The voice speaks at
/// a grid point when its momentary loudness (400 ms centred there) reaches the speech
/// threshold. The gap at a speaking point compares the two stems over the 100 ms blocks
/// of the 3 s window centred there whose voice reaches the threshold: pauses in the speech (and the silence
/// before and after it) count for neither stem, so music swelling in a pause is not
/// flagged and the voice does not read low at the edges of a sentence.
func gap(voice: [String: Any], music: [String: Any], voiceStart: Double) -> [String: Any] {
    let vs = voice["_series"] as! Series
    let ms = music["_series"] as! Series
    let points = min(vs.count, ms.count)   // one point per 100 ms sub-block
    let voiceIntegrated = voice["integratedLufs"] as? Double
    let threshold: Double?
    if let s = speechLufs { threshold = s } else if let vi = voiceIntegrated {
        threshold = max(absoluteGateLufs, vi - speechBelowLu)
    } else { threshold = nil }

    // speaking: the point is in speech (400 ms around it); voiced: the 100 ms block itself
    // carries voice above the threshold (the blocks the two stems are compared over).
    var speaking = [Bool](repeating: false, count: points)
    var voiced = [Bool](repeating: false, count: points)
    if let th = threshold {
        let floorPower = power(forLufs: max(th, absoluteGateLufs))
        for j in 0..<points {
            voiced[j] = vs.energy[j] >= floorPower
            if let p = vs.power(j - momentarySubBlocks / 2, j + momentarySubBlocks / 2) {
                speaking[j] = p >= floorPower
            }
        }
    }
    // Prefix sums of each stem's energy over the voiced sub-blocks, and of their count.
    var pv = [Double](repeating: 0, count: points + 1)
    var pm = [Double](repeating: 0, count: points + 1)
    var pc = [Int](repeating: 0, count: points + 1)
    for j in 0..<points {
        pv[j + 1] = pv[j] + (voiced[j] ? vs.energy[j] : 0)
        pm[j + 1] = pm[j] + (voiced[j] ? ms.energy[j] : 0)
        pc[j + 1] = pc[j] + (voiced[j] ? 1 : 0)
    }
    var active = [Bool](repeating: false, count: points)
    var gaps = [Double](repeating: .infinity, count: points)
    var vL = [Double](repeating: 0, count: points), mL = [Double](repeating: 0, count: points)
    for j in 0..<points where speaking[j] {
        let lo = max(0, j - shortTermSubBlocks / 2), hi = min(points, j + shortTermSubBlocks / 2)
        let count = pc[hi] - pc[lo]
        guard count > 0 else { continue }
        let v = floored(lufs(max(0, pv[hi] - pv[lo]) / Double(count)))
        let mu = floored(lufs(max(0, pm[hi] - pm[lo]) / Double(count)))
        vL[j] = v; mL[j] = mu
        active[j] = true
        gaps[j] = v - mu
    }
    let grid = { (j: Int) -> Double in voiceStart + Double(j) * subBlockSeconds }
    let activeGaps = (0..<points).filter { active[$0] }.map { gaps[$0] }
    var minIndex: Int? = nil
    for j in 0..<points where active[j] && (minIndex == nil || gaps[j] < gaps[minIndex!]) { minIndex = j }
    let sorted = activeGaps.sorted()
    let median: Double? = sorted.isEmpty ? nil : sorted[sorted.count / 2]
    let low = (0..<points).map { active[$0] && gaps[$0] < minGapLu }
    let lowRuns = runs(low, bridge: 3)
    let ranges: [[String: Any]] = lowRuns.prefix(maxReportedRanges).map { r in
        var worst = r.start
        for j in r.start...r.end where active[j] && gaps[j] < gaps[worst] { worst = j }
        return ["start": r3(max(voiceStart, grid(r.start) - subBlockSeconds / 2)),
                "end": r3(grid(r.end) + subBlockSeconds / 2),
                "minGapLu": r2(gaps[worst]), "at": r3(grid(worst)),
                "voiceLufs": r2(vL[worst]), "musicLufs": r2(mL[worst])]
    }
    let (stepCount, buckets) = downsample(count: points, maxPoints: maxPoints)
    var times = [Double](), curve = [Any]()
    for (a, b) in buckets {
        times.append(r3(grid((a + b - 1) / 2)))
        let g = (a..<b).filter { active[$0] }.map { gaps[$0] }.min()
        curve.append(g.map { r2($0) } as Any? ?? NSNull())
    }
    return [
        "speechThresholdLufs": num(threshold),
        "speechThresholdFrom": speechLufs != nil ? "--speech-lufs" : "voice integrated - \(r2(speechBelowLu)) LU",
        "speechMeasure": "voice momentary loudness (400 ms) at or above the threshold; gap over the 100 ms blocks of the 3 s window whose voice is at or above it",
        "minGapThresholdLu": r2(minGapLu),
        "voiceActiveSeconds": r3(Double(activeGaps.count) * subBlockSeconds),
        "lowGapSeconds": r3(Double(low.filter { $0 }.count) * subBlockSeconds),
        "minGapLu": num(minIndex.map { gaps[$0] }),
        "minGapAt": minIndex.map { r3(grid($0)) } as Any? ?? NSNull(),
        "medianGapLu": num(median),
        "lowGapCount": lowRuns.count,
        "truncated": lowRuns.count > maxReportedRanges,
        "lowGapRanges": ranges,
        "curve": ["pointSeconds": r3(Double(stepCount) * subBlockSeconds), "times": times, "gapLu": curve],
    ]
}

// MARK: - Main

var out: [String: Any] = [
    "standard": "ITU-R BS.1770-4 / EBU R128 (EBU Tech 3341, 3342)",
    "settings": [
        "targetLufs": targetLufs, "targetToleranceLu": targetTolerance, "clipDbtp": clipDbtp,
        "jumpLu": jumpLu, "jumpFloorLufs": jumpFloorLufs, "minGapLu": minGapLu,
        "speechBelowLu": speechBelowLu, "speechLufs": speechLufs as Any? ?? NSNull(),
        "maxPoints": maxPoints, "start": startTime as Any? ?? NSNull(), "end": endTime as Any? ?? NSNull(),
    ] as [String: Any],
]
if let p = mixPath { out["mix"] = analyse(measure(p)) }
if let v = voicePath, let mu = musicPath {
    let voiceMeasured = measure(v)
    let voice = analyse(voiceMeasured)
    let music = analyse(measure(mu))
    if abs((voice["analysedSeconds"] as! Double) - (music["analysedSeconds"] as! Double)) > 0.5 {
        note("the stems differ in length (\(voice["analysedSeconds"]!) s and \(music["analysedSeconds"]!) s); compared over the shorter")
    }
    out["gap"] = gap(voice: voice, music: music, voiceStart: voiceMeasured.rangeStart)
    out["voice"] = voice
    out["music"] = music
}
for key in ["mix", "voice", "music"] {
    if var d = out[key] as? [String: Any] {
        d.removeValue(forKey: "_series")
        out[key] = d
    }
}

do {
    let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
} catch {
    fail("encoding JSON: \(error)", 1)
}
