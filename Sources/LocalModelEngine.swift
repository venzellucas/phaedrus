import AVFoundation

/// The speech engines Phaedrus can dictate with. Apple's is built into macOS; Fluid
/// Speech Pro is an open model downloaded once and run on this Mac (Neural Engine).
enum SpeechEngineChoice: String, CaseIterable, Sendable {
    case apple, fluidPro

    var title: String {
        switch self {
        case .apple: "Apple"
        case .fluidPro: "Fluid Speech Pro"
        }
    }
    var detail: String {
        switch self {
        case .apple: "Built into macOS. Text appears while you speak."
        case .fluidPro: "Open Parakeet model (CC BY 4.0), 25 languages, transcribes when you stop. ~650 MB download."
        }
    }
    var isLocalModel: Bool { self != .apple }

    /// The engines this build includes: the open model needs the Swift package build.
    static var available: [SpeechEngineChoice] {
        #if canImport(FluidAudio)
        allCases
        #else
        [.apple]
        #endif
    }

    /// A recognizer for one dictation.
    func makeEngine() -> any DictationRecognizing {
        #if canImport(FluidAudio)
        if self == .fluidPro { return LocalModelEngine(model: LocalModelRunner.model(for: self)) }
        #endif
        return DictationEngine()
    }
}

/// What an open model heard. Word texts carry their leading space (none on the
/// first word), as TranscriptMerger expects.
struct LocalTranscript: Sendable {
    struct Word: Sendable {
        var text: String
        let start: Double
        let end: Double
        let confidence: Double
    }
    let text: String
    let words: [Word]
    let confidence: Double
}

/// Records the microphone and transcribes the whole recording with an open model
/// when dictation stops. There is no live text: auto-stop follows the voice level.
final class LocalModelEngine: DictationRecognizing, @unchecked Sendable {
    /// The model, kept abstract so the recorder can be tested without one.
    struct Model: Sendable {
        let isDownloaded: @Sendable () -> Bool
        let download: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void
        let load: @Sendable () async throws -> Void
        let transcribe: @Sendable ([Float]) async throws -> LocalTranscript
    }

    static let sampleRate = 16_000.0

    private let model: Model
    private let lock = NSLock()
    private var audioEngine: AVAudioEngine?
    private var loadTask: Task<Void, Error>?
    private var localeIDs: [String] = []
    private var mixLanguages = false
    private var smartCleanup = false

    // guarded by `lock`
    private var samples: [Float] = []
    private var meter = VoiceMeter()
    private var _phase = DictationEngine.Phase.permission
    private var _download: Double?
    private var _lastActivity = Date()
    private var _lastVoice = Date()
    private var _heardSomething = false
    private var _audioLevel = 0.0
    private var _lastAudioBuffer: Date?

    init(model: Model) { self.model = model }

    var phase: DictationEngine.Phase { lock.withLock { _phase } }
    var downloadFraction: Double? { lock.withLock { _download } }
    var lastActivity: Date { lock.withLock { _lastActivity } }
    /// There are no text results until the end, so both report the voice.
    var activityDetail: (text: Date, voice: Date) { lock.withLock { (_lastVoice, _lastVoice) } }
    var heardSomething: Bool { lock.withLock { _heardSomething } }
    var audioActivity: DictationEngine.AudioActivity {
        lock.withLock { .init(level: _audioLevel, lastBuffer: _lastAudioBuffer) }
    }

    func start(localeIDs: [String], mixLanguages: Bool, smartCleanup: Bool) async throws {
        try Task.checkCancellation()
        self.localeIDs = localeIDs
        self.mixLanguages = mixLanguages
        self.smartCleanup = smartCleanup
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw PhaedrusError("Microphone access denied. Allow it in System Settings → Privacy & Security → Microphone")
        }
        try Task.checkCancellation()

        if !model.isDownloaded() {
            lock.withLock { _phase = .download; _download = 0 }
            dlog("downloading open speech model")
            try await model.download { [weak self] f in self?.lock.withLock { self?._download = f } }
            lock.withLock { _download = nil }
        }
        try Task.checkCancellation()
        lock.withLock {
            _phase = .preparing
            samples = []
            samples.reserveCapacity(Int(Self.sampleRate) * 120)
            meter = VoiceMeter()
            _lastActivity = Date(); _lastVoice = Date()
            _heardSomething = false
            _audioLevel = 0
            _lastAudioBuffer = nil
        }
        // Load while recording: the first load compiles the model for this Mac and
        // takes several seconds, which shouldn't delay the microphone.
        let model = self.model
        loadTask = Task { try await model.load() }

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                         channels: 1, interleaved: false) else {
            throw PhaedrusError("No compatible audio format")
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0 else { throw PhaedrusError("No microphone input available") }
        guard let converter = AVAudioConverter(from: micFormat, to: format) else {
            throw PhaedrusError("Cannot convert microphone audio")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { [weak self] buf, _ in
            let cap = AVAudioFrameCount(Double(buf.frameLength) * format.sampleRate / micFormat.sampleRate) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
            // convert(to:error:withInputFrom:) calls the input block synchronously on this thread
            nonisolated(unsafe) var fed = false
            nonisolated(unsafe) let input = buf
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return input
            }
            self?.append(mic: buf, converted: out)
        }
        audioEngine = engine
        try Task.checkCancellation()
        try engine.start()
        lock.withLock { _phase = .running }
    }

    private func append(mic: AVAudioPCMBuffer, converted: AVAudioPCMBuffer) {
        lock.withLock {
            if let ch = converted.floatChannelData?[0], converted.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(converted.frameLength)))
            }
            guard let m = meter.measure(mic) else { return }
            _lastAudioBuffer = Date()
            _audioLevel = m.level
            if m.voice {
                _lastVoice = Date()
                _lastActivity = Date()
                _heardSomething = true
            }
        }
    }

    private func stopAudio() {
        if let e = audioEngine {
            e.stop()
            e.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
    }

    func stop(cancel: Bool) async throws -> DictationEngine.Outcome? {
        stopAudio()
        let recorded = lock.withLock { () -> [Float] in
            defer { samples = [] }
            return samples
        }
        let loading = loadTask
        loadTask = nil
        if cancel { loading?.cancel(); return nil }
        // Under half a second is a mis-tap, not speech.
        guard Double(recorded.count) >= Self.sampleRate / 2 else { return nil }
        try await loading?.value
        let heard = try await model.transcribe(recorded)
        dlog("open model: \(heard.text.count) chars, \(heard.words.count) timed words, confidence \(String(format: "%.2f", heard.confidence))")
        guard !heard.text.isEmpty else { return nil }
        return Self.outcome(heard, localeIDs: localeIDs, mixLanguages: mixLanguages, smartCleanup: smartCleanup)
    }

    /// The open model doesn't say which language it heard: the transcript is labelled
    /// with the selected languages, main one first, so the cleanup keeps them.
    static func outcome(_ heard: LocalTranscript, localeIDs: [String], mixLanguages: Bool,
                        smartCleanup: Bool) -> DictationEngine.Outcome {
        let ids = mixLanguages ? localeIDs : Array(localeIDs.prefix(1))
        let primaryID = ids.first ?? "en_US"
        let transcript = TranscriptMerger.Transcript(
            localeID: primaryID, text: heard.text,
            words: heard.words.map { .init(text: $0.text, start: $0.start, end: $0.end, confidence: $0.confidence) })
        let merged = TranscriptMerger.merge(primary: transcript, alternatives: [])
        let plan = smartCleanup ? CleanupPlan.make(fallback: merged, alternatives: [], localeIDs: ids) : nil
        let evidence = smartCleanup ? CleanupEvidence(draftWords: merged.tokens.map(\.word), recognitions: [transcript], openModel: true) : .none
        return .init(text: merged.text.isEmpty ? heard.text : merged.text, localeIDs: ids,
                     confidence: heard.confidence, cleanupPlan: plan, evidence: evidence)
    }

    func abort() async {
        stopAudio()
        loadTask?.cancel()
        loadTask = nil
        lock.withLock { samples = [] }
    }
}
