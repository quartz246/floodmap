import SwiftUI
import AVFoundation
import Speech
import FoundationModels
import PhotosUI

struct ChatLine: Identifiable, Hashable {
    let id = UUID()
    let mine: Bool
    let text: String
    var source: AskSource? = nil
    var ms: Int? = nil
    var tools: [String] = []
    var model: String? = nil          // cloud model name at answer time (Remote Config model_cloud)
    var plan: PlanResult? = nil
    var photo: PhotoCheck? = nil
    var advice: AdviceResult? = nil
    var image: UIImage? = nil
    static func == (a: ChatLine, b: ChatLine) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// The conversation, shared so launch flags (FLOOD_DEMO_ASK / ASKS) can drive it.
@MainActor
@Observable
final class AskModel {
    static let shared = AskModel()
    private(set) var lines: [ChatLine] = []
    private(set) var busy = false
    /// Tools called so far for the question being answered (shown live under "Asking Gemini…").
    private(set) var liveTools: [String] = []
    private(set) var busyWhat = ""

    private func watchTools() -> Task<Void, Never> {
        liveTools = []
        return Task { @MainActor in
            while !Task.isCancelled { let t = ToolLog.shared.all; if t != liveTools { liveTools = t }; try? await Task.sleep(for: .milliseconds(120)) }
        }
    }

    /// Ask one question and wait for the answer. "@plan" and "@photo" (demo flags) run the plan and the demo photo.
    func ask(_ q: String, store: Store, mode: AskMode, speak: Bool) async {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        // "@map" / "@ask" (demo): switch tab, e.g. to show the route the answer just drew, then come back
        if text == "@map" || text == "@ask" {
            MapUI.shared.goTab = text == "@map" ? 0 : 2
            if text == "@map" { MapUI.shared.refitRoute(seconds: 1.0) }
            flog.notice("[Flood] demo tab \(text, privacy: .public)")
            try? await Task.sleep(for: .seconds(text == "@map" ? 5 : 1)); return
        }
        if text == "@advise" || text.lowercased() == "what should i do now?" { await advise(store: store, mode: mode); return }
        if text == "@plan" { await plan(store: store, mode: mode, speak: speak); return }
        if text == "@photo" { if let img = PhotoChecker.demoImage { await photo(img, store: store, speak: speak) } else { flog.error("[Flood] demo photo missing from bundle") }; return }
        guard !text.isEmpty, !busy else { return }
        lines.append(ChatLine(mine: true, text: text))
        busy = true; busyWhat = "ask"
        ToolLog.shared.reset()
        let watch = watchTools()
        let (answer, src, ms) = await Assistant.ask(text, store: store, mode: mode)
        watch.cancel()
        let tools = ToolLog.shared.all
        lines.append(ChatLine(mine: false, text: answer, source: src, ms: ms, tools: tools, model: src == .cloud ? Cloud.modelName : nil))
        busy = false
        let source = src == .cloud ? "cloud" : src == .onDevice ? "on-device" : "data-only"
        let flat = answer.replacingOccurrences(of: "\n", with: " ")
        flog.notice("[Flood] ask q=\(text, privacy: .public) source=\(source, privacy: .public) tools=[\(tools.joined(separator: ","), privacy: .public)] ms=\(ms) answer=\(flat, privacy: .public)")
    }

    /// "Make my plan": structured output (FloodPlan) from Gemini online, the on-device model offline.
    func plan(store: Store, mode: AskMode, speak: Bool) async {
        guard !busy else { return }
        lines.append(ChatLine(mine: true, text: "Make my plan"))
        busy = true; busyWhat = "plan"
        defer { busy = false }
        guard let made = await PlanMaker.make(store: store, mode: mode) else {
            lines.append(ChatLine(mine: false, text: "Could not make a plan on this phone right now. Ask a question instead.", source: .rules)); return
        }
        let (res, src, ms) = made
        let p = res.plan
        let said = "\(p.decision). \(p.why) Go to: \(p.goTo). " + p.steps.joined(separator: ". ")
        lines.append(ChatLine(mine: false, text: said, source: src, ms: ms, model: src == .cloud ? Cloud.modelName : nil, plan: res))
    }

    /// "What should I do now?": advice from the live feeds (alerts, gauges, forecast water) as structured output.
    /// `update`: the live data refreshed while the advice was on screen, so a new card is added without the question.
    func advise(store: Store, mode: AskMode, update: Bool = false) async {
        guard !busy else { return }
        if !update { lines.append(ChatLine(mine: true, text: "What should I do now?")) }
        busy = true; busyWhat = "advice"
        defer { busy = false }
        lastAdvice = Date()
        guard let made = await Adviser.make(store: store, mode: mode) else {
            lines.append(ChatLine(mine: false, text: "Could not get advice on this phone right now. Ask a question instead.", source: .rules)); return
        }
        let (res, src, ms) = made
        lines.append(ChatLine(mine: false, text: "\(res.advice.decision). \(res.advice.advice)", source: src, ms: ms, model: src == .cloud ? Cloud.modelName : nil, advice: res))
    }
    @ObservationIgnored var lastAdvice = Date.distantPast

    /// "Check a photo": Gemini reads the waterline in the photo (multimodal, JSON schema).
    func photo(_ img: UIImage, store: Store, speak: Bool) async {
        guard !busy else { return }
        lines.append(ChatLine(mine: true, text: "Check this photo", image: img))
        busy = true; busyWhat = "photo"
        defer { busy = false }
        // Online: Gemini. No network (or the on-device mode): the on-device model looks at the photo.
        let device = !store.online || !Cloud.enabled || UserDefaults.standard.string(forKey: "askMode") == AskMode.device.rawValue
        let result = device ? await PhotoChecker.checkOnDevice(img) : await PhotoChecker.check(img, store: store)
        switch result {
        case .success(let (pc, ms)):
            let said = pc.water_visible ? "About \(pc.depth_low_in == pc.depth_high_in ? "\(pc.depth_high_in)" : "\(pc.depth_low_in) to \(pc.depth_high_in)") inches. \(pc.summary) Walking: \(pc.walk == "ok" ? "OK" : pc.walk). Driving: \(pc.drive == "ok" ? "OK" : pc.drive)." : pc.summary
            lines.append(ChatLine(mine: false, text: said, source: device ? .onDevice : .cloud, ms: ms, model: device ? nil : Cloud.modelName, photo: pc))
        case .failure(let e):
            lines.append(ChatLine(mine: false, text: e.localizedDescription, source: .rules))
        }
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
    @FocusState private var typing: Bool
    @State private var pick: PhotosPickerItem?

    static let examples = ["What should I do now?", "How deep could it get here?", "Where's the nearest shelter?", "How do I get there safely?"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { sv in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ModelStrip(online: store.online)
                            if lines.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Image(systemName: "water.waves").font(.system(size: 44)).foregroundStyle(Theme.water)
                                    Text("Ask about flooding here").font(.title2.bold())
                                    Text("Answers use the data on this phone.")
                                        .font(.body).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 12)
                            }
                            ForEach(lines) { l in Bubble(line: l).id(l.id) }
                            if busy { Thinking(online: store.online, what: model.busyWhat, tools: model.liveTools).id("thinking") }
                        }
                        .padding(16)
                    }
                    .onChange(of: lines.count) { _, _ in if let last = lines.last { withAnimation { sv.scrollTo(last.id, anchor: .bottom) } } }
                    .onChange(of: busy) { _, b in if b { withAnimation { sv.scrollTo("thinking", anchor: .bottom) } } }
                }
                // 4 big suggestion chips (one style: card role; the one primary on this screen is the orange send/talk): a 2 x 2 grid before the first question, one scrolling row after
                if !lines.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Self.examples, id: \.self) { q in
                                Button { send(q) } label: {
                                    Text(q).font(.headline).padding(.horizontal, 16).frame(minHeight: 48)
                                        .background(Color.card, in: .capsule)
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
                    Button { makePlan() } label: {
                        Label("Make my plan", systemImage: "checklist").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.card, in: .capsule)
                    }.buttonStyle(.plain).disabled(busy)
                    PhotosPicker(selection: $pick, matching: .images) {
                        Label("Check a photo", systemImage: "camera.viewfinder").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.card, in: .capsule)
                    }.buttonStyle(.plain).disabled(busy)
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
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
                    Text(listener.error ?? (listener.transcript.isEmpty ? "Listening…" : listener.transcript)).font(.headline).foregroundStyle(listener.error == nil ? Theme.orange : .orange).padding(.bottom, 8)
                }
            }
            .background(Theme.bg)
            .navigationTitle("Ask")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Model", selection: $modeRaw) { ForEach(AskMode.allCases) { Text($0.label).tag($0.rawValue) } }
                    } label: { Image(systemName: "slider.horizontal.3").font(.title3) }
                }
            }
            .onAppear { listener.onFinal = { send($0) } }
            // the live feeds refreshed while advice is the latest answer: advise again on the new data (at most once a minute)
            .onChange(of: store.feedsAsOf) { _, _ in
                guard model.lines.last?.advice != nil, !busy, Date().timeIntervalSince(model.lastAdvice) > 60 else { return }
                let mode = AskMode(rawValue: modeRaw) ?? .auto
                Task { await model.advise(store: store, mode: mode, update: true) }
            }
            .onChange(of: pick) { _, item in
                guard let item else { return }
                pick = nil
                                Task {
                    guard let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) else { flog.error("[Flood] photo pick: no image"); return }
                    await model.photo(img, store: store, speak: false)
                }
            }
        }
    }

    func makePlan() {
        let mode = AskMode(rawValue: modeRaw) ?? .auto
        Task { await model.plan(store: store, mode: mode, speak: false) }
    }

    func send(_ q: String) {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        input = ""; typing = false
        let mode = AskMode(rawValue: modeRaw) ?? .auto
        Task { await model.ask(text, store: store, mode: mode, speak: false) }
    }
}

struct Bubble: View {
    let line: ChatLine
    var body: some View {
        if line.mine {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 6) {
                    if let img = line.image { Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 160).clipShape(.rect(cornerRadius: 12)) }
                    Text(line.text).font(.title3).foregroundStyle(Theme.text).textSelection(.enabled)
                }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Theme.orange, in: .rect(cornerRadius: 20))
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "water.waves").font(.headline).foregroundStyle(.black)
                        .frame(width: 30, height: 30).background(Theme.orange, in: .circle)
                    if let s = line.source { SourceBadge(source: s, ms: line.ms, model: line.model) }
                    Spacer()
                }
                if let a = line.advice {
                    AdviceCard(result: a)
                } else if let p = line.plan {
                    PlanCard(result: p)
                } else if let pc = line.photo {
                    PhotoCard(image: nil, check: pc)
                } else {
                    if let key = keyNumber(line.text) {
                        Text(key).font(.system(size: 40, weight: .heavy, design: .rounded)).foregroundStyle(Theme.orange)
                    }
                    Text(line.text).font(.title3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if !line.tools.isEmpty { ToolTrace(tools: line.tools, source: line.source) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.card, in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Theme.text.opacity(0.06), lineWidth: 1))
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
    var model: String? = nil
    var body: some View {
        let (icon, label, color): (String, String, Color) = switch source {
        case .cloud: ("cloud.fill", "\(model.map(Cloud.pretty) ?? "Gemini") · Firebase AI Logic", Theme.orange)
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
    @AppStorage("askMode") private var modeRaw = AskMode.auto.rawValue
    var body: some View {
        let device = modeRaw == AskMode.device.rawValue
        HStack(spacing: 8) {
            Image(systemName: device ? "iphone" : online ? "cloud.fill" : "antenna.radiowaves.left.and.right.slash").foregroundStyle(device ? Theme.safe : online ? Theme.orange : Theme.subtle)
            Text(device ? "On device · Firebase AI Logic · the offline path, chosen in settings" : online ? "Online · answers from Gemini via Firebase AI Logic" : "Offline · \(Assistant.modelStatus())")
                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        }
    }
}

/// Typing indicator that says who is thinking.
struct Thinking: View {
    let online: Bool
    var what = "ask"
    var tools: [String] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProgressView().tint(Theme.orange)
                Text(label).font(.headline).foregroundStyle(.secondary)
            }
            ForEach(Array(tools.enumerated()), id: \.offset) { _, t in
                Label("calling \(t)…", systemImage: "function").font(.subheadline.monospaced()).foregroundStyle(Theme.orange)
            }
        }
        .padding(14).background(Color.card, in: .rect(cornerRadius: 20))
    }
    var label: String {
        let cloud = online && UserDefaults.standard.string(forKey: "askMode") != AskMode.device.rawValue
        switch what {
        case "plan": return cloud ? "Gemini is writing your plan…" : "Writing your plan on device…"
        case "photo": return cloud ? "Gemini is reading the photo…" : "Reading the photo on device…"
        case "advice": return cloud ? "Gemini is reading the live updates…" : "Reading the saved updates on device…"
        default: return cloud ? "Asking Gemini…" : "Thinking on device…"
        }
    }
}

/// Hold to talk; release to send.
struct TalkButton: View {
    let listener: Listener
    @State private var pressing = false
    var body: some View {
        Image(systemName: listener.listening ? "waveform.circle.fill" : "mic.circle.fill")
            .font(.system(size: 72)).foregroundStyle(listener.listening ? Theme.sos : Theme.orange)
            .frame(minWidth: 80, minHeight: 80)
            .accessibilityLabel("Hold to talk")
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressing { pressing = true; listener.start() } }
                .onEnded { _ in pressing = false; listener.finish() })
    }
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
            guard await Self.speechAuthorized() else { error = "Speech recognition is off for HighGround in Settings."; return }
            guard await AVAudioApplication.requestRecordPermission() else { error = "Microphone is off for HighGround in Settings."; return }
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
