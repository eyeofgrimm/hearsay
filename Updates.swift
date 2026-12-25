// Hearsay's updates, through Sparkle (docs/decisions.md, "Updates").
//
// Sparkle checks the list of versions, verifies, downloads and swaps the app, and shows its own
// windows. This file adds what Hearsay does differently:
// - a version found by the daily check opens nothing: it's remembered, and the main window shows a
//   line, until it's installed or skipped, also after a restart;
// - Hearsay asks once, on the second launch, whether it may check daily;
// - an update never restarts Hearsay in the middle of a transcription.

import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class Updates: NSObject, ObservableObject {
    /// False if this copy has no update key or Sparkle couldn't start. Everything else still works.
    @Published private(set) var isAvailable = false
    /// The version to offer in the main window, if any.
    @Published private(set) var availableVersion: String?
    /// "Check Daily". Sparkle keeps the value; this copy is what the menu watches.
    @Published private(set) var checksDaily = false
    /// True while files are being transcribed. Set by the main window.
    @Published var isBusy = false {
        didSet { if !isBusy { finishPostponedInstall() } }
    }

    private var updater: SPUUpdater?
    /// Waiting for Sparkle to take requests again (whenReady).
    private var readiness: AnyCancellable?
    /// An install that waits for the transcription to finish.
    private var postponedInstall: (() -> Void)?
    private var questionWindow: NSWindow?
    private var started = false
    private let defaults = UserDefaults.standard

    private enum Key {
        static let launches = "updateLaunchCount"
        static let asked = "updateQuestionAsked"
        static let foundVersion = "updateFoundVersion"   // as people read it: 1.1
        static let foundBuild = "updateFoundBuild"       // as Sparkle compares it: 2
    }

    /// Called when the main window appears.
    func start() {
        guard !started else { return }
        started = true
        defaults.set(defaults.integer(forKey: Key.launches) + 1, forKey: Key.launches)
        forgetIfInstalled()

        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        guard !key.isEmpty else { return }
        let driver = SPUStandardUserDriver(hostBundle: .main, delegate: self)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do { try updater.start() } catch {
            NSLog("Updates couldn't start: \(error.localizedDescription)")
            return
        }
        // macOS adds the user's languages to every web request. A check should send the version
        // number and nothing about the user, as the question says; Hearsay is in English anyway.
        updater.httpHeaders = ["Accept-Language": "en"]
        self.updater = updater
        isAvailable = true
        checksDaily = updater.automaticallyChecksForUpdates
        availableVersion = defaults.string(forKey: Key.foundVersion)
        askIfNeeded()
    }

    func setChecksDaily(_ on: Bool) {
        updater?.automaticallyChecksForUpdates = on
        checksDaily = on
        defaults.set(true, forKey: Key.asked)   // the user has decided; no need to ask later
    }

    /// Check for Updates… in the menu, and the line in the main window. Sparkle's windows give the
    /// answer: the new version, "up to date", or what went wrong.
    func check() {
        whenReady { updater in
            NSApp.activate(ignoringOtherApps: true)
            updater.checkForUpdates()
        }
    }

    /// Runs `action` as soon as Sparkle takes requests, usually at once. Sparkle silently ignores
    /// them during its daily check, and for a moment after any check while it plans the next one.
    private func whenReady(_ action: @escaping @MainActor (SPUUpdater) -> Void) {
        guard let updater else { return }
        if updater.canCheckForUpdates { return action(updater) }
        readiness = updater.publisher(for: \.canCheckForUpdates)
            .first { $0 }
            .receive(on: DispatchQueue.main)   // after Sparkle has finished its own step
            .sink { _ in MainActor.assumeIsolated { action(updater) } }
    }

    // MARK: The question

    /// Once ever, from the second launch on.
    private func askIfNeeded() {
        guard defaults.integer(forKey: Key.launches) >= 2, !defaults.bool(forKey: Key.asked) else { return }
        // Marked when the window opens, so closing it counts as Don't Check and it never returns.
        defaults.set(true, forKey: Key.asked)
        let view = UpdateQuestion { [weak self] check in
            if check { self?.setChecksDaily(true) }
            self?.questionWindow?.close()
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: hosting)
        window.title = "Hearsay"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        questionWindow = window
        // One turn later, so it opens in front of the main window and not behind it.
        DispatchQueue.main.async { window.makeKeyAndOrderFront(nil) }
    }

    // MARK: What was found

    private func remember(_ item: SUAppcastItem) {
        defaults.set(item.displayVersionString, forKey: Key.foundVersion)
        defaults.set(item.versionString, forKey: Key.foundBuild)
        availableVersion = item.displayVersionString
    }

    private func forgetFound() {
        defaults.removeObject(forKey: Key.foundVersion)
        defaults.removeObject(forKey: Key.foundBuild)
        availableVersion = nil
    }

    /// After an update, the version found earlier is the one now running.
    private func forgetIfInstalled() {
        guard let found = defaults.string(forKey: Key.foundBuild) else { return }
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        if SUStandardVersionComparator.default.compareVersion(current, toVersion: found) != .orderedAscending {
            forgetFound()
        }
    }

    private func finishPostponedInstall() {
        guard let install = postponedInstall else { return }
        postponedInstall = nil
        install()
    }
}

// MARK: - Sparkle's answers

extension Updates: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        remember(item)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        forgetFound()   // a version found earlier may have been skipped or withdrawn
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem,
                 state: SPUUserUpdateState) {
        if choice == .skip { forgetFound() }   // Later keeps the line
    }

    /// The update window can still be open when a transcription starts. Installing then waits for it.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard isBusy else { return false }
        postponedInstall = installHandler
        return true
    }
}

// @preconcurrency: Sparkle calls these on the main thread but, unlike its other protocols, doesn't say so.
extension Updates: @preconcurrency SPUStandardUserDriverDelegate {
    /// The line in the main window is the reminder, so Sparkle mustn't open its window by itself.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    /// Nothing to do: didFindValidUpdate has already added the line. It's here because Sparkle logs
    /// an error when an app that shows updates itself leaves it out.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {}
}

// MARK: - Views

/// In the Hearsay menu, under About Hearsay.
struct UpdateMenuItems: View {
    @ObservedObject var updates: Updates

    var body: some View {
        Button("Check for Updates…") { updates.check() }
            .disabled(!updates.isAvailable || updates.isBusy)
        Toggle("Check Daily", isOn: Binding(get: { updates.checksDaily }, set: { updates.setChecksDaily($0) }))
            .disabled(!updates.isAvailable)
    }
}

/// The line at the bottom of the main window while a new version is waiting.
struct UpdateLine: View {
    @ObservedObject var updates: Updates

    var body: some View {
        if let version = updates.availableVersion, !updates.isBusy {
            Button("Update Available: \(version)…") { updates.check() }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(GrimmColor.redText)
        }
    }
}

struct UpdateQuestion: View {
    /// true: Check Daily. false: Don't Check.
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Let Hearsay check for updates?")
                .font(.headline)
            Text("Once a day, Hearsay would ask GitHub if there's a new version. It sends its own version number, and GitHub sees your IP address, as any website does.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Nothing is installed until you click. You can change this in the Hearsay menu.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Don't Check") { answer(false) }
                Button("Check Daily") { answer(true) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 420)
        .tint(GrimmColor.red)
    }
}
