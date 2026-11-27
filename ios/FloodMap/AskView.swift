import SwiftUI
import AVFoundation
import Speech
import FoundationModels

struct ChatLine: Identifiable, Hashable {
    let id = UUID()
    let mine: Bool
    let text: String
    var source: AskSource? = nil
    var ms: Int? = nil
}

/// The conversation, shared so launch flags (FLOOD_DEMO_ASK / ASKS) can drive it.
@MainActor
@Observable
final class AskModel {
    static let shared = AskModel()
    private(set) var lines: [ChatLine] = []
    private(set) var busy = false

    /// Ask one question and wait for the answer.
    func ask(_ q: String, store: Store, mode: AskMode, speak: Bool) async {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        lines.append(ChatLine(mine: true, text: text))
        busy = true
        Speaker.shared.stop()
        let (answer, src, ms) = await Assistant.ask(text, store: store, mode: mode)
        let tools = ToolLog.shared.all
        lines.append(ChatLine(mine: false, text: answer, source: src, ms: ms))
        busy = false
        let source = src == .cloud ? "cloud" : src == .onDevice ? "on-device" : "data-only"
        let flat = answer.replacingOccurrences(of: "\n", with: " ")
        flog.notice("[Flood] ask q=\(text, privacy: .public) source=\(source, privacy: .public) tools=[\(tools.joined(separator: ","), privacy: .public)] ms=\(ms) answer=\(flat, privacy: .public)")
        if speak { Speaker.shared.say(answer) }
    }
}

/// Ask tab: typed questions, push-to-talk (on-device speech recognition), spoken answers.
struct AskView: View {
    let store: Store
    @State private var model = AskModel.shared
    @State private var input = ""
    private var lines: [ChatLine] { model.lines }
    private var busy: Bool { model.busy }
    @State private var listener = Listener.shared
    @AppStorage("askMode") private var modeRaw = AskMode.auto.rawValue
    @AppStorage("speakAnswers") private var speak = true
    @FocusState private var typing: Bool

    static let examples = ["Am I in a flood zone?", "How deep could it get here?", "Where's the nearest shelter?", "How do I get there safely?"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { sv in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ModelStrip(online: store.online)
                            if lines.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Image(systemName: "water.waves").font(.system(size: 44)).foregroundStyle(.cyan)
                                    Text("Ask about flooding where you are.").font(.title2.bold())
                                    Text("Every number comes from the flood data saved on this phone, so it works with no signal.")
                                        .font(.body).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 12)
                            }
                            ForEach(lines) { l in Bubble(line: l).id(l.id) }
                            if busy { Thinking(online: store.online).id("thinking") }
                        }
                        .padding(16)
                    }
                    .onChange(of: lines.count) { _, _ in if let last = lines.last { withAnimation { sv.scrollTo(last.id, anchor: .bottom) } } }
                    .onChange(of: busy) { _, b in if b { withAnimation { sv.scrollTo("thinking", anchor: .bottom) } } }
                }
                // 4 big suggestion chips: a 2 x 2 grid before the first question, one scrolling row after
                if !lines.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Self.examples, id: \.self) { q in
                                Button { send(q) } label: {
                                    Text(q).font(.headline).padding(.horizontal, 16).frame(minHeight: 48)
                                        .background(Color.card, in: .capsule).overlay(Capsule().stroke(Color.cyan.opacity(0.5), lineWidth: 1))
                                }
                                .buttonStyle(.plain).disabled(busy)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.vertical, 6)
                } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(Self.examples, id: \.self) { q in
                        Button { send(q) } label: {
                            Text(q).font(.headline).multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 56).padding(.horizontal, 6)
                                .background(Color.card, in: .rect(cornerRadius: 14)).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(busy)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                }
                HStack(spacing: 10) {
                    TextField("Type a question", text: $input, axis: .vertical)
                        .font(.title3).lineLimit(1...3).focused($typing)
                        .padding(12).background(Color.card, in: .rect(cornerRadius: 14))
                        .submitLabel(.send).onSubmit { send(input) }
                    if !input.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button { send(input) } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 44)) }.disabled(busy)
                    } else {
                        TalkButton(listener: listener)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 10)
                if listener.listening || listener.error != nil {
                    Text(listener.error ?? (listener.transcript.isEmpty ? "Listening…" : listener.transcript)).font(.headline).foregroundStyle(listener.error == nil ? .cyan : .orange).padding(.bottom, 8)
                }
            }
            .navigationTitle("Ask")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Model", selection: $modeRaw) { ForEach(AskMode.allCases) { Text($0.label).tag($0.rawValue) } }
                        Toggle("Speak answers", isOn: $speak)
                    } label: { Image(systemName: "slider.horizontal.3").font(.title3) }
                }
            }
            .onAppear { listener.onFinal = { send($0) } }
        }
    }

    func send(_ q: String) {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        input = ""; typing = false
        let mode = AskMode(rawValue: modeRaw) ?? .auto, sp = speak
        Task { await model.ask(text, store: store, mode: mode, speak: sp) }
    }
}

struct Bubble: View {
    let line: ChatLine
    var body: some View {
        if line.mine {
            HStack {
                Spacer(minLength: 48)
                Text(line.text).font(.title3).foregroundStyle(.white).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Color.blue, in: .rect(cornerRadius: 20))
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "water.waves").font(.headline).foregroundStyle(.black)
                        .frame(width: 30, height: 30).background(Color.cyan, in: .circle)
                    if let s = line.source { SourceBadge(source: s, ms: line.ms) }
                    Spacer()
                    Button { Speaker.shared.say(line.text) } label: {
                        Image(systemName: "speaker.wave.2.fill").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Read aloud")
                }
                if let key = keyNumber(line.text) {
                    Text(key).font(.system(size: 40, weight: .heavy, design: .rounded)).foregroundStyle(.cyan)
                }
                Text(line.text).font(.title3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.card, in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.08), lineWidth: 1))
        }
    }

    /// The first number with a unit ("4.5 ft", "0.88 mi", "2 min") as the headline of the answer.
    func keyNumber(_ s: String) -> String? {
        guard let r = s.range(of: #"\d+(\.\d+)?\s?(ft|in|mi|min)\b"#, options: .regularExpression) else { return nil }
        return String(s[r])
    }
}

/// Where the answer came from, in words a judge or a stressed user can read at a glance.
struct SourceBadge: View {
    let source: AskSource
    let ms: Int?
    var body: some View {
        let (icon, label, color): (String, String, Color) = switch source {
        case .cloud: ("cloud.fill", "Gemini · Firebase AI Logic", .blue)
        case .onDevice: ("iphone", "On device · Firebase AI Logic", .green)
        case .rules: ("internaldrive", "Saved data only", .gray)
        }
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(label)
            if let ms { Text(String(format: "· %.1f s", Double(ms) / 1000)).monospacedDigit() }
        }
        .font(.caption.weight(.bold)).foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 5).background(color, in: .capsule)
    }
}

/// Which brain will answer right now: Gemini through Firebase when online, Apple's model on this iPhone otherwise.
struct ModelStrip: View {
    let online: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: online ? "cloud.fill" : "airplane").foregroundStyle(online ? .blue : .orange)
            Text(online ? "Online · answers from Gemini via Firebase AI Logic" : "Offline · \(Assistant.modelStatus())")
                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        }
    }
}

/// Typing indicator that says who is thinking.
struct Thinking: View {
    let online: Bool
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().tint(.cyan)
            Text(online ? "Asking Gemini…" : "Thinking on device…").font(.headline).foregroundStyle(.secondary)
        }
        .padding(14).background(Color.card, in: .rect(cornerRadius: 20))
    }
}

/// Hold to talk; release to send.
struct TalkButton: View {
    let listener: Listener
    @State private var pressing = false
    var body: some View {
        Image(systemName: listener.listening ? "waveform.circle.fill" : "mic.circle.fill")
            .font(.system(size: 72)).foregroundStyle(listener.listening ? .red : .blue)
            .frame(minWidth: 80, minHeight: 80)
            .accessibilityLabel("Hold to talk")
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressing { pressing = true; Speaker.shared.stop(); listener.start() } }
                .onEnded { _ in pressing = false; listener.finish() })
    }
}

// MARK: - Voice out

@MainActor
final class Speaker {
    static let shared = Speaker()
    private let synth = AVSpeechSynthesizer()
    /// Gemini voice through Firebase AI Logic when online; Apple's system voice offline or on failure.
    func say(_ text: String) {
        GeminiVoice.shared.say(text) { [weak self] in self?.system(text) }
    }
    private func system(_ text: String) {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? s.setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
        flog.notice("[Flood] speak system voice chars=\(text.count)")
    }
    func stop() { GeminiVoice.shared.stop(); synth.stopSpeaking(at: .immediate) }
}

// MARK: - Voice in (on-device speech recognition when the iPhone supports it, so it works offline)

@MainActor
@Observable
final class Listener {
    static let shared = Listener()
    private(set) var listening = false
    private(set) var transcript = ""
    var error: String?
    @ObservationIgnored var onFinal: ((String) -> Void)?
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private var t0 = Date()
    @ObservationIgnored private var wantStop = false
    private(set) var onDevice = false

    func start() {
        guard !listening else { return }
        error = nil; transcript = ""; wantStop = false
        Task {
            guard await Self.speechAuthorized() else { error = "Speech recognition is off for Flood Map in Settings."; return }
            guard await AVAudioApplication.requestRecordPermission() else { error = "Microphone is off for Flood Map in Settings."; return }
            guard let recognizer, recognizer.isAvailable || recognizer.supportsOnDeviceRecognition else { error = "Speech recognition is not available right now."; return }
            if wantStop { return }
            do { try begin(recognizer) } catch {
                self.error = "Could not start the microphone."
                flog.error("[Flood] voice start failed: \(String(reflecting: error), privacy: .public)")
                teardown()
            }
        }
    }

    private func begin(_ recognizer: SFSpeechRecognizer) throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
        try s.setActive(true, options: .notifyOthersOnDeactivation)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        onDevice = recognizer.supportsOnDeviceRecognition
        if onDevice { req.requiresOnDeviceRecognition = true }
        req.contextualStrings = ["flood zone", "shelter", "Manville", "Hoboken", "Ocean City", "Eastwick", "Manayunk", "Raritan", "Passaic", "Schuylkill"]
        request = req
        Self.tap(engine.inputNode, req)
        engine.prepare()
        try engine.start()
        listening = true; t0 = Date()
        flog.notice("[Flood] voice listen start on_device=\(self.onDevice)")
        task = Self.recognize(recognizer, req) { [weak self] text, final, failed in
            guard let self else { return }
            if let text { self.transcript = text }
            if (final || failed) && self.listening && self.wantStop { self.deliver() }
        }
    }

    /// Finger lifted: stop the mic and wait briefly for the final transcript.
    func finish() {
        wantStop = true
        guard listening else { return }
        request?.endAudio()
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        Task { try? await Task.sleep(for: .milliseconds(700)); if self.listening { self.deliver() } }
    }

    private func deliver() {
        guard listening else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        flog.notice("[Flood] voice heard in \(When.ms(since: self.t0)) ms on_device=\(self.onDevice) chars=\(text.count)")
        teardown()
        if !text.isEmpty { onFinal?(text) } else { error = "Didn't catch that. Hold the mic and speak." }
    }

    private func teardown() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        listening = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    nonisolated private static func tap(_ input: AVAudioInputNode, _ req: SFSpeechAudioBufferRecognitionRequest) {
        let fmt = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        nonisolated(unsafe) let r = req
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in r.append(buf) }
    }

    nonisolated private static func recognize(_ r: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ update: @escaping @Sendable @MainActor (String?, Bool, Bool) -> Void) -> SFSpeechRecognitionTask {
        r.recognitionTask(with: req) { result, err in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            let failed = err != nil
            Task { @MainActor in update(text, final, failed) }
        }
    }

    nonisolated private static func speechAuthorized() async -> Bool {
        let s: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        return s == .authorized
    }
}
