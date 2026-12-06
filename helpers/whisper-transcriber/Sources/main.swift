import Foundation
import CoreML
import WhisperKit

// Usage:
//   whisper-transcriber <audio-file>   [--progress] [--model large-v3|large-v3-turbo] [--verbatim]
//   whisper-transcriber --batch <json> [--progress] [--model large-v3|large-v3-turbo] [--verbatim]
//
// --verbatim: word for word. Whisper was trained on tidied transcripts, so by default it
// drops "um"/"uh", repeats and restarts ("you can… as soon as you put a filament in"
// comes back as one clean sentence). With --verbatim each file is decoded twice: once as
// usual, for the word times, and once conditioned on a disfluent prompt (the way OpenAI
// suggests keeping fillers), for the words. WhisperKit's word times are wrong after a
// prompt (live: every word of an 18 s file put at 29.3–30.1 s), so the prompted words take
// the times of the same words in the plain pass (mergeVerbatim), and the words only the
// prompted pass has share the time around them; SpliceKit's word aligner then moves every
// edge onto the audio. WhisperKit's blank filter also misses the first sampled token after
// a prompt, so the decoder ended every window at once: FirstSampleFilter does that check.
// Without --verbatim, decoding is exactly as before.
//
// Output contract matches parakeet-transcriber:
//   Single mode: JSON array of word dicts to stdout
//   Batch mode:  JSON array of {"file":path, "words":[...]} to stdout
//   Progress:    "PROGRESS:<fraction>:<message>" lines to stderr when --progress set
//
// Runs Whisper via CoreML on the Apple Neural Engine using WhisperKit. The
// CoreML encoder + decoder is downloaded from HuggingFace on first use into
// ~/Library/Application Support/SpliceKit/Models/whisper/.

let progressLock = NSLock()

func reportProgress(_ fraction: Double, _ message: String) {
    progressLock.lock()
    let line = "PROGRESS:\(fraction):\(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    progressLock.unlock()
}

func printError(_ message: String) {
    progressLock.lock()
    FileHandle.standardError.write("ERROR:\(message)\n".data(using: .utf8)!)
    progressLock.unlock()
}

struct BatchEntry { let file: String }

let args = CommandLine.arguments
guard args.count >= 2 else {
    printError("Usage: whisper-transcriber <audio-file> [--progress] [--model large-v3|large-v3-turbo] [--verbatim]")
    printError("       whisper-transcriber --batch <manifest.json> [--progress] [--model large-v3|large-v3-turbo] [--verbatim]")
    exit(1)
}

let showProgress = args.contains("--progress")
let batchMode = args.contains("--batch")
let verbatim = args.contains("--verbatim")
// The conditioning prompt for --verbatim: text in the style the transcript should keep.
/// With a prompt, the decoder's input is <|startofprev|> prompt <|startoftranscript|>
/// <|lang|> <|task|> <|0.00|>; WhisperKit's SuppressBlankFilter then looks at the wrong
/// position. This one stops end-of-text and a bare space as the first sampled token, as
/// Whisper does without a prompt.
final class FirstSampleFilter: LogitsFiltering {
    let startOfTranscript: Int
    let suppressed: [[NSNumber]]
    init(_ special: SpecialTokens) {
        startOfTranscript = special.startOfTranscriptToken
        suppressed = [[0, 0, special.whitespaceToken as NSNumber], [0, 0, special.endToken as NSNumber]]
    }
    func filterLogits(_ logits: MLMultiArray, withTokens tokens: [Int]) -> MLMultiArray {
        guard let sot = tokens.lastIndex(of: startOfTranscript), tokens.count == sot + 4 else { return logits }
        logits.fill(indexes: suppressed, with: -FloatType.infinity)
        return logits
    }
}

let verbatimPrompt = "Um, uh, so, so I- I mean, you know, I was, uh, I was gonna, like, the the thing, hmm."

// Default to large-v3-turbo (much faster, nearly identical quality for captions).
// WhisperKit variant names match HuggingFace repo subdirs under argmaxinc/whisperkit-coreml.
// Turbo variant is "large-v3_turbo" (underscore), not "large-v3-turbo" (hyphen).
var modelVariant = "large-v3_turbo"
var prettyName = "Whisper large-v3-turbo"
var approxSizeMB = 950
if let idx = args.firstIndex(of: "--model"), idx + 1 < args.count {
    let choice = args[idx + 1].lowercased()
    switch choice {
    case "large-v3-turbo", "large-v3_turbo", "turbo", "v3-turbo":
        modelVariant = "large-v3_turbo"; prettyName = "Whisper large-v3-turbo"; approxSizeMB = 950
    case "large-v3", "v3":
        modelVariant = "large-v3"; prettyName = "Whisper large-v3"; approxSizeMB = 2900
    default:
        printError("Unknown model '\(choice)' — using large-v3_turbo")
    }
}

var batchEntries: [BatchEntry] = []
if batchMode {
    guard let batchIdx = args.firstIndex(of: "--batch"), batchIdx + 1 < args.count else {
        printError("--batch requires a manifest JSON file path")
        exit(1)
    }
    let manifestPath = args[batchIdx + 1]
    guard let data = FileManager.default.contents(atPath: manifestPath),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        printError("Failed to read batch manifest: \(manifestPath)")
        exit(1)
    }
    for entry in arr {
        if let file = entry["file"] as? String { batchEntries.append(BatchEntry(file: file)) }
    }
    if batchEntries.isEmpty {
        printError("No files in batch manifest"); exit(1)
    }
} else {
    let audioPath = args[1]
    guard FileManager.default.fileExists(atPath: audioPath) else {
        printError("File not found: \(audioPath)"); exit(1)
    }
    batchEntries.append(BatchEntry(file: audioPath))
}

// Models live under ~/Library/Application Support/SpliceKit/Models/whisper/
let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    .appendingPathComponent("SpliceKit/Models/whisper", isDirectory: true)
try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

// WhisperKit cache layout under downloadBase:
//   <downloadBase>/models/<modelRepo>/openai_whisper-<variant>/{MelSpectrogram,AudioEncoder,TextDecoder}.mlmodelc
let modelRepo = "argmaxinc/whisperkit-coreml"
let variantFolder = "openai_whisper-\(modelVariant)"
let fullModelPath = modelsDir
    .appendingPathComponent("models")
    .appendingPathComponent(modelRepo)
    .appendingPathComponent(variantFolder)
// A fully-downloaded .mlmodelc always contains weights/weight.bin. Checking just the directory
// misses interrupted downloads, producing a "Could not open weight.bin" load failure later.
let requiredComponents = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]
let isCached = requiredComponents.allSatisfy { component -> Bool in
    let mlmodelc = fullModelPath.appendingPathComponent(component)
    guard FileManager.default.fileExists(atPath: mlmodelc.path) else { return false }
    let weight = mlmodelc.appendingPathComponent("weights/weight.bin")
    return FileManager.default.fileExists(atPath: weight.path)
}

func floatValue(_ value: Any?) -> Float? {
    if let value = value as? Float { return value }
    if let value = value as? Double { return Float(value) }
    if let value = value as? NSNumber { return value.floatValue }
    if let value = value as? String { return Float(value) }
    return nil
}

func normalizedWordTimings(_ words: [[String: Any]], minimumDuration: Float = 1.0 / 30.0) -> [[String: Any]] {
    var normalized = words.sorted {
        (floatValue($0["startTime"]) ?? 0) < (floatValue($1["startTime"]) ?? 0)
    }

    var previousEnd: Float = 0
    for index in normalized.indices {
        var start = floatValue(normalized[index]["startTime"]) ?? previousEnd
        var end = floatValue(normalized[index]["endTime"]) ?? (start + minimumDuration)

        if !start.isFinite { start = previousEnd }
        if !end.isFinite { end = start + minimumDuration }
        if start < previousEnd { start = previousEnd }
        if end <= start { end = start + minimumDuration }

        normalized[index]["startTime"] = start
        normalized[index]["endTime"] = end
        previousEnd = end
    }

    return normalized
}

func extractWords(from transcription: [TranscriptionResult]) -> [[String: Any]] {
    var words: [[String: Any]] = []
    for result in transcription {
        for segment in result.segments {
            if let wt = segment.words, !wt.isEmpty {
                for w in wt {
                    let trimmed = w.word
                        .replacingOccurrences(of: "<\\|[^|>]*\\|>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    words.append([
                        "word": trimmed,
                        "startTime": Float(w.start),
                        "endTime": Float(w.end),
                        "confidence": Float(w.probability),
                    ])
                }
            } else {
                // Fallback: emit the whole segment as one word if no per-word timing,
                // without the decoder's control tokens (<|en|>, <|0.00|>, ...): a segment
                // of nothing else is no word at all.
                let trimmed = segment.text
                    .replacingOccurrences(of: "<\\|[^|>]*\\|>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    words.append([
                        "word": trimmed,
                        "startTime": Float(segment.start),
                        "endTime": Float(segment.end),
                        "confidence": Float(1.0),
                    ])
                }
            }
        }
    }
    return normalizedWordTimings(words)
}

/// --verbatim: the prompted pass's words with the plain pass's times. The two word lists are
/// matched on their letters (longest common subsequence); a matched word takes the plain
/// word's times, and a run of words only the prompted pass has (a filler, a restart) shares
/// the time between the matched words around it, by letters. Whisper folds the pause before
/// a word into that word, so when there is next to no time between them the run takes the
/// first half of the next matched word, which then starts after it.
func mergeVerbatim(timed: [[String: Any]], verbatim: [[String: Any]]) -> [[String: Any]] {
    func key(_ w: [String: Any]) -> String {
        String(((w["word"] as? String) ?? "").lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
    let a = timed.map(key), b = verbatim.map(key)
    if a.isEmpty || b.isEmpty { return b.isEmpty ? timed : verbatim }
    // LCS table, then walk it for the matched pairs.
    var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in stride(from: a.count - 1, through: 0, by: -1) {
        for j in stride(from: b.count - 1, through: 0, by: -1) {
            lcs[i][j] = (!a[i].isEmpty && a[i] == b[j]) ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
        }
    }
    var matchOf = [Int?](repeating: nil, count: b.count)
    var i = 0, j = 0
    while i < a.count && j < b.count {
        if !a[i].isEmpty && a[i] == b[j] { matchOf[j] = i; i += 1; j += 1 }
        else if lcs[i + 1][j] >= lcs[i][j + 1] { i += 1 } else { j += 1 }
    }
    var out = verbatim
    var starts = [Float](repeating: 0, count: b.count), ends = [Float](repeating: 0, count: b.count)
    for (j, m) in matchOf.enumerated() {
        if let m {
            starts[j] = floatValue(timed[m]["startTime"]) ?? 0
            ends[j] = floatValue(timed[m]["endTime"]) ?? starts[j]
        }
    }
    let firstStart = floatValue(timed.first?["startTime"]) ?? 0
    let lastEnd = floatValue(timed.last?["endTime"]) ?? firstStart
    j = 0
    while j < b.count {
        if matchOf[j] != nil { j += 1; continue }
        var k = j
        while k < b.count && matchOf[k] == nil { k += 1 }
        // The run j..<k of unmatched words.
        let lo: Float = j > 0 ? ends[j - 1] : firstStart
        var hi: Float = k < b.count ? starts[k] : lastEnd
        let letters = (j..<k).map { Float(max(1, b[$0].count)) }
        if k < b.count && hi - lo < 0.08 * Float(k - j) {
            hi = max(hi, (starts[k] + ends[k]) / 2)
            starts[k] = hi
        }
        let total = letters.reduce(0, +)
        var t = lo
        for (n, idx) in (j..<k).enumerated() {
            let d = max(hi - lo, 0) * letters[n] / total
            starts[idx] = t; ends[idx] = t + d; t += d
        }
        j = k
    }
    for idx in out.indices {
        out[idx]["startTime"] = starts[idx]
        out[idx]["endTime"] = ends[idx]
    }
    return normalizedWordTimings(out)
}

let semaphore = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0

Task {
    do {
        if showProgress {
            if isCached {
                reportProgress(0.05, "Loading \(prettyName) model (cached)...")
            } else {
                reportProgress(0.03, "Downloading \(prettyName) CoreML model (~\(approxSizeMB) MB)... First run only.")
            }
        }

        let config = WhisperKitConfig(
            model: modelVariant,
            downloadBase: modelsDir,
            modelRepo: modelRepo,
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: false,
            download: false
        )

        let whisper: WhisperKit
        do {
            whisper = try await WhisperKit(config)
        } catch {
            printError("Failed to initialize WhisperKit: \(error.localizedDescription)")
            throw error
        }

        if !isCached {
            do {
                let downloadedURL = try await WhisperKit.download(
                    variant: modelVariant,
                    downloadBase: modelsDir,
                    useBackgroundSession: false,
                    from: modelRepo,
                    progressCallback: { progress in
                        if showProgress {
                            let frac = 0.05 + 0.55 * progress.fractionCompleted
                            reportProgress(frac, "Downloading \(prettyName)... \(Int(progress.fractionCompleted * 100))%")
                        }
                    }
                )
                whisper.modelFolder = downloadedURL
            } catch {
                let msg = error.localizedDescription
                if msg.contains("rate") || msg.contains("429") || msg.contains("503") {
                    printError("Model download rate-limited by HuggingFace. Wait a few minutes and try again.")
                } else if msg.contains("network") || msg.contains("connect") || msg.contains("NSURL") {
                    printError("Network error downloading model. Check internet connection: \(msg)")
                } else if msg.contains("space") || msg.contains("disk") {
                    printError("Not enough disk space for \(prettyName) (~\(approxSizeMB) MB).")
                } else {
                    printError("Model download failed: \(msg)")
                }
                printError("TIP: Delete \(fullModelPath.path) and retry.")
                throw error
            }
        }

        // When model is cached, WhisperKit's init() didn't discover it (download: false).
        // Set modelFolder to the cached path so loadModels() can find it.
        if isCached && whisper.modelFolder == nil {
            whisper.modelFolder = fullModelPath
        }

        if showProgress { reportProgress(0.62, "Compiling CoreML models for your device...") }

        do {
            try await whisper.loadModels()
        } catch {
            printError("Failed to load \(prettyName): \(error.localizedDescription)")
            printError("TIP: Whisper CoreML requires Apple Silicon. Delete \(fullModelPath.path) and retry if models are corrupt.")
            throw error
        }

        if showProgress { reportProgress(0.68, "\(prettyName) ready") }

        // --verbatim: the disfluent prompt as decoder tokens (text tokens only).
        var verbatimPromptTokens: [Int]? = nil
        if verbatim {
            if let tokenizer = whisper.tokenizer {
                verbatimPromptTokens = tokenizer.encode(text: " " + verbatimPrompt)
                    .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                whisper.textDecoder.logitsFilters = [FirstSampleFilter(tokenizer.specialTokens)]
            } else {
                printError("INFO: --verbatim: no tokenizer loaded, so the disfluent prompt is not used")
            }
        }

        let totalFiles = Double(batchEntries.count)
        var allResults: [[String: Any]] = []

        for (index, entry) in batchEntries.enumerated() {
            guard FileManager.default.fileExists(atPath: entry.file) else {
                printError("File not found: \(entry.file)")
                if batchMode {
                    allResults.append(["file": entry.file, "words": [] as [Any], "error": "File not found"])
                }
                continue
            }
            if showProgress {
                let pct = 0.68 + (0.30 * Double(index) / totalFiles)
                let name = (entry.file as NSString).lastPathComponent
                reportProgress(pct, "Transcribing \(index + 1)/\(Int(totalFiles)): \(name)...")
            }

            // Use .none rather than .vad: VAD was dropping long stretches of the source
            // (e.g. first 83s of a 4-min Tim Keller meditation, ~70% fewer words than
            // Parakeet). .none slides a 30s window across the whole file so nothing is
            // skipped. For a 4-min file this costs seconds of extra inference.
            let options = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: nil,
                temperature: 0.0,
                wordTimestamps: true,
                chunkingStrategy: ChunkingStrategy.none
            )
            do {
                let results = try await whisper.transcribe(audioPath: entry.file, decodeOptions: options)
                var words = extractWords(from: results)
                if verbatim, verbatimPromptTokens != nil {
                    // Again, conditioned on disfluent text, so fillers, repeats and restarts
                    // are decoded as spoken; the times come from the pass above.
                    var prompted = options
                    prompted.promptTokens = verbatimPromptTokens
                    let spoken = extractWords(from: try await whisper.transcribe(audioPath: entry.file, decodeOptions: prompted))
                    words = mergeVerbatim(timed: words, verbatim: spoken)
                }
                if batchMode {
                    allResults.append(["file": entry.file, "words": words])
                } else {
                    allResults = words
                }
            } catch {
                printError("Transcription failed for \(entry.file): \(error.localizedDescription)")
                if batchMode {
                    allResults.append(["file": entry.file, "words": [] as [Any], "error": error.localizedDescription])
                } else {
                    throw error
                }
            }
        }

        if showProgress {
            let totalWords = allResults.reduce(0) { sum, r in
                if let words = r["words"] as? [[String: Any]] { return sum + words.count }
                if r["word"] != nil { return sum + 1 }
                return sum
            }
            reportProgress(1.0, "Done — \(totalWords) words from \(batchEntries.count) file(s)")
        }

        let jsonData = try JSONSerialization.data(withJSONObject: allResults, options: [.sortedKeys])
        if let jsonString = String(data: jsonData, encoding: .utf8) { print(jsonString) }

    } catch {
        let errMsg = error.localizedDescription
        printError("Whisper transcription failed: \(errMsg)")
        if errMsg.contains("memory") || errMsg.contains("Memory") {
            printError("TIP: Close other apps to free RAM — Whisper large-v3 needs ~3 GB available.")
        }
        if errMsg.contains("CoreML") || errMsg.contains("mlmodel") {
            printError("TIP: Delete \(fullModelPath.path) and re-run to redownload the model.")
        }
        exitCode = 1
    }
    semaphore.signal()
}

semaphore.wait()
exit(exitCode)
