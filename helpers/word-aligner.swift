#!/usr/bin/env swift
//
//  word-aligner.swift — Moves transcribed word edges onto the speech in the audio.
//
//  A speech engine's word times are estimates: Whisper's come from cross-attention after
//  the fact and are often 0.1–0.3 s off, Parakeet's TDT frames are 80 ms wide and its
//  words swallow the pause after them. A cut made on those times clips the end of the word
//  before it or the start of the word after it. This helper refines each word's start and
//  end from the audio itself, with no speech model: the words (their order and rough
//  times) come from the engine, the edges come from where the sound is.
//
//  Method (model-free):
//   1. Decode the file's audio (all audio tracks mixed, AVFoundation) to 16 kHz mono,
//      only the part the words span plus a second either side, and high-pass it at 80 Hz
//      so rumble and room tone do not read as speech.
//   2. Frames of 25 ms every 10 ms. Per frame: short-time energy (dB) and spectral flux
//      (512-point FFT of a Hann window, log magnitude; the sum of the rises from the frame
//      before is the onset strength, the sum of the falls the offset strength).
//   3. An adaptive noise floor: the 10th percentile of the frame energies within ±4 s
//      (never above the 25th percentile of the whole range, so a stretch of continuous
//      talking does not raise it), and a speech level, the 95th percentile within ±4 s
//      (at least 20 dB above the floor). Two thresholds between them give hysteresis: a
//      frame is voiced when its energy is above the high threshold (floor + 45% of the
//      floor-to-speech span), and the voiced run is extended either way while the energy
//      stays above the low threshold (floor + max(6 dB, 20%)). That catches the quiet
//      start of a word ("s", "f", "h") without calling breath noise speech.
//   4. Every word's start and end may move up to 0.35 s earlier than its estimate, and
//      later by up to the estimate's own length (at least 0.35 s): Whisper starts a word
//      where the one before it ended, folding the pause into it, and ends it early rather
//      than late (on real speech its starts ran up to 0.75 s early). Words keep their
//      order and never cross: word i ends at or before word i+1 starts.
//      Within those windows one dynamic programme segments the frames into
//      gap, word 1, gap, word 2, …, word N, gap, minimising
//        1.0 for every voiced frame left in a gap (speech that belongs to no word)
//      + 0.3 for every unvoiced frame inside a word (a stop closure costs a little), 1.5 for
//            every frame of a pause of 0.25 s or more (a word never holds a pause, so one
//            whose estimate spans a restart and the pause after it takes its own voice)
//      − 0.5 × onset strength at each start, − 0.5 × offset strength at each end
//      + 0.5 × the energy at a boundary where one word runs straight into the next (no
//            pause: the boundary goes to the quietest point between them)
//      + 0.5 × (shift / scale)² for every edge, the scale 0.35 s earlier and the estimate's
//            length (at least 0.35 s) later (a gentle pull towards the estimate, so ties
//            keep the engine's time)
//      + 0.5 × (ln(length / expected) / 0.6)² for every word, the expected length being its
//            letters at the speaker's rate (the estimates' total length over their total
//            letters), at least 120 ms: a short word next to a long one with no pause
//            between them does not take the long one's place.
//      Edges in a pause between words land exactly where the energy crosses the
//      threshold; edges in connected speech land in the energy dip nearest the estimate.
//   5. A 20 ms guard outside the voiced region on both sides (split evenly when two words
//      are closer than that), so a cut at the edge never clips a consonant's onset or a
//      word's decay.
//   6. "Speech without words": voiced runs (holes under 100 ms filled) that no refined word
//      covers, longer than --min-unworded (0.25 s). Whisper sometimes tidies a restart
//      ("you can… as soon as you put a filament in") into one clean sentence and leaves
//      the dropped words' audio with no text; these spans are where to look.
//
//  SpliceKit runs it after a transcription (open_transcript(alignment="refine"), the
//  default), once per media file, in file time. It runs as its own process: decoding
//  audio with AVFoundation inside Final Cut Pro deadlocks.
//
//  Usage:
//    word-aligner <audio-file> --words <words.json | -> [--max-shift 0.35] [--guard 0.02]
//                 [--min-unworded 0.25]
//  Input:  a JSON array of words, or {"words": [...]}. Each word has "start"/"end" (or
//          "startTime"/"endTime") in seconds from the start of the file; other keys
//          ("word", "text", ...) are passed through.
//  Output (stdout, JSON):
//    {"words": [{...the input keys..., "index", "start", "end", "onset", "offset",
//                "originalStart", "originalEnd", "adjustedStart", "adjustedEnd",
//                "adjusted"}],
//     "speechWithoutWords": [{"start", "end", "duration"}],
//     "analysis": {"start", "end", "frames", "noiseFloorDb", "speechLevelDb", ...}}
//    start/end are the refined edges with the guard; onset/offset without it; adjusted is
//    the larger of the two edge moves in seconds (adjustedStart/adjustedEnd signed).
//  Exit status: 0 on success, 1 on bad input, 2 when the audio cannot be read.
//

import AVFoundation
import Accelerate
import Foundation

// MARK: - Arguments

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write("ERROR:\(message)\n".data(using: .utf8)!)
    exit(code)
}

func argValue(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func argDouble(_ name: String, _ fallback: Double) -> Double {
    guard let raw = argValue(name), let value = Double(raw), value.isFinite else { return fallback }
    return value
}

let arguments = CommandLine.arguments
guard arguments.count >= 2, !arguments[1].hasPrefix("--") else {
    fail("usage: word-aligner <audio-file> --words <words.json | -> [--max-shift 0.35] [--guard 0.02] [--min-unworded 0.25]", code: 1)
}
let audioPath = arguments[1]
let maxShift = max(0.0, min(2.0, argDouble("--max-shift", 0.35)))
let guardSeconds = max(0.0, min(0.2, argDouble("--guard", 0.02)))
let minUnworded = max(0.05, argDouble("--min-unworded", 0.25))

guard let wordsArg = argValue("--words") else { fail("--words <file | -> is required", code: 1) }
let wordsData: Data
if wordsArg == "-" {
    wordsData = FileHandle.standardInput.readDataToEndOfFile()
} else {
    guard let d = FileManager.default.contents(atPath: wordsArg) else { fail("cannot read \(wordsArg)", code: 1) }
    wordsData = d
}
guard let parsed = try? JSONSerialization.jsonObject(with: wordsData) else { fail("--words is not JSON", code: 1) }
var inputWords: [[String: Any]]
if let list = parsed as? [[String: Any]] {
    inputWords = list
} else if let object = parsed as? [String: Any], let list = object["words"] as? [[String: Any]] {
    inputWords = list
} else {
    fail("--words must be a JSON array of words or {\"words\": [...]}", code: 1)
}

func number(_ value: Any?) -> Double? {
    if let n = value as? NSNumber { return n.doubleValue }
    if let s = value as? String { return Double(s) }
    return nil
}

struct Word {
    var start: Double
    var end: Double
}
var approx: [Word] = []
for entry in inputWords {
    let s = number(entry["start"]) ?? number(entry["startTime"]) ?? .nan
    let e = number(entry["end"]) ?? number(entry["endTime"]) ?? .nan
    approx.append(Word(start: s, end: e))
}

func emit(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        fail("could not encode the result", code: 1)
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

// Nothing to align: hand the words back unchanged.
let validTimes = approx.filter { $0.start.isFinite && $0.end.isFinite }
if validTimes.isEmpty {
    var out: [[String: Any]] = []
    for (i, entry) in inputWords.enumerated() {
        var w = entry
        w["index"] = i
        w["adjusted"] = 0
        out.append(w)
    }
    emit(["words": out, "speechWithoutWords": [] as [Any], "analysis": ["frames": 0]])
    exit(0)
}

// MARK: - Decode (16 kHz mono, only the span the words cover)

let sampleRate = 16_000.0
let hop = 160              // 10 ms
let frameLength = 400      // 25 ms
let fftSize = 512
let hopSeconds = Double(hop) / sampleRate

let firstStart = validTimes.map { min($0.start, $0.end) }.min()!
let lastEnd = validTimes.map { max($0.start, $0.end) }.max()!
let wantStart = max(0.0, firstStart - 1.0)
let wantEnd = lastEnd + 1.0

let asset = AVURLAsset(url: URL(fileURLWithPath: audioPath))
var audioTracks: [AVAssetTrack] = []
let trackSemaphore = DispatchSemaphore(value: 0)
asset.loadTracks(withMediaType: .audio) { tracks, _ in
    audioTracks = tracks ?? []
    trackSemaphore.signal()
}
trackSemaphore.wait()
guard !audioTracks.isEmpty else { fail("no audio track in \(audioPath)", code: 2) }

let reader: AVAssetReader
do { reader = try AVAssetReader(asset: asset) } catch { fail("cannot read \(audioPath): \(error.localizedDescription)", code: 2) }
reader.timeRange = CMTimeRange(start: CMTime(seconds: wantStart, preferredTimescale: 48_000),
                               end: CMTime(seconds: wantEnd, preferredTimescale: 48_000))
let pcmSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVLinearPCMBitDepthKey: 32,
    AVLinearPCMIsFloatKey: true,
    AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false,
    AVSampleRateKey: sampleRate,
    AVNumberOfChannelsKey: 1,
]
let output: AVAssetReaderOutput
if audioTracks.count > 1 {
    let mix = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcmSettings)
    output = mix
} else {
    let track = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: pcmSettings)
    output = track
}
guard reader.canAdd(output) else { fail("cannot decode the audio of \(audioPath)", code: 2) }
reader.add(output)
guard reader.startReading() else {
    fail("cannot decode \(audioPath): \(reader.error?.localizedDescription ?? "unknown error")", code: 2)
}

var samples: [Float] = []
samples.reserveCapacity(Int((wantEnd - wantStart) * sampleRate) + 16_000)
var originSeconds = wantStart
var sawFirstBuffer = false
while let buffer = output.copyNextSampleBuffer() {
    if !sawFirstBuffer {
        sawFirstBuffer = true
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        if pts.isValid && pts.isNumeric { originSeconds = CMTimeGetSeconds(pts) }
    }
    guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
    let length = CMBlockBufferGetDataLength(block)
    let count = length / MemoryLayout<Float>.size
    guard count > 0 else { continue }
    var chunk = [Float](repeating: 0, count: count)
    let status = chunk.withUnsafeMutableBytes { raw -> OSStatus in
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                   destination: raw.baseAddress!)
    }
    if status == kCMBlockBufferNoErr { samples.append(contentsOf: chunk) }
}
if reader.status == .failed {
    fail("decoding \(audioPath) failed: \(reader.error?.localizedDescription ?? "unknown error")", code: 2)
}

// 80 Hz high-pass (2nd-order Butterworth biquad, Direct Form I).
do {
    let w0 = 2.0 * Double.pi * 80.0 / sampleRate
    let alpha = sin(w0) / (2.0 * 0.7071)
    let c = cos(w0)
    let a0 = 1.0 + alpha
    let b0 = Float(((1.0 + c) / 2.0) / a0), b1 = Float(-(1.0 + c) / a0), b2 = b0
    let a1 = Float((-2.0 * c) / a0), a2 = Float((1.0 - alpha) / a0)
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    for i in 0..<samples.count {
        let x0 = samples[i]
        let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        samples[i] = y0
        x2 = x1; x1 = x0; y2 = y1; y1 = y0
    }
}

// MARK: - Frame features: energy (dB), onset and offset strength (spectral flux)

let frameCount = samples.count / hop
if frameCount < 3 {
    fail("the audio of \(audioPath) between \(wantStart) and \(wantEnd) s is too short to analyse", code: 2)
}
// Frame k covers [k*hop, (k+1)*hop) samples; its analysis window is centred there.
func timeOfBoundary(_ b: Int) -> Double { originSeconds + Double(b) * hopSeconds }
func boundaryOfTime(_ t: Double) -> Int { Int(((t - originSeconds) / hopSeconds).rounded()) }

var energyDb = [Double](repeating: -100, count: frameCount)
var onsetRaw = [Double](repeating: 0, count: frameCount)
var offsetRaw = [Double](repeating: 0, count: frameCount)
do {
    let log2n = vDSP_Length(9)
    guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { fail("FFT setup failed", code: 2) }
    defer { vDSP_destroy_fftsetup(fft) }
    var window = [Float](repeating: 0, count: frameLength)
    vDSP_hann_window(&window, vDSP_Length(frameLength), Int32(vDSP_HANN_NORM))
    var frame = [Float](repeating: 0, count: fftSize)
    var real = [Float](repeating: 0, count: fftSize / 2)
    var imag = [Float](repeating: 0, count: fftSize / 2)
    var magnitude = [Float](repeating: 0, count: fftSize / 2)
    var previousLog = [Float](repeating: 0, count: fftSize / 2)
    let centreOffset = hop / 2 - frameLength / 2
    for k in 0..<frameCount {
        let begin = k * hop + centreOffset
        for j in 0..<frameLength {
            let idx = begin + j
            frame[j] = (idx >= 0 && idx < samples.count) ? samples[idx] : 0
        }
        // Energy over the frame's own 10 ms (a longer window would see a word coming
        // before it starts and put every edge early).
        var meanSquare: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_measqv(buf.baseAddress! + k * hop, 1, &meanSquare, vDSP_Length(hop))
        }
        energyDb[k] = 10.0 * log10(Double(meanSquare) + 1e-10)
        // Spectrum of the Hann-windowed frame, zero-padded to 512.
        vDSP_vmul(frame, 1, window, 1, &frame, 1, vDSP_Length(frameLength))
        for j in frameLength..<fftSize { frame[j] = 0 }
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(fftSize / 2))
                }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(fftSize / 2))
            }
        }
        var rise = 0.0, fall = 0.0
        for f in 1..<(fftSize / 2) {   // skip DC
            let l = log(1.0 + 100.0 * magnitude[f])
            let d = Double(l - previousLog[f])
            if d > 0 { rise += d } else { fall -= d }
            previousLog[f] = l
        }
        onsetRaw[k] = k == 0 ? 0 : rise
        offsetRaw[k] = k == 0 ? 0 : fall
    }
}

// MARK: - Adaptive noise floor and hysteresis thresholds

func percentile(_ values: ArraySlice<Double>, _ p: Double) -> Double {
    if values.isEmpty { return -100 }
    let sorted = values.sorted()
    let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[i]
}

let globalFloor = percentile(energyDb[...], 0.25)
let blockFrames = 50                       // 0.5 s blocks
let reachBlocks = 8                        // ±4 s
let blockCount = (frameCount + blockFrames - 1) / blockFrames
var blockFloor = [Double](repeating: globalFloor, count: blockCount)
var blockSpeech = [Double](repeating: globalFloor + 20, count: blockCount)
for b in 0..<blockCount {
    let lo = max(0, (b - reachBlocks) * blockFrames)
    let hi = min(frameCount, (b + reachBlocks + 1) * blockFrames)
    let slice = energyDb[lo..<hi]
    let floor = min(percentile(slice, 0.10), globalFloor)
    blockFloor[b] = floor
    blockSpeech[b] = max(percentile(slice, 0.95), floor + 20)
}
var thrHigh = [Double](repeating: 0, count: frameCount)
var thrLow = [Double](repeating: 0, count: frameCount)
var levelNorm = [Double](repeating: 0, count: frameCount)   // 0 at the floor, 1 at speech level
for k in 0..<frameCount {
    // Linear between block centres so the thresholds have no steps.
    let pos = (Double(k) + 0.5) / Double(blockFrames) - 0.5
    let b0 = max(0, min(blockCount - 1, Int(pos.rounded(.down))))
    let b1 = min(blockCount - 1, b0 + 1)
    let frac = max(0, min(1, pos - Double(b0)))
    let floor = blockFloor[b0] * (1 - frac) + blockFloor[b1] * frac
    let speech = blockSpeech[b0] * (1 - frac) + blockSpeech[b1] * frac
    let span = speech - floor
    thrHigh[k] = floor + 0.45 * span
    thrLow[k] = floor + max(6.0, 0.20 * span)
    levelNorm[k] = max(0, min(1, (energyDb[k] - floor) / span))
}

var voiced = [Bool](repeating: false, count: frameCount)
for k in 0..<frameCount where energyDb[k] > thrHigh[k] { voiced[k] = true }
// Extend every voiced run either way while the energy stays above the low threshold.
do {
    var k = 0
    while k < frameCount {
        if voiced[k] {
            var j = k - 1
            while j >= 0 && !voiced[j] && energyDb[j] > thrLow[j] { voiced[j] = true; j -= 1 }
            var e = k
            while e < frameCount && voiced[e] { e += 1 }
            var f = e
            while f < frameCount && energyDb[f] > thrLow[f] { voiced[f] = true; f += 1 }
            k = f
        } else {
            k += 1
        }
    }
}

// A stop's release ("pu-t", "fir-st") is a short burst after a silent closure: above the
// low threshold but not joined to the word's voiced run. Short islands like that within
// 120 ms of voiced speech belong to it; without them every word ending in a stop lost
// its last 50 ms.
do {
    let maxIsland = 6, reach = 12
    var nearestBefore = [Int](repeating: Int.max, count: frameCount)
    var last = -1
    for k in 0..<frameCount {
        if voiced[k] { last = k }
        if last >= 0 { nearestBefore[k] = k - last }
    }
    var nearestAfter = [Int](repeating: Int.max, count: frameCount)
    var next = -1
    for k in stride(from: frameCount - 1, through: 0, by: -1) {
        if voiced[k] { next = k }
        if next >= 0 { nearestAfter[k] = next - k }
    }
    var k = 0
    while k < frameCount {
        if !voiced[k] && energyDb[k] > thrLow[k] {
            var j = k
            while j < frameCount && !voiced[j] && energyDb[j] > thrLow[j] { j += 1 }
            if j - k <= maxIsland && (nearestBefore[k] <= reach || nearestAfter[j - 1] <= reach) {
                for h in k..<j { voiced[h] = true }
            }
            k = j
        } else {
            k += 1
        }
    }
}

// Onset / offset strength, normalised to 0...1 by the 95th percentile, and taken as the
// strongest value within one frame either side (an edge found to a frame).
func normalised(_ raw: [Double]) -> [Double] {
    let scale = max(1e-6, percentile(raw[...], 0.95))
    var out = [Double](repeating: 0, count: raw.count)
    for k in 0..<raw.count {
        var m = 0.0
        for j in max(0, k - 1)...min(raw.count - 1, k + 1) { m = max(m, raw[j]) }
        out[k] = min(1.0, m / scale)
    }
    return out
}
let onsetStrength = normalised(onsetRaw)
let offsetStrength = normalised(offsetRaw)

// MARK: - Segmentation (dynamic programme over word edges)

let costVoicedInGap = 1.0
let costSilenceInWord = 0.3
let costPauseInWord = 1.5
let longPauseFrames = 25

// Cumulative costs: cv[b] = voiced frames before boundary b; cu[b] = the cost of holding the
// unvoiced frames before b inside a word: costSilenceInWord for a frame of a short silence
// (a stop closure), costPauseInWord for one of a pause of longPauseFrames (0.25 s) or more.
// A pause is never part of a word, so a word whose estimate spans a restart and a pause
// takes its own voice and leaves the restart as speech without words.
var cv = [Int](repeating: 0, count: frameCount + 1)
var cu = [Double](repeating: 0, count: frameCount + 1)
do {
    var k = 0
    while k < frameCount {
        var j = k
        while j < frameCount && voiced[j] == voiced[k] { j += 1 }
        let perFrame = voiced[k] ? 0 : (j - k >= longPauseFrames ? costPauseInWord : costSilenceInWord)
        for h in k..<j {
            cv[h + 1] = cv[h] + (voiced[h] ? 1 : 0)
            cu[h + 1] = cu[h] + perFrame
        }
        k = j
    }
}
func voicedBetween(_ a: Int, _ b: Int) -> Double { b > a ? Double(cv[b] - cv[a]) : 0 }
func silenceInWordCost(_ a: Int, _ b: Int) -> Double { b > a ? cu[b] - cu[a] : 0 }

let rewardEdge = 0.5
let costJoinEnergy = 0.5
let costShift = 0.5
let minWordFrames = 2
let shiftFrames = max(1, Int((maxShift / hopSeconds).rounded()))

// The words that have times, in time order, made monotone (start ≥ the previous end,
// at least two frames long) so the estimates themselves are always a valid answer.
let order = (0..<approx.count).filter { approx[$0].start.isFinite && approx[$0].end.isFinite }
    .sorted { approx[$0].start < approx[$1].start }
var estStart = [Int](), estEnd = [Int]()
do {
    var previousEnd = 0
    for idx in order {
        var s = boundaryOfTime(min(approx[idx].start, approx[idx].end))
        var e = boundaryOfTime(max(approx[idx].start, approx[idx].end))
        s = max(s, previousEnd, 0)
        e = max(e, s + minWordFrames)
        if e > frameCount { e = frameCount; s = min(s, e - minWordFrames) }
        s = max(s, previousEnd)
        estStart.append(s); estEnd.append(e)
        previousEnd = e
    }
}
let n = order.count

// Expected length of each word from its letters, at this speaker's rate (the estimates'
// total length over their total letters: one estimate is off, the sum of many is not).
// Without it, a short word next to a long one with no pause between them could take
// the long one's place. The cost is log-normal: 0.5 × (ln(length / expected) / 0.6)², with
// no word expected shorter than 120 ms ("a" and "I" are spoken longer than one letter).
let costLength = 0.5
let lengthSigma = 0.6
let lengthMinFrames = 12.0
var expectedFrames = [Double](repeating: 0, count: n)
do {
    func letters(_ entry: [String: Any]) -> Int {
        let text = (entry["word"] as? String) ?? (entry["text"] as? String) ?? ""
        return max(1, text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count)
    }
    var totalLetters = 0, totalFrames = 0
    for (rank, idx) in order.enumerated() {
        totalLetters += letters(inputWords[idx])
        totalFrames += estEnd[rank] - estStart[rank]
    }
    let perLetter = Double(max(totalFrames, 1)) / Double(max(totalLetters, 1))
    for (rank, idx) in order.enumerated() {
        expectedFrames[rank] = max(lengthMinFrames, min(150.0, perLetter * Double(letters(inputWords[idx]))))
    }
}
func lengthCost(_ frames: Int, _ rank: Int) -> Double {
    let r = log(Double(max(frames, 1)) / expectedFrames[rank]) / lengthSigma
    return costLength * r * r
}
var refinedStart = estStart, refinedEnd = estEnd
if n > 0 && frameCount >= minWordFrames * n {
    struct Range { let lo: Int; let hi: Int }
    var startWin = [Range](), endWin = [Range]()
    // An edge may move maxShift earlier, and later by up to the engine's own word length:
    // Whisper starts a word where the one before it ended, folding the pause into it, and
    // ends it early rather than late (the AI-edit fixture, live: starts up to 0.75 s early,
    // ends up to 0.36 s early). Kept to ±maxShift, every word took the voice of the word
    // before it; an end allowed far earlier took a restart in the pause before the word.
    var lateScale = [Int](repeating: shiftFrames, count: n)
    for i in 0..<n {
        lateScale[i] = max(shiftFrames, estEnd[i] - estStart[i])
        startWin.append(Range(lo: max(0, estStart[i] - shiftFrames),
                              hi: min(frameCount, max(estStart[i] + shiftFrames, estEnd[i] + shiftFrames - minWordFrames))))
        endWin.append(Range(lo: max(0, estEnd[i] - shiftFrames),
                            hi: min(frameCount, estEnd[i] + lateScale[i])))
    }
    // The pull towards the estimate: over maxShift earlier, over the word's length later.
    func shiftCost(_ b: Int, _ est: Int, _ i: Int) -> Double {
        let d = Double(b - est) / Double(b > est ? lateScale[i] : shiftFrames)
        return costShift * d * d
    }
    let inf = Double.infinity
    // G[i][s]: best cost of everything up to word i starting at boundary s.
    // F[i][e]: best cost of everything up to word i ending at boundary e.
    var G = [[Double]](), F = [[Double]]()
    var backG = [[Int]](), backF = [[Int]]()
    G.reserveCapacity(n); F.reserveCapacity(n); backG.reserveCapacity(n); backF.reserveCapacity(n)
    for i in 0..<n {
        let sw = startWin[i]
        var g = [Double](repeating: inf, count: sw.hi - sw.lo + 1)
        var bg = [Int](repeating: -1, count: g.count)
        for s in sw.lo...sw.hi {
            let edge = shiftCost(s, estStart[i], i)
                - rewardEdge * (s < frameCount ? onsetStrength[s] : 0)
            if i == 0 {
                g[s - sw.lo] = edge + costVoicedInGap * voicedBetween(sw.lo, s)
                continue
            }
            // The previous word's end e ≤ s; the frames between are a gap.
            let ew = endWin[i - 1]
            var best = inf, arg = -1
            if ew.lo <= s {
                for e in ew.lo...min(ew.hi, s) {
                    let prev = F[i - 1][e - ew.lo]
                    if prev == inf { continue }
                    var c = prev + costVoicedInGap * voicedBetween(e, s)
                    if e == s && s < frameCount { c += costJoinEnergy * levelNorm[s] }
                    if c < best { best = c; arg = e }
                }
            }
            if arg >= 0 { g[s - sw.lo] = best + edge; bg[s - sw.lo] = arg }
        }
        G.append(g); backG.append(bg)

        let ew = endWin[i]
        var f = [Double](repeating: inf, count: ew.hi - ew.lo + 1)
        var bf = [Int](repeating: -1, count: f.count)
        for e in ew.lo...ew.hi {
            let edge = shiftCost(e, estEnd[i], i)
                - rewardEdge * (e > 0 ? offsetStrength[e - 1] : 0)
            var best = inf, arg = -1
            let sHi = min(sw.hi, e - minWordFrames)
            if sw.lo <= sHi {
                for s in sw.lo...sHi {
                    let prev = g[s - sw.lo]
                    if prev == inf { continue }
                    let c = prev + silenceInWordCost(s, e) + lengthCost(e - s, i)
                    if c < best { best = c; arg = s }
                }
            }
            if arg >= 0 { f[e - ew.lo] = best + edge; bf[e - ew.lo] = arg }
        }
        F.append(f); backF.append(bf)
    }
    // Close with the gap after the last word, then trace back.
    let lastWin = endWin[n - 1]
    var best = inf, bestEnd = -1
    for e in lastWin.lo...lastWin.hi {
        let c = F[n - 1][e - lastWin.lo]
        if c == inf { continue }
        let total = c + costVoicedInGap * voicedBetween(e, lastWin.hi)
        if total < best { best = total; bestEnd = e }
    }
    if bestEnd >= 0 {
        var e = bestEnd
        var ok = true
        for i in stride(from: n - 1, through: 0, by: -1) {
            let s = backF[i][e - endWin[i].lo]
            if s < 0 { ok = false; break }
            refinedEnd[i] = e
            refinedStart[i] = s
            if i > 0 {
                let pe = backG[i][s - startWin[i].lo]
                if pe < 0 { ok = false; break }
                e = pe
            }
        }
        if !ok { refinedStart = estStart; refinedEnd = estEnd }
    }
}

// MARK: - Guard, output

// Seconds, with the guard outside the voiced edges; neighbours closer than two guards
// split the space between them evenly.
var finalStart = [Double](repeating: 0, count: n), finalEnd = [Double](repeating: 0, count: n)
for i in 0..<n {
    finalStart[i] = timeOfBoundary(refinedStart[i]) - guardSeconds
    finalEnd[i] = timeOfBoundary(refinedEnd[i]) + guardSeconds
}
for i in 0..<n {
    if i > 0 {
        let rawPrevEnd = timeOfBoundary(refinedEnd[i - 1])
        let rawStart = timeOfBoundary(refinedStart[i])
        if finalStart[i] < finalEnd[i - 1] {
            let mid = (rawPrevEnd + rawStart) / 2
            finalEnd[i - 1] = mid
            finalStart[i] = mid
        }
    }
    finalStart[i] = max(0, finalStart[i])
}

var outWords: [[String: Any]] = inputWords.enumerated().map { (i, entry) in
    var w = entry
    w["index"] = i
    w["adjusted"] = 0
    return w
}
for (rank, idx) in order.enumerated() {
    let os = min(approx[idx].start, approx[idx].end)
    let oe = max(approx[idx].start, approx[idx].end)
    let s = finalStart[rank], e = finalEnd[rank]
    var w = outWords[idx]
    w["originalStart"] = round3(os)
    w["originalEnd"] = round3(oe)
    w["start"] = round3(s)
    w["end"] = round3(e)
    if w["startTime"] != nil { w["startTime"] = round3(s) }
    if w["endTime"] != nil { w["endTime"] = round3(e) }
    w["onset"] = round3(timeOfBoundary(refinedStart[rank]))
    w["offset"] = round3(timeOfBoundary(refinedEnd[rank]))
    w["adjustedStart"] = round3(s - os)
    w["adjustedEnd"] = round3(e - oe)
    w["adjusted"] = round3(max(abs(s - os), abs(e - oe)))
    outWords[idx] = w
}

// Speech without words: voiced runs (holes under 100 ms filled) outside every word.
var speechMask = voiced
do {
    let maxHole = 10
    var k = 0
    while k < frameCount {
        if !speechMask[k] {
            var j = k
            while j < frameCount && !speechMask[j] { j += 1 }
            if k > 0 && j < frameCount && j - k < maxHole {
                for h in k..<j { speechMask[h] = true }
            }
            k = j
        } else {
            k += 1
        }
    }
}
for i in 0..<n {
    let lo = max(0, boundaryOfTime(finalStart[i]))
    let hi = min(frameCount, boundaryOfTime(finalEnd[i]))
    if hi > lo { for k in lo..<hi { speechMask[k] = false } }
}
var unworded: [[String: Any]] = []
do {
    var k = 0
    while k < frameCount {
        if speechMask[k] {
            var j = k
            while j < frameCount && speechMask[j] { j += 1 }
            let s = timeOfBoundary(k), e = timeOfBoundary(j)
            if e - s > minUnworded {
                unworded.append(["start": round3(s), "end": round3(e), "duration": round3(e - s)])
            }
            k = j
        } else {
            k += 1
        }
    }
}

let floorAverage = blockFloor.reduce(0, +) / Double(max(1, blockFloor.count))
let speechAverage = blockSpeech.reduce(0, +) / Double(max(1, blockSpeech.count))
let adjustments = order.indices.map { rank -> Double in
    max(abs(finalStart[rank] - min(approx[order[rank]].start, approx[order[rank]].end)),
        abs(finalEnd[rank] - max(approx[order[rank]].start, approx[order[rank]].end)))
}.sorted()
emit([
    "words": outWords,
    "speechWithoutWords": unworded,
    "analysis": [
        "start": round3(timeOfBoundary(0)),
        "end": round3(timeOfBoundary(frameCount)),
        "frames": frameCount,
        "hopSeconds": hopSeconds,
        "noiseFloorDb": (floorAverage * 10).rounded() / 10,
        "speechLevelDb": (speechAverage * 10).rounded() / 10,
        "maxShift": maxShift,
        "guard": guardSeconds,
        "wordsAligned": n,
        "medianAdjusted": adjustments.isEmpty ? 0 : round3(adjustments[adjustments.count / 2]),
        "maxAdjusted": round3(adjustments.last ?? 0),
    ] as [String: Any],
])
