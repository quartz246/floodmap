import AVFoundation
import FirebaseAILogic

/// Spoken answers in a Gemini voice through Firebase AI Logic (Live API, audio out) when online;
/// Apple's system voice when offline or if Gemini gives no audio within 4 s. Same pattern as Dock (measured there:
/// session setup ~0.7 s, first audio ~1.4 s).
@MainActor
final class GeminiVoice {
    static let shared = GeminiVoice()
    static let modelName = "gemini-3.1-flash-live-preview"
    static let voiceName = "Charon"
    static let rate = 24_000.0
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!

    enum Source: String { case gemini = "GEMINI VOICE", system = "SYSTEM VOICE" }
    /// What spoke the last answer (shown under the answer in Ask).
    private(set) var lastSource: Source?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var wired = false
    private var gen = 0
    private var session: LiveSession?
    private var gotAudio = false
    private var gaveUp = false

    /// Speak `text`. `fallback` is called if Gemini can't (offline, error, no audio in 4 s).
    func say(_ text: String, fallback: @escaping @MainActor () -> Void) {
        stop()
        gen += 1
        let g = gen
        guard Cloud.enabled, Store.shared.online else {
            lastSource = .system; flog.notice("[Flood] voice source=system reason=offline"); fallback(); return
        }
        Task { await run(text, g, fallback) }
    }

    func stop() {
        gen += 1
        player.stop()
        if let s = session { session = nil; Task { await s.close() } }
    }

    private func run(_ text: String, _ g: Int, _ fallback: @escaping @MainActor () -> Void) async {
        let t0 = Date()
        gotAudio = false; gaveUp = false
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, g == self.gen, !self.gotAudio else { return }
            self.gaveUp = true
            flog.error("[Flood] voice gemini no audio in 4 s -> system voice")
            self.lastSource = .system
            if let s = self.session { self.session = nil; Task { await s.close() } }
            fallback()
        }
        defer { watchdog.cancel() }
        do {
            let model = Cloud.ai.liveModel(
                modelName: Self.modelName,
                generationConfig: LiveGenerationConfig(responseModalities: [.audio], speech: SpeechConfig(voiceName: Self.voiceName)),
                systemInstruction: ModelContent(role: "system", parts: "Read the user's text aloud exactly as written, calmly and clearly. Say nothing else.")
            )
            let s = try await model.connect()
            guard g == gen, !gaveUp else { await s.close(); return }
            session = s
            await s.sendContent(text, turnComplete: true)
            for try await msg in s.responses {
                guard g == gen, !gaveUp else { break }
                guard case .content(let c) = msg.payload else { continue }
                for part in c.modelTurn?.parts ?? [] {
                    guard let a = part as? InlineDataPart, a.mimeType.hasPrefix("audio"), !a.data.isEmpty, let buf = Self.pcm(a.data) else { continue }
                    if !gotAudio {
                        gotAudio = true
                        lastSource = .gemini
                        flog.notice("[Flood] voice source=gemini first_audio_ms=\(When.ms(since: t0)) voice=\(Self.voiceName, privacy: .public)")
                        startEngine()
                    }
                    player.scheduleBuffer(buf, completionHandler: nil)
                    if !player.isPlaying { player.play() }
                }
                if c.isTurnComplete { break }
            }
            if session === s { session = nil }
            await s.close()
        } catch {
            flog.error("[Flood] voice gemini failed after \(When.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public)")
            if g == gen && !gotAudio && !gaveUp { lastSource = .system; fallback() }
        }
    }

    private func startEngine() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? s.setActive(true)
        if !wired { engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: Self.format); wired = true }
        if !engine.isRunning { try? engine.start() }
    }

    /// Little-endian Int16 PCM at 24 kHz -> Float32 buffer.
    static func pcm(_ data: Data) -> AVAudioPCMBuffer? {
        let n = data.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        let dst = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            for k in 0..<n { dst[k] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: k * 2, as: Int16.self))) / 32768 }
        }
        return buf
    }
}
