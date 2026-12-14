// Hearsay: a small Mac app that turns recordings into text, on whisper.cpp (whisper-cli).
// By Grimm. Pick audio files, pick where the transcripts go, hit Transcribe.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications
import AVFoundation

// MARK: - App

@main
struct HearsayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window("Hearsay", id: "main") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) { AboutMenuButton() }
        }

        Window("About Hearsay", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}

struct AboutMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("About Hearsay") { openWindow(id: "about") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Paths & tools

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let defaultOutput = home.appendingPathComponent("Documents/Transcripts", isDirectory: true)
    /// Models live in the app's own storage, out of the user's way:
    /// ~/Library/Application Support/Hearsay/Models
    static let modelsDir: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("Hearsay/Models", isDirectory: true)
    }()

    /// Where models lived before Hearsay kept its own (pre-release builds).
    private static let legacyModelsDir = home.appendingPathComponent("whisper-models", isDirectory: true)

    static func models() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "bin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// One-time move from ~/whisper-models into the app's storage. Same disk, so it's a rename,
    /// not a copy. The old folder is removed only if nothing else is left in it.
    static func migrateLegacyModels() {
        let fm = FileManager.default
        guard let old = try? fm.contentsOfDirectory(at: legacyModelsDir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return }
        try? fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        for file in old where file.pathExtension.lowercased() == "bin" {
            let target = modelsDir.appendingPathComponent(file.lastPathComponent)
            if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: file, to: target) }
        }
        let left = (try? fm.contentsOfDirectory(at: legacyModelsDir, includingPropertiesForKeys: nil,
                                                options: [.skipsHiddenFiles])) ?? []
        if left.isEmpty { try? fm.removeItem(at: legacyModelsDir) }
    }

    static func modelName(_ url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        if name.hasPrefix("ggml-") { name.removeFirst(5) }
        return name
    }

    static func abbreviate(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

enum Tools {
    /// Finds a command-line tool: the copy inside the app first (whisper-cli ships in
    /// Contents/MacOS), then Homebrew's. Apps opened from Finder don't get your shell's PATH,
    /// so check the usual Homebrew spots, then ask a login shell.
    static func find(_ name: String) -> URL? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: name),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let candidates = [
            Paths.home.appendingPathComponent(".homebrew/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        do { try shell.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }
}

// MARK: - Model

struct AudioItem: Identifiable {
    enum Status: Equatable {
        case waiting
        case running(Double)
        case done(URL)
        case failed(String)
    }

    let id = UUID()
    let url: URL
    var status: Status = .waiting

    var isDone: Bool { if case .done = status { return true }; return false }
    var isFailed: Bool { if case .failed = status { return true }; return false }
}

struct TxError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Collects a process's stderr, splits it into lines, keeps the last few for error messages.
final class LineTail: @unchecked Sendable {
    private var buffer = ""
    private var lines: [String] = []
    private let lock = NSLock()

    func feed(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        buffer += String(decoding: data, as: UTF8.self)
        var parts = buffer.components(separatedBy: CharacterSet.newlines)
        buffer = parts.removeLast()
        let complete = parts.filter { !$0.isEmpty }
        lines.append(contentsOf: complete)
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
        return complete
    }

    var errorLine: String? {
        lock.lock(); defer { lock.unlock() }
        let all = lines + (buffer.isEmpty ? [] : [buffer])
        return all.last { $0.localizedCaseInsensitiveContains("error") } ?? all.last
    }
}

@MainActor
final class Transcriber: ObservableObject {
    @Published var items: [AudioItem] = []
    @Published var isRunning = false
    @Published var alert: String?
    /// What the animation shows for the file being transcribed right now.
    @Published var live = LiveState()

    private var current: Process?
    /// The in-app conversion to WAV, so Stop can cancel it.
    private var converting: Task<Void, Error>?
    private var cancelled = false

    /// whisper-cli reads these directly; anything else is converted to WAV first
    /// (AVFoundation, or ffmpeg for what AVFoundation can't read).
    private static let nativeFormats: Set<String> = ["wav", "mp3", "flac"]
    private static let extraExtensions: Set<String> = ["opus", "ogg", "oga", "amr", "3gp", "webm"]

    static var allowedTypes: [UTType] {
        [.audiovisualContent] + extraExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    var hasPending: Bool { items.contains { !$0.isDone } }

    var currentItem: AudioItem? {
        items.first { if case .running = $0.status { return true }; return false }
    }

    var currentProgress: Double {
        if case .running(let p)? = currentItem?.status { return p }
        return 0
    }

    var positionText: String {
        guard let current = currentItem,
              let index = items.firstIndex(where: { $0.id == current.id }) else { return "" }
        return "File \(index + 1) of \(items.count)"
    }

    var summary: String {
        let total = items.count
        guard total > 0 else { return "Add some audio to get started" }
        let done = items.filter(\.isDone).count
        let failed = items.filter(\.isFailed).count
        if isRunning { return "Transcribing… \(done) of \(total) done" }
        var text = "\(done) of \(total) done"
        if failed > 0 { text += " · \(failed) failed" }
        return text
    }

    // MARK: Files

    func add(_ urls: [URL]) {
        var expanded: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let kids = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                expanded += kids.sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else {
                expanded.append(url)
            }
        }
        for url in expanded where Self.isMedia(url) {
            let path = url.standardizedFileURL.path
            if !items.contains(where: { $0.url.standardizedFileURL.path == path }) {
                items.append(AudioItem(url: url))
            }
        }
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    static func isMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if extraExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    // MARK: Running

    func run(model: URL, outputDir: URL, language: String, format: String) {
        guard let whisper = Tools.find("whisper-cli") else {
            alert = "Couldn't find whisper-cli. Install it with:\n\nbrew install whisper-cpp"
            return
        }
        let ffmpeg = Tools.find("ffmpeg")
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            alert = "Couldn't create the output folder:\n\(error.localizedDescription)"
            return
        }

        isRunning = true
        cancelled = false
        let queue = items.filter { !$0.isDone }.map(\.id)
        Notifier.requestPermission()

        Task {
            defer {
                isRunning = false
                if !cancelled {
                    let batch = items.filter { queue.contains($0.id) }
                    Notifier.finished(done: batch.filter(\.isDone).count,
                                      failed: batch.filter(\.isFailed).count)
                }
            }
            for id in queue {
                if cancelled { break }
                guard let item = items.first(where: { $0.id == id }) else { continue }
                setStatus(id, .running(0))
                do {
                    let output = try await transcribe(
                        item.url, id: id, whisper: whisper, ffmpeg: ffmpeg,
                        model: model, outputDir: outputDir, language: language, format: format)
                    setStatus(id, .done(output))
                } catch {
                    setStatus(id, cancelled ? .waiting : .failed(error.localizedDescription))
                }
            }
        }
    }

    func cancel() {
        cancelled = true
        converting?.cancel()
        current?.terminate()
    }

    private func setStatus(_ id: UUID, _ status: AudioItem.Status) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].status = status
        }
    }

    /// Progress only ever moves forward (it comes from two sources: -pp and segment timestamps).
    private func setProgress(_ id: UUID, _ value: Double) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .running(let old) = items[index].status, value > old else { return }
        items[index].status = .running(min(value, 0.999))
    }

    private func addSegment(_ id: UUID, end: Double, text: String) {
        guard currentItem?.id == id else { return }
        live.heardUntil = max(live.heardUntil, end)
        if live.duration > 0 { setProgress(id, live.heardUntil / live.duration) }

        let isNoise = (text.hasPrefix("[") && text.hasSuffix("]"))
            || (text.hasPrefix("(") && text.hasSuffix(")"))
        guard !text.isEmpty, !isNoise else { return }
        live.segments.append(LiveSegment(id: live.nextSegmentID, text: text, arrived: Date()))
        live.nextSegmentID += 1
        if live.segments.count > 8 { live.segments.removeFirst(live.segments.count - 8) }
    }

    private func transcribe(_ source: URL, id: UUID, whisper: URL, ffmpeg: URL?, model: URL,
                            outputDir: URL, language: String, format: String) async throws -> URL {
        var input = source
        var tempWav: URL? = nil
        defer { if let tempWav { try? FileManager.default.removeItem(at: tempWav) } }

        let ext = source.pathExtension.lowercased()
        if !Self.nativeFormats.contains(ext) {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".wav")
            tempWav = tmp
            // AVFoundation first (no extra install); ffmpeg only for what it can't read (OGG, Opus, WebM…).
            let job = Task.detached(priority: .userInitiated) {
                try await AudioConverter.toWav(source, tmp)
            }
            converting = job
            do {
                try await job.value
                converting = nil
            } catch {
                converting = nil
                if cancelled { throw TxError("Stopped") }
                if error is AudioConverter.NoAudioTrack { throw error }
                guard let ffmpeg else {
                    throw TxError(".\(ext) files need ffmpeg. Install it with: brew install ffmpeg")
                }
                try await runProcess(ffmpeg, ["-y", "-loglevel", "error", "-i", source.path,
                                              "-ar", "16000", "-ac", "1", tmp.path]) { _ in }
            }
            if cancelled { throw TxError("Stopped") }
            input = tmp
        }

        // Load the real waveform in the background for the animation.
        live = LiveState()
        let waveformSource = input
        let bucketsPerSecond = live.bucketsPerSecond
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let envelope = AudioEnvelope.load(waveformSource, bucketsPerSecond: bucketsPerSecond) else { return }
            await MainActor.run {
                guard let self, self.currentItem?.id == id else { return }
                self.live.levels = envelope.levels
                self.live.duration = envelope.duration
            }
        }

        let base = Self.uniqueBase(in: outputDir,
                                   name: source.deletingPathExtension().lastPathComponent,
                                   ext: format)
        let output = base.appendingPathExtension(format)
        let threads = min(ProcessInfo.processInfo.activeProcessorCount, 8)

        let tail = try await runProcess(whisper, [
            "-m", model.path,
            "-f", input.path,
            "-l", language,
            "-t", String(threads),
            "-pp",
            "-o\(format)",
            "-of", base.path,
        ], onOut: { [weak self] line in
            // stdout: each finished segment, e.g. "[00:00:04.000 --> 00:00:07.500]  some words"
            guard let segment = Transcriber.parseSegment(line) else { return }
            Task { @MainActor in self?.addSegment(id, end: segment.end, text: segment.text) }
        }) { [weak self] line in
            // stderr: "auto-detected language: ro (p = 0.97)"
            if let range = line.range(of: "auto-detected language:") {
                let code = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    .split(separator: " ").first.map(String.init) ?? ""
                Task { @MainActor in
                    guard let self, self.currentItem?.id == id, !code.isEmpty else { return }
                    self.live.detectedLanguage = code
                }
                return
            }
            // stderr: "whisper_print_progress_callback: progress =  40%"
            guard let range = line.range(of: "progress =") else { return }
            let digits = line[range.upperBound...].filter(\.isNumber)
            guard let percent = Double(digits) else { return }
            Task { @MainActor in self?.setProgress(id, percent / 100) }
        }

        // whisper-cli can exit cleanly without writing anything (e.g. unreadable audio).
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw TxError(tail.errorLine ?? "whisper-cli finished without writing a transcript")
        }
        return output
    }

    nonisolated static func parseSegment(_ raw: String) -> (end: Double, text: String)? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["),
              let arrow = line.range(of: "-->"),
              let close = line.range(of: "]", range: arrow.upperBound..<line.endIndex) else { return nil }
        let stamp = line[arrow.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
        var seconds = 0.0
        for part in stamp.split(separator: ":") { seconds = seconds * 60 + (Double(part) ?? 0) }
        let text = line[close.upperBound...].trimmingCharacters(in: .whitespaces)
        return (seconds, text)
    }

    /// "note" -> "note", or "note (2)" if note.txt already exists, so nothing gets overwritten.
    private static func uniqueBase(in dir: URL, name: String, ext: String) -> URL {
        var base = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: base.appendingPathExtension(ext).path) {
            base = dir.appendingPathComponent("\(name) (\(n))")
            n += 1
        }
        return base
    }

    @discardableResult
    private func runProcess(_ executable: URL, _ args: [String],
                            onOut: ((String) -> Void)? = nil,
                            onLine: @escaping (String) -> Void) async throws -> LineTail {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        let outPipe = Pipe()
        if let onOut {
            let outLines = LineTail()
            process.standardOutput = outPipe
            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { return }
                for line in outLines.feed(data) { onOut(line) }
            }
        } else {
            process.standardOutput = FileHandle.nullDevice
        }
        let pipe = Pipe()
        process.standardError = pipe

        let tail = LineTail()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            for line in tail.feed(data) { onLine(line) }
        }

        current = process
        defer { current = nil }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { finished in
                pipe.fileHandleForReading.readabilityHandler = nil
                outPipe.fileHandleForReading.readabilityHandler = nil
                if finished.terminationReason == .uncaughtSignal {
                    cont.resume(throwing: TxError("Stopped"))
                } else if finished.terminationStatus != 0 {
                    cont.resume(throwing: TxError(tail.errorLine
                        ?? "\(executable.lastPathComponent) exited with code \(finished.terminationStatus)"))
                } else {
                    cont.resume()
                }
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                cont.resume(throwing: error)
            }
        }
        return tail
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var tx = Transcriber()
    @StateObject private var modelStore = ModelStore()
    @State private var showModels = false
    /// The folder every launch starts with. Set from the Default menu.
    @AppStorage("defaultOutputPath") private var defaultPath = Paths.defaultOutput.path
    /// The folder for this session. Starts at the default; Change… only affects this run.
    @State private var outputPath = UserDefaults.standard.string(forKey: "defaultOutputPath")
        ?? Paths.defaultOutput.path
    @AppStorage("language") private var language = "auto"
    @AppStorage("recentLanguages") private var recentRaw = ""
    @AppStorage("format") private var format = "txt"
    @AppStorage("modelPath") private var modelPath = ""
    @State private var models: [URL] = []
    @State private var dropTargeted = false
    @State private var preview: PreviewFile?

    private var outputURL: URL { URL(fileURLWithPath: outputPath, isDirectory: true) }
    private var modelExists: Bool { !modelPath.isEmpty && FileManager.default.fileExists(atPath: modelPath) }

    private var modelChoices: [URL] {
        var list = models
        if modelExists, !list.contains(where: { $0.path == modelPath }) {
            list.append(URL(fileURLWithPath: modelPath))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            filesSection
            Divider()
            settingsGrid
            Divider()
            footer
        }
        .padding(20)
        .frame(minWidth: 580, minHeight: 620)
        .tint(GrimmColor.red)
        .sheet(isPresented: $showModels) {
            ModelsSheet(store: modelStore, onChooseFile: chooseModel, selected: modelPath)
        }
        .onChange(of: modelStore.changes) { _ in loadModels() }
        .onAppear(perform: loadModels)
        .sheet(item: $preview) { file in
            TranscriptPreview(url: file.url)
        }
        .alert("Something's missing",
               isPresented: Binding(get: { tx.alert != nil }, set: { if !$0 { tx.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(tx.alert ?? "")
        }
    }

    // MARK: Files

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Files").font(.headline)
                Spacer()
                if !tx.items.isEmpty && !tx.isRunning {
                    Button("Clear") { tx.items.removeAll() }
                }
                Button("Add Files…", action: chooseFiles)
                    .disabled(tx.isRunning)
            }

            if tx.isRunning {
                TranscribingBanner(fileName: tx.currentItem?.url.lastPathComponent ?? "Starting…",
                                   fileKey: tx.currentItem?.id,
                                   progress: tx.currentProgress,
                                   position: tx.positionText,
                                   live: tx.live)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Group {
                if tx.items.isEmpty {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.5))
                        .overlay {
                            VStack(spacing: 10) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 34))
                                    .foregroundStyle(.secondary)
                                Text("Drop audio files or a folder here")
                                    .foregroundStyle(.secondary)
                                Button("Choose Files…", action: chooseFiles)
                            }
                        }
                } else {
                    List {
                        ForEach(tx.items) { item in
                            FileRow(item: item,
                                    canRemove: !tx.isRunning,
                                    onRemove: { tx.remove(item.id) },
                                    onOpen: { preview = PreviewFile(url: $0) })
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .overlay {
                        if dropTargeted {
                            RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        }
        .animation(.easeInOut(duration: 0.35), value: tx.isRunning)
    }

    // MARK: Settings

    private var settingsGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                Text("Save to").gridColumnAlignment(.trailing)
                HStack {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(Paths.abbreviate(outputPath))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(outputPath)
                    if outputPath == defaultPath {
                        Text("default")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Spacer()
                    Button("Change…", action: chooseOutput)
                    defaultMenu
                }
            }
            GridRow {
                Text("Language")
                languageMenu
            }
            GridRow {
                Text("Format")
                Picker("Format", selection: $format) {
                    Text("Text").tag("txt")
                    Text("Subtitles (SRT)").tag("srt")
                    Text("WebVTT").tag("vtt")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                Text("Model")
                HStack {
                    if modelChoices.isEmpty {
                        Text("No models yet").foregroundStyle(.secondary)
                    } else {
                        Picker("Model", selection: $modelPath) {
                            ForEach(modelChoices, id: \.path) { model in
                                Text(Paths.modelName(model)).tag(model.path)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Button("Models…") { showModels = true }
                }
            }
        }
        .disabled(tx.isRunning)
    }

    // MARK: Language

    /// Auto-detect, then the languages you've used recently, then every language Whisper knows.
    /// Typing in the open menu jumps to a language.
    private var languageMenu: some View {
        Menu(Languages.name(language)) {
            Toggle("Auto-detect", isOn: languageBinding("auto"))
            if !recentLanguages.isEmpty {
                Section("Recent") {
                    ForEach(recentLanguages, id: \.self) { code in
                        Toggle(Languages.menuTitle(code), isOn: languageBinding(code))
                    }
                }
            }
            Section("All languages") {
                ForEach(Languages.sortedCodes, id: \.self) { code in
                    Toggle(Languages.menuTitle(code), isOn: languageBinding(code))
                }
            }
        }
        .fixedSize()
    }

    private var recentLanguages: [String] {
        recentRaw.split(separator: ",").map(String.init).filter { Languages.isKnown($0) }
    }

    private func languageBinding(_ code: String) -> Binding<Bool> {
        Binding(get: { language == code }, set: { on in if on { selectLanguage(code) } })
    }

    private func selectLanguage(_ code: String) {
        language = code
        guard code != "auto" else { return }
        var list = recentLanguages.filter { $0 != code }
        list.insert(code, at: 0)
        recentRaw = list.prefix(4).joined(separator: ",")
    }

    private var defaultMenu: some View {
        Menu("Default") {
            Button("Use Default (\(Paths.abbreviate(defaultPath)))") { outputPath = defaultPath }
                .disabled(outputPath == defaultPath)
            Button("Make This Folder the Default") { defaultPath = outputPath }
                .disabled(outputPath == defaultPath)
            Divider()
            Button("Choose Default Folder…") {
                if let url = pickFolder(title: "Choose the default folder for transcripts", startAt: defaultPath) {
                    defaultPath = url.path
                    outputPath = url.path
                }
            }
            Button("Reset Default to \(Paths.abbreviate(Paths.defaultOutput.path))") {
                defaultPath = Paths.defaultOutput.path
                outputPath = defaultPath
            }
            .disabled(defaultPath == Paths.defaultOutput.path)
        }
        .fixedSize()
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(tx.summary).foregroundStyle(.secondary).font(.callout)
            Spacer()
            Button("Open Folder", action: openOutput)
            if tx.isRunning {
                Button("Stop") { tx.cancel() }
            } else {
                Button("Transcribe") {
                    tx.run(model: URL(fileURLWithPath: modelPath), outputDir: outputURL,
                           language: language, format: format)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!tx.hasPending || !modelExists)
            }
        }
    }

    // MARK: Actions

    private func loadModels() {
        Paths.migrateLegacyModels()
        models = Paths.models()
        if !modelExists {
            let preferred = models.first { $0.lastPathComponent.contains("large-v3-turbo") } ?? models.first
            modelPath = preferred?.path ?? ""
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Choose audio files"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Transcriber.allowedTypes
        if panel.runModal() == .OK { tx.add(panel.urls) }
    }

    private func chooseOutput() {
        if let url = pickFolder(title: "Choose where transcripts go", startAt: outputPath) {
            outputPath = url.path
        }
    }

    private func pickFolder(title: String, startAt path: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Use This Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.fileExists(atPath: path)
            ? URL(fileURLWithPath: path, isDirectory: true) : Paths.home
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Copies a model file the user already has into the app's storage, then selects it.
    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.title = "Add a whisper.cpp model (.bin)"
        panel.prompt = "Add"
        panel.allowedContentTypes = [UTType(filenameExtension: "bin") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        modelStore.importFile(url) { added in
            if let added { modelPath = added.path }
        }
    }

    private func openOutput() {
        try? FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputURL)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !tx.isRunning else { return false }
        let transcriber = tx
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in transcriber.add([url]) }
            }
        }
        return true
    }
}

struct FileRow: View {
    let item: AudioItem
    let canRemove: Bool
    let onRemove: () -> Void
    let onOpen: (URL) -> Void

    private var output: URL? {
        if case .done(let url) = item.status { return url }
        return nil
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if case .failed(let message) = item.status {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(GrimmColor.redText)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            status
            if canRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove from list")
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if let output = output { onOpen(output) } }
        .contextMenu {
            if let output = output {
                Button("Preview") { onOpen(output) }
                Button("Copy Transcript") { TranscriptFile.copy(TranscriptFile.read(output)) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch item.status {
        case .waiting:
            Text("Waiting").font(.callout).foregroundStyle(.secondary)
        case .running(let progress):
            AsciiBar(value: progress)
        case .done(let url):
            Button {
                onOpen(url)
            } label: {
                Label("View", systemImage: "checkmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
            .help("Preview transcript")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(GrimmColor.redText)
        }
    }
}

// MARK: - Transcript preview

struct PreviewFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

enum TranscriptFile {
    /// Reads a transcript. Plain-text output has one segment per line with a leading
    /// space; tidy that up so it reads (and pastes) cleanly.
    static func read(_ url: URL) -> String {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return "Couldn't read \(url.lastPathComponent)."
        }
        guard url.pathExtension.lowercased() == "txt" else { return raw }
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct TranscriptPreview: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var copied = false

    private var isPlainText: Bool { url.pathExtension.lowercased() == "txt" }
    private var wordCount: Int { text.split(whereSeparator: \.isWhitespace).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(url.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isPlainText {
                    Text("\(wordCount) words").font(.callout).foregroundStyle(.secondary)
                }
            }

            ScrollView {
                Text(text.isEmpty ? "(empty transcript)" : text)
                    .font(isPlainText ? .body : .system(.body, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(
                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2))
            )

            HStack {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    TranscriptFile.copy(text)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 70)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 420, idealHeight: 520)
        .onAppear { text = TranscriptFile.read(url) }
    }
}

// MARK: - Finish notification

@MainActor
enum Notifier {
    private static var asked = false

    static func requestPermission() {
        guard !asked else { return }
        asked = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func finished(done: Int, failed: Int) {
        guard done + failed > 0 else { return }
        NSSound(named: "Glass")?.play()

        // You're looking at the window already: the chime is enough.
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)

        let content = UNMutableNotificationContent()
        content.title = failed == 0 ? "Transcription finished" : "Transcription finished with errors"
        var body = done == 1 ? "1 file done" : "\(done) files done"
        if failed > 0 { body += ", \(failed) failed" }
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Live transcription data

struct LiveSegment: Identifiable, Equatable {
    let id: Int
    let text: String
    let arrived: Date
}

struct LiveState: Equatable {
    /// Loudness of the file, 0...1, one value per bucket. Empty until loaded (or if unreadable).
    var levels: [Float] = []
    var bucketsPerSecond = 12.0
    var duration = 0.0
    var segments: [LiveSegment] = []
    var heardUntil = 0.0
    var nextSegmentID = 0
    /// Set when Whisper auto-detects the language ("ro", "en", …).
    var detectedLanguage: String?
}

enum AudioEnvelope {
    /// Decodes the file and returns its loudness curve (RMS per bucket, normalised).
    static func load(_ url: URL, bucketsPerSecond: Double) -> (duration: Double, levels: [Float])? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let total = file.length
        guard total > 0, sampleRate > 0 else { return nil }

        let perBucket = max(1, Int(sampleRate / bucketsPerSecond))
        let chunk = AVAudioFrameCount(perBucket * 64)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return nil }

        var levels: [Float] = []
        levels.reserveCapacity(Int(Double(total) / Double(perBucket)) + 1)
        var sum: Float = 0
        var count = 0
        while file.framePosition < total {
            do { try file.read(into: buffer, frameCount: chunk) } catch { break }
            let frames = Int(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { break }
            let samples = channels[0]
            for i in 0..<frames {
                let v = samples[i]
                sum += v * v
                count += 1
                if count == perBucket {
                    levels.append((sum / Float(count)).squareRoot())
                    sum = 0
                    count = 0
                }
            }
        }
        if count > 0 { levels.append((sum / Float(count)).squareRoot()) }
        guard !levels.isEmpty else { return nil }

        // Normalise against a high percentile so one loud bump doesn't flatten everything.
        let sorted = levels.sorted()
        let reference = max(sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.97))], 1e-4)
        let normalised = levels.map { min(1, pow($0 / reference, 0.75)) }
        return (Double(total) / sampleRate, normalised)
    }
}

/// Turns anything AVFoundation can open (M4A, AAC, AIFF, CAF, the sound of MP4/MOV video…)
/// into the 16 kHz mono 16-bit WAV that whisper-cli wants, without ffmpeg.
/// Throws if AVFoundation can't read the file; the caller then tries ffmpeg.
enum AudioConverter {
    static let sampleRate = 16_000

    /// The file opened fine but carries no sound (e.g. a silent screen recording).
    /// Its own type so the caller knows ffmpeg won't do better and doesn't try.
    struct NoAudioTrack: LocalizedError {
        var errorDescription: String? { "No audio in this file" }
    }

    static func toWav(_ source: URL, _ dest: URL) async throws {
        let asset = AVURLAsset(url: source)
        // A file can carry several audio tracks (e.g. dubbed languages); take the first, like ffmpeg does.
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw NoAudioTrack()
        }
        let reader = try AVAssetReader(asset: asset)
        // The reader does the resampling and the mix down to mono itself.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw TxError("Can't decode this audio") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? TxError("Can't decode this audio") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }
        // Placeholder header; the sizes are filled in once we know how much audio there was.
        try handle.write(contentsOf: header(dataBytes: 0))

        var bytes = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()   // Stop pressed
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var data = Data(count: length)
            let status = data.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw TxError("Can't decode this audio") }
            try handle.write(contentsOf: data)
            bytes += length
        }
        guard reader.status == .completed else { throw reader.error ?? TxError("Can't decode this audio") }
        guard bytes > 0 else { throw TxError("No audio in this file") }

        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: bytes))
    }

    /// The 44-byte header of a plain PCM WAV file: 16 kHz, mono, 16-bit, little-endian.
    private static func header(dataBytes: Int) -> Data {
        let size = UInt32(clamping: dataBytes)
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 &+ size)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                              // PCM
        u16(1)                              // channels
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))         // bytes per second
        u16(2)                              // bytes per frame
        u16(16)                             // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(size)
        return d
    }
}

/// Whisper reports progress in jumps. This keeps a smooth, never-backwards position
/// by estimating the speed between reports and easing toward it.
final class ProgressSmoother {
    private var key: UUID?
    private var shown = 0.0
    private var lastTarget = 0.0
    private var lastTargetTime = Date()
    private var rate = 0.0
    private var lastFrame = Date()

    func value(target: Double, key newKey: UUID?, at now: Date) -> Double {
        if newKey != key {
            key = newKey
            shown = 0; lastTarget = 0; rate = 0
            lastTargetTime = now; lastFrame = now
        }
        if target > lastTarget + 0.0001 {
            let dt = now.timeIntervalSince(lastTargetTime)
            if dt > 0.05 {
                let r = (target - lastTarget) / dt
                rate = rate == 0 ? r : rate * 0.5 + r * 0.5
            }
            lastTarget = target
            lastTargetTime = now
        }
        let ahead = min(max(0, rate * now.timeIntervalSince(lastTargetTime)), 0.12)
        let goal = min(1, lastTarget + ahead)
        let dt = min(max(now.timeIntervalSince(lastFrame), 0), 0.1)
        lastFrame = now
        if goal > shown { shown += (goal - shown) * (1 - exp(-dt * 5)) }
        return shown
    }
}

// MARK: - Transcribing animation

/// The file's real waveform flows into the scanner; the words Whisper hears come out the other side.
struct TranscribingBanner: View {
    let fileName: String
    let fileKey: UUID?
    let progress: Double
    let position: String
    let live: LiveState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    @State private var smoother = ProgressSmoother()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { timeline in
            let now = timeline.date
            let t = max(0, now.timeIntervalSince(start)) + 2.0
            let shown = smoother.value(target: progress, key: fileKey, at: now)
            let seconds = shown * live.duration

            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, size in
                            TranscribeScene.draw(&ctx, size: size, t: t, position: seconds, live: live)
                        }
                        LiveText(segments: live.segments, now: now)
                            .padding(.leading, geo.size.width * TranscribeScene.scanRatio + 26)
                            .padding(.trailing, 16)
                            .padding(.vertical, 10)
                    }
                }
                .frame(height: 112)
                .background(GrimmColor.black)
                .overlay(alignment: .bottomLeading) {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(GrimmColor.red)
                            .frame(width: max(0, geo.size.width * shown), height: 2)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .clipped()

                HStack(spacing: 8) {
                    Text(fileName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if live.duration > 0 {
                        Text("\(Self.clock(seconds)) / \(Self.clock(live.duration))")
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else if progress > 0 {
                        Text("\(Int(shown * 100))%")
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if let detected = live.detectedLanguage {
                        Text("· \(Languages.name(detected))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(position).foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The words Whisper has produced so far: the newest one types itself out, older ones drift up.
struct LiveText: View {
    let segments: [LiveSegment]
    let now: Date

    private static let fades: [Double] = [1, 0.6, 0.38, 0.22]

    var body: some View {
        let recent = Array(segments.suffix(4))
        VStack(alignment: .leading, spacing: 5) {
            if recent.isEmpty {
                (Text("Listening").foregroundColor(GrimmColor.white.opacity(0.45)) + cursor)
            } else {
                ForEach(Array(recent.enumerated()), id: \.element.id) { index, segment in
                    let age = recent.count - 1 - index
                    line(segment, typing: age == 0)
                        .opacity(Self.fades[min(age, Self.fades.count - 1)])
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .font(.system(size: 13, design: .serif))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .mask(
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.32)],
                           startPoint: .top, endPoint: .bottom)
        )
        .animation(.easeOut(duration: 0.45), value: segments.last?.id)
    }

    private var cursor: Text {
        let on = Int(now.timeIntervalSinceReferenceDate * 2.4) % 2 == 0
        return Text(" ▍").foregroundColor(GrimmColor.redLight.opacity(on ? 1 : 0.2))
    }

    @ViewBuilder
    private func line(_ segment: LiveSegment, typing: Bool) -> some View {
        if typing {
            let chars = Int(max(0, now.timeIntervalSince(segment.arrived)) * 55)
            (Text(String(segment.text.prefix(chars))).foregroundColor(GrimmColor.white) + cursor)
                .lineLimit(2)
                .truncationMode(.head)
        } else {
            Text(segment.text)
                .foregroundColor(GrimmColor.white)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }
}

enum TranscribeScene {
    typealias RGB = (r: Double, g: Double, b: Double)

    static let scanRatio = 0.46
    static let whiteRGB: RGB = (0.949, 0.941, 0.918)   // house-white
    static let redRGB: RGB = (0.910, 0.0, 0.043)       // house-red
    static let redLightRGB: RGB = (1.0, 0.302, 0.302)  // red-light

    static func color(_ c: RGB, _ alpha: Double = 1) -> Color {
        Color(red: c.r, green: c.g, blue: c.b).opacity(alpha)
    }

    static func mix(_ a: RGB, _ b: RGB, _ f: Double) -> RGB {
        let f = min(max(f, 0), 1)
        return (r: a.r + (b.r - a.r) * f, g: a.g + (b.g - a.g) * f, b: a.b + (b.b - a.b) * f)
    }

    /// Stable pseudo-random number in 0..<1 for an integer seed.
    static func rand(_ n: Int) -> Double {
        var x = UInt64(bitPattern: Int64(n)) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return Double(x % 1_000_000) / 1_000_000
    }

    static func easeInOut(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// - position: seconds into the file that the scanner is at.
    static func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double, position: Double, live: LiveState) {
        let w = Double(size.width), h = Double(size.height)
        let scanX = w * scanRatio
        let midY = h / 2
        let spacing = 9.0, barW = 4.0
        let count = Int(scanX / spacing) + 2
        let levels = live.levels
        var levelAtScanner = 0.7

        func bar(x: Double, amp: Double) {
            guard x > -barW, x < scanX - 3 else { return }
            let squeezed = amp * min(1, (scanX - x) / 26)   // absorbed by the scanner
            let barH = max(3, squeezed * h * 0.74)
            let alpha = min(1, max(0, x / (w * 0.10)))
            let rect = CGRect(x: x, y: midY - barH / 2, width: barW, height: barH)
            ctx.fill(Path(rect), with: .color(color(whiteRGB, alpha * 0.92)))
        }

        if !levels.isEmpty {
            // --- The file's real waveform. Bar i is the audio i buckets ahead of the scanner,
            // so it's literally the sound that's about to be transcribed.
            let posBuckets = max(0, position) * live.bucketsPerSecond
            let base = Int(posBuckets.rounded(.down))
            let frac = posBuckets - Double(base)
            levelAtScanner = base < levels.count ? Double(levels[base]) : 0
            for i in 0..<count {
                let b = base + i
                guard b < levels.count else { break }   // end of the file: nothing left to hear
                let shimmer = 0.94 + 0.06 * sin(t * 9 + Double(b) * 1.7)
                bar(x: scanX - Double(i + 1) * spacing + frac * spacing,
                    amp: (0.05 + 0.95 * Double(levels[b])) * shimmer)
            }
        } else {
            // --- Waveform not loaded (yet): a speech-like stand-in.
            let travel = t * 62
            let offset = travel.truncatingRemainder(dividingBy: spacing)
            let baseID = Int(travel / spacing)
            for i in 0..<count {
                let id = baseID - i
                let word = id >= 0 ? id / 7 : (id - 6) / 7
                let gate = rand(word &* 7919) < 0.18 ? 0.12 : 1.0
                let loud = 0.45 + 0.55 * rand(word &* 104_729)
                let syllable = abs(sin(Double(id) * 0.9 + Double(word)))
                let shimmer = 0.85 + 0.15 * sin(t * 9 + Double(id) * 1.7)
                bar(x: scanX - Double(i + 1) * spacing + offset,
                    amp: (0.12 + 0.88 * syllable * loud * (0.55 + 0.45 * rand(id))) * gate * shimmer)
            }
        }

        // --- Particles: bits of sound flying from the scanner into the text.
        // They follow the loudness at the scanner, so silence goes quiet.
        let energy = 0.2 + 0.8 * levelAtScanner
        let textX = scanX + 26
        let textW = max(40, w - textX - 16)
        for p in 0..<18 {
            let cycleTime = t * 0.9 + rand(p &* 13)
            let phase = cycleTime.truncatingRemainder(dividingBy: 1)
            let cycle = Int(cycleTime)
            let startY = midY + (rand(p &* 29 + cycle) - 0.5) * h * 0.5 * (0.4 + 0.6 * levelAtScanner)
            let endX = textX + 6 + rand(p &* 7 + cycle) * min(textW, 160)
            let endY = h - 20 + (rand(p &* 11 + cycle) - 0.5) * 8
            let e = easeInOut(phase)
            let arc = sin(phase * .pi) * (rand(p &* 3 + cycle) - 0.5) * 34
            let px = scanX + (endX - scanX) * e
            let py = startY + (endY - startY) * e + arc
            let a = sin(phase * .pi) * 0.85 * energy
            let r = 1.2 + 1.4 * (1 - phase)
            let c = mix(whiteRGB, redLightRGB, phase * phase)
            ctx.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                     with: .color(color(c, a)))
        }

        // --- The axis: Grimm's red spine, top to bottom. Sound thickens it as it passes through.
        let swell = levelAtScanner * h * 0.74 * (0.94 + 0.06 * sin(t * 9))
        if swell > 2 {
            ctx.fill(Path(CGRect(x: scanX - 3, y: midY - swell / 2, width: 6, height: swell)),
                     with: .color(color(redRGB, 0.9)))
        }
        ctx.fill(Path(CGRect(x: scanX - 1, y: 0, width: 2, height: h)), with: .color(color(redRGB)))
    }
}

// MARK: - Grimm house colours (Workshop: white floor, black ink, red mark)

enum GrimmColor {
    static let black = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0B / 255)    // house-black
    static let white = Color(red: 0xF2 / 255, green: 0xF0 / 255, blue: 0xEA / 255)    // house-white
    static let red = Color(red: 0xE8 / 255, green: 0x00 / 255, blue: 0x0B / 255)      // house-red
    static let redLight = Color(red: 1, green: 0x4D / 255, blue: 0x4D / 255)          // red-light
    static let inkMuted = Color(red: 0x5C / 255, green: 0x5A / 255, blue: 0x55 / 255) // workshop ink-muted

    /// Small red text: house-red on light floors, red-light on dark ones (contrast-safe).
    static let redText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0x4D / 255, blue: 0x4D / 255, alpha: 1)
            : NSColor(srgbRed: 0xE8 / 255, green: 0, blue: 0x0B / 255, alpha: 1)
    })
}

/// Progress in the house's own terms: an ASCII line, not a spinner.
struct AsciiBar: View {
    let value: Double
    var cells = 10

    var body: some View {
        let v = min(max(value, 0), 1)
        let filled = Int(v * Double(cells))
        Text("[" + String(repeating: "█", count: filled)
             + String(repeating: "·", count: cells - filled) + "]"
             + String(format: " %3d%%", Int(v * 100)))
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(GrimmColor.redText)
            .fixedSize()
    }
}

// MARK: - About

/// Grimm's eye, from the design system's own file (grimm-eye-full.svg), never redrawn.
struct GrimmMark: View {
    var body: some View {
        if let url = Bundle.main.url(forResource: "GrimmEye", withExtension: "pdf"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(GrimmColor.red)
        }
    }
}

struct AboutView: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    var body: some View {
        HStack(spacing: 0) {
            GrimmMark()
                .frame(width: 84, height: 84)
                .padding(.horizontal, 28)
            Rectangle()
                .fill(GrimmColor.red)
                .frame(width: 2)
            VStack(alignment: .leading, spacing: 10) {
                Text("Hearsay")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(GrimmColor.black)
                Text("Turns what was said into what was written. Nothing leaves your Mac.")
                    .font(.system(size: 14, design: .serif))
                    .foregroundColor(GrimmColor.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text("BY GRIMM  ·  V\(version)  ·  WHISPER.CPP")
                    .font(.system(size: 11, design: .monospaced))
                    .tracking(1.2)
                    .foregroundColor(GrimmColor.red)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 30)
            .frame(width: 300, alignment: .leading)
        }
        .background(Color.white)
    }
}

// MARK: - Model downloader

final class ModelStore: NSObject, ObservableObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Model: Identifiable {
        let id: String
        let name: String
        let note: String
        let bytes: Int64

        var fileName: String { "ggml-\(id).bin" }
        var remote: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(fileName)")! }
        var local: URL { Paths.modelsDir.appendingPathComponent(fileName) }
        var isInstalled: Bool { FileManager.default.fileExists(atPath: local.path) }
    }

    static let catalog: [Model] = [
        Model(id: "base", name: "Base",
              note: "Fast and light. Fine for clear speech in English.", bytes: 147_951_465),
        Model(id: "small", name: "Small",
              note: "The middle ground. Better with accents and Romanian.", bytes: 487_601_967),
        Model(id: "large-v3-turbo", name: "Large v3 Turbo",
              note: "The most accurate. Slower on long recordings.", bytes: 1_624_555_275),
    ]

    @Published var progress: [String: Double] = [:]
    @Published var error: String?
    /// Bumped whenever the set of installed models changes, so the picker reloads.
    @Published var changes = 0
    @Published var importing = false

    private var tasks: [String: URLSessionDownloadTask] = [:]
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: OperationQueue.main)

    func download(_ model: Model) {
        guard tasks[model.id] == nil else { return }
        error = nil
        let task = session.downloadTask(with: model.remote)
        task.taskDescription = model.id
        tasks[model.id] = task
        progress[model.id] = 0
        task.resume()
    }

    func cancel(_ model: Model) {
        tasks[model.id]?.cancel()
    }

    /// Copies a model into the app's storage. On the same APFS disk the copy is instant (a clone).
    func importFile(_ source: URL, completion: @escaping (URL?) -> Void) {
        let target = Paths.modelsDir.appendingPathComponent(source.lastPathComponent)
        if source.standardizedFileURL == target.standardizedFileURL { completion(target); return }
        importing = true
        error = nil
        Task.detached(priority: .userInitiated) {
            var failure: String?
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: Paths.modelsDir, withIntermediateDirectories: true)
                if !fm.fileExists(atPath: target.path) { try fm.copyItem(at: source, to: target) }
            } catch {
                failure = "Couldn't add \(source.lastPathComponent): \(error.localizedDescription)"
            }
            await MainActor.run {
                self.importing = false
                if let failure { self.error = failure; completion(nil); return }
                self.changes += 1
                completion(target)
            }
        }
    }

    func remove(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file)
            changes += 1
        } catch {
            self.error = "Couldn't remove \(file.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Model files the user added that aren't in the catalog.
    var extraModels: [URL] {
        let known = Set(Self.catalog.map(\.fileName))
        return Paths.models().filter { !known.contains($0.lastPathComponent) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        let total = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : (Self.catalog.first { $0.id == id }?.bytes ?? 0)
        guard total > 0 else { return }
        progress[id] = min(1, Double(totalBytesWritten) / Double(total))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription,
              let model = Self.catalog.first(where: { $0.id == id }) else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            error = "Couldn't download \(model.name) (HTTP \(http.statusCode))."
            return
        }
        // The temporary file is deleted when this method returns, so move it now.
        do {
            try FileManager.default.createDirectory(at: Paths.modelsDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: model.local.path) {
                try FileManager.default.removeItem(at: model.local)
            }
            try FileManager.default.moveItem(at: location, to: model.local)
            changes += 1
        } catch {
            self.error = "Couldn't save \(model.name): \(error.localizedDescription)"
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        tasks[id] = nil
        progress[id] = nil
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            self.error = "Download failed: \(error.localizedDescription)"
        }
    }
}

struct ModelsSheet: View {
    @ObservedObject var store: ModelStore
    let onChooseFile: () -> Void
    let selected: String
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRemoval: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Models").font(.title2.weight(.semibold))
            Text("Hearsay keeps its models to itself. Bigger means more accurate, and slower.")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(Array(ModelStore.catalog.enumerated()), id: \.element.id) { index, model in
                    if index > 0 { Divider() }
                    ModelRow(name: model.name,
                             note: model.note,
                             bytes: model.bytes,
                             installed: model.isInstalled,
                             inUse: model.local.path == selected,
                             progress: store.progress[model.id],
                             download: { store.download(model) },
                             cancel: { store.cancel(model) },
                             remove: { pendingRemoval = model.local })
                }
                ForEach(store.extraModels, id: \.path) { file in
                    Divider()
                    ModelRow(name: Paths.modelName(file),
                             note: "Added from a file.",
                             bytes: nil,
                             installed: true,
                             inUse: file.path == selected,
                             progress: nil,
                             download: {},
                             cancel: {},
                             remove: { pendingRemoval = file })
                }
            }
            .overlay(Rectangle().strokeBorder(Color.secondary.opacity(0.3)))

            if let error = store.error {
                Text(error).font(.callout).foregroundStyle(GrimmColor.redText)
            }

            HStack {
                Button(store.importing ? "Adding…" : "Add a Model File…", action: onChooseFile)
                    .disabled(store.importing)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 580)
        .alert("Remove \(pendingRemoval.map(Paths.modelName) ?? "this model")?",
               isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Remove", role: .destructive) {
                if let file = pendingRemoval { store.remove(file) }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("It's deleted from your Mac. You can download it again any time.")
        }
    }
}

struct ModelRow: View {
    let name: String
    let note: String
    let bytes: Int64?
    let installed: Bool
    let inUse: Bool
    let progress: Double?
    let download: () -> Void
    let cancel: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline)
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let progress = progress {
                AsciiBar(value: progress)
                Button("Cancel", action: cancel)
            } else if installed {
                Text(inUse ? "IN USE" : "INSTALLED")
                    .font(.system(size: 11, design: .monospaced))
                    .tracking(1)
                    .foregroundStyle(inUse ? GrimmColor.redText : .secondary)
                Button("Remove", action: remove)
            } else {
                if let bytes {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Button("Download", action: download)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

// MARK: - Languages

/// Every language whisper.cpp knows, by its code. Names show in the user's own language.
enum Languages {
    static let all: [(code: String, english: String)] = [
        ("en", "English"),
        ("zh", "Chinese"),
        ("de", "German"),
        ("es", "Spanish"),
        ("ru", "Russian"),
        ("ko", "Korean"),
        ("fr", "French"),
        ("ja", "Japanese"),
        ("pt", "Portuguese"),
        ("tr", "Turkish"),
        ("pl", "Polish"),
        ("ca", "Catalan"),
        ("nl", "Dutch"),
        ("ar", "Arabic"),
        ("sv", "Swedish"),
        ("it", "Italian"),
        ("id", "Indonesian"),
        ("hi", "Hindi"),
        ("fi", "Finnish"),
        ("vi", "Vietnamese"),
        ("he", "Hebrew"),
        ("uk", "Ukrainian"),
        ("el", "Greek"),
        ("ms", "Malay"),
        ("cs", "Czech"),
        ("ro", "Romanian"),
        ("da", "Danish"),
        ("hu", "Hungarian"),
        ("ta", "Tamil"),
        ("no", "Norwegian"),
        ("th", "Thai"),
        ("ur", "Urdu"),
        ("hr", "Croatian"),
        ("bg", "Bulgarian"),
        ("lt", "Lithuanian"),
        ("la", "Latin"),
        ("mi", "Maori"),
        ("ml", "Malayalam"),
        ("cy", "Welsh"),
        ("sk", "Slovak"),
        ("te", "Telugu"),
        ("fa", "Persian"),
        ("lv", "Latvian"),
        ("bn", "Bengali"),
        ("sr", "Serbian"),
        ("az", "Azerbaijani"),
        ("sl", "Slovenian"),
        ("kn", "Kannada"),
        ("et", "Estonian"),
        ("mk", "Macedonian"),
        ("br", "Breton"),
        ("eu", "Basque"),
        ("is", "Icelandic"),
        ("hy", "Armenian"),
        ("ne", "Nepali"),
        ("mn", "Mongolian"),
        ("bs", "Bosnian"),
        ("kk", "Kazakh"),
        ("sq", "Albanian"),
        ("sw", "Swahili"),
        ("gl", "Galician"),
        ("mr", "Marathi"),
        ("pa", "Punjabi"),
        ("si", "Sinhala"),
        ("km", "Khmer"),
        ("sn", "Shona"),
        ("yo", "Yoruba"),
        ("so", "Somali"),
        ("af", "Afrikaans"),
        ("oc", "Occitan"),
        ("ka", "Georgian"),
        ("be", "Belarusian"),
        ("tg", "Tajik"),
        ("sd", "Sindhi"),
        ("gu", "Gujarati"),
        ("am", "Amharic"),
        ("yi", "Yiddish"),
        ("lo", "Lao"),
        ("uz", "Uzbek"),
        ("fo", "Faroese"),
        ("ht", "Haitian Creole"),
        ("ps", "Pashto"),
        ("tk", "Turkmen"),
        ("nn", "Nynorsk"),
        ("mt", "Maltese"),
        ("sa", "Sanskrit"),
        ("lb", "Luxembourgish"),
        ("my", "Myanmar"),
        ("bo", "Tibetan"),
        ("tl", "Tagalog"),
        ("mg", "Malagasy"),
        ("as", "Assamese"),
        ("tt", "Tatar"),
        ("haw", "Hawaiian"),
        ("ln", "Lingala"),
        ("ha", "Hausa"),
        ("ba", "Bashkir"),
        ("jw", "Javanese"),
        ("su", "Sundanese"),
        ("yue", "Cantonese")
    ]

    static func isKnown(_ code: String) -> Bool { all.contains { $0.code == code } }

    /// whisper.cpp uses "jw" for Javanese; the system knows it as "jv".
    private static func localeCode(_ code: String) -> String { code == "jw" ? "jv" : code }

    static func name(_ code: String) -> String {
        if code == "auto" { return "Auto-detect" }
        let english = all.first { $0.code == code }?.english ?? code
        guard let local = Locale.current.localizedString(forLanguageCode: localeCode(code)) else { return english }
        return local.prefix(1).uppercased() + local.dropFirst()
    }

    /// "Romanian — română": the name in your language, plus its own name when that differs.
    static func menuTitle(_ code: String) -> String {
        let shown = name(code)
        let lc = localeCode(code)
        guard let native = Locale(identifier: lc).localizedString(forLanguageCode: lc),
              native.lowercased() != shown.lowercased() else { return shown }
        return "\(shown) — \(native)"
    }

    static let sortedCodes: [String] = all.map { $0.code }.sorted {
        name($0).localizedStandardCompare(name($1)) == .orderedAscending
    }
}
