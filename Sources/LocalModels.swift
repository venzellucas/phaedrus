#if canImport(FluidAudio)
// Built only by the Swift package (scripts/build.sh); the plain swiftc test builds
// leave the open model out and keep the Apple engine.
import CryptoKit
import FluidAudio
import Foundation

/// Downloads, loads and runs the open model. A loaded model stays in memory until the
/// app quits (Phaedrus quits itself when idle).
actor LocalModelRunner {
    static let shared = LocalModelRunner()

    /// Fluid Speech Pro 1.0.1: NVIDIA Parakeet TDT 0.6B v3 fine-tuned by the FluidVoice
    /// project, with Moondream Parakeet Ultra's decoder and joint. CC BY 4.0.
    static let fluidProURL = URL(string: "https://models.fluidvoice.com/parakeet/fluid-pro/1.0.1/fluid-parakeet-pro-coreml.tar")!
    static let fluidProSHA256 = "1ff7342844bc91592fbd0662f8c369dc382c329b77c7a6c31d03022ce89e5927"
    static let fluidProBytes: Int64 = 654_161_920
    static let fluidProFolder = "fluid-parakeet-pro-coreml"
    static let fluidProFiles = ["Preprocessor.mlmodelc", "Encoder-1.mlmodelc", "Encoder-2.mlmodelc", "Encoder-3.mlmodelc",
                                "Encoder-4.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc", "parakeet_vocab.json"]

    static var modelsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Phaedrus/Models", isDirectory: true)
    }
    static var fluidProDirectory: URL { modelsDirectory.appendingPathComponent(fluidProFolder, isDirectory: true) }

    private var manager: AsrManager?

    /// The model as the recording engine sees it.
    nonisolated static func model(for choice: SpeechEngineChoice) -> LocalModelEngine.Model {
        .init(isDownloaded: { isDownloaded(choice) },
              download: { progress in try await shared.download(choice, progress: progress) },
              load: { try await shared.load(choice) },
              transcribe: { samples in try await shared.transcribe(choice, samples: samples) })
    }

    /// True when the model's files are on disk (loading may still take a few seconds).
    nonisolated static func isDownloaded(_ choice: SpeechEngineChoice) -> Bool {
        switch choice {
        case .apple: return true
        case .fluidPro:
            return fluidProFiles.allSatisfy {
                FileManager.default.fileExists(atPath: fluidProDirectory.appendingPathComponent($0).path)
            }
        }
    }

    /// Downloads and unpacks the model, checking its SHA-256. `progress` gets 0...1.
    func download(_ choice: SpeechEngineChoice, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard choice == .fluidPro, !Self.isDownloaded(choice) else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: Self.modelsDirectory, withIntermediateDirectories: true)
        let tar = try await Downloader.fetch(Self.fluidProURL, expectedBytes: Self.fluidProBytes, progress: progress)
        defer { try? fm.removeItem(at: tar) }
        guard try Self.sha256(of: tar) == Self.fluidProSHA256 else {
            throw PhaedrusError("The downloaded speech model is damaged (checksum mismatch). Please try again.")
        }
        // Unpack next to the final folder, then move it in place, so a half-unpacked
        // model never looks complete.
        let staging = Self.modelsDirectory.appendingPathComponent(".unpack-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let untar = Process()
        untar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        untar.arguments = ["-xf", tar.path, "-C", staging.path]
        try untar.run()
        untar.waitUntilExit()
        let unpacked = staging.appendingPathComponent(Self.fluidProFolder, isDirectory: true)
        guard untar.terminationStatus == 0,
              Self.fluidProFiles.allSatisfy({ fm.fileExists(atPath: unpacked.appendingPathComponent($0).path) })
        else { throw PhaedrusError("The downloaded speech model could not be unpacked") }
        try? fm.removeItem(at: Self.fluidProDirectory)
        try fm.moveItem(at: unpacked, to: Self.fluidProDirectory)
    }

    /// Loads the model into memory (downloading it first if needed).
    func load(_ choice: SpeechEngineChoice) async throws {
        guard choice == .fluidPro, manager == nil else { return }
        if !Self.isDownloaded(choice) { try await download(choice) { _ in } }
        let models = try await AsrModels.loadLocalOnly(from: Self.fluidProDirectory, version: .fluidParakeetPro)
        let m = AsrManager(config: .default)
        try await m.initialize(models: models)
        manager = m
    }

    /// Frees the model's memory.
    func unload() async {
        if let m = manager { await m.cleanup() }
        manager = nil
    }

    /// Transcribes 16 kHz mono samples.
    func transcribe(_ choice: SpeechEngineChoice, samples: [Float]) async throws -> LocalTranscript {
        try await load(choice)
        guard let manager else { throw PhaedrusError("The speech model did not load") }
        let r = try await manager.transcribe(samples, source: .microphone)
        let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = Self.words(from: r.tokenTimings ?? [])
        // Word timing must spell the same text, or the cleanup can't line them up.
        let spelled = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalTranscript(text: text, words: spelled == text ? words : [], confidence: Double(r.confidence))
    }

    /// Parakeet's subword tokens → words. A token that starts with a space (or the
    /// SentencePiece marker) starts a word; a word's confidence is its lowest token's.
    nonisolated static func words(from tokens: [TokenTiming]) -> [LocalTranscript.Word] {
        var words: [LocalTranscript.Word] = []
        for t in tokens {
            let piece = t.token.replacingOccurrences(of: "▁", with: " ")
            guard !piece.isEmpty else { continue }
            let hasLetters = piece.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
            if (piece.first == " " || words.isEmpty) && hasLetters {
                words.append(.init(text: piece, start: t.startTime, end: t.endTime, confidence: Double(t.confidence)))
            } else if let last = words.last {
                words[words.count - 1] = .init(text: last.text + piece, start: last.start, end: max(last.end, t.endTime),
                                               confidence: hasLetters ? min(last.confidence, Double(t.confidence)) : last.confidence)
            } else {
                words.append(.init(text: piece, start: t.startTime, end: t.endTime, confidence: Double(t.confidence)))
            }
        }
        if !words.isEmpty { words[0].text = String(words[0].text.drop { $0 == " " }) }
        return words
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A file download with progress, finishing into a temporary file the caller owns.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()

    private init(expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.expectedBytes = expectedBytes
        self.progress = progress
    }

    static func fetch(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let d = Downloader(expectedBytes: expectedBytes, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                d.lock.withLock { d.continuation = c }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private func finish(_ result: Result<URL, Error>) {
        let c = lock.withLock { () -> CheckedContinuation<URL, Error>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        progress(min(1, Double(totalBytesWritten) / Double(max(total, 1))))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(PhaedrusError("The speech model download failed (HTTP \(http.statusCode))")))
            return
        }
        // The file at `location` is deleted when this method returns.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("phaedrus-model-\(UUID().uuidString).tar")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch { finish(.failure(error)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
#endif
