import AppKit
import Combine
import Foundation
import MacPackShared

@MainActor
final class MacPackModel: ObservableObject {
    @Published private(set) var jobs: [InstallJob]
    @Published var installImmediately: Bool {
        didSet {
            defaults.set(installImmediately, forKey: Keys.installImmediately)
            if installImmediately {
                for index in jobs.indices where jobs[index].status == .waiting {
                    jobs[index].status = .queued
                    jobs[index].message = "Queued"
                }
                persist()
                startNextIfPossible()
            }
        }
    }
    @Published var showHUD: Bool {
        didSet {
            defaults.set(showHUD, forKey: Keys.showHUD)
            if !showHUD {
                isHUDVisible = false
            } else if !hudDismissed, jobs.contains(where: { $0.status.isPending }) {
                isHUDVisible = true
            }
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            configureLaunchAtLogin()
        }
    }

    @Published private(set) var helperState: IntegrationState = .checking
    @Published private(set) var routingState: IntegrationState = .ready
    @Published private(set) var loginItemState: IntegrationState = .checking
    @Published private(set) var isHUDVisible = false
    @Published private(set) var notice: String?

    var onNeedsAttention: (() -> Void)?
    /// Called when a freshly routed package cannot be staged, so the caller
    /// can hand the original file back to Installer.app instead of silently
    /// swallowing the user's install.
    var onStagingHandBack: ((URL) -> Void)?
    /// Opens a package in Installer.app without MacPack intercepting it.
    var onManualInstall: ((URL) -> Void)?

    private let store = QueueStore()
    private let stagingStore = StagingStore()
    private let stagingQueue = DispatchQueue(
        label: "com.macpack.staging",
        qos: .userInitiated
    )
    private let helperClient = HelperClient()
    private let defaults = UserDefaults.standard
    private var helperReady = false
    private var isCheckingHelper = false
    private var helperRefresh: DispatchWorkItem?
    private var helperRefreshAttemptsRemaining = 0
    private var hideHUDGeneration = 0
    /// Set when the user closes the HUD; automatic queue progress will not
    /// bring it back until the user starts new work (enqueue/retry/approve).
    private var hudDismissed = false
    private var hostTerminationObserver: NSObjectProtocol?
    private var blockedRecheck: DispatchWorkItem?
    /// Jobs already retried once after stopping idle AU hosting services, so a
    /// package that keeps refusing cannot loop.
    private var auServiceRetriedJobs = Set<UUID>()
    private var idleServiceStopAttempts = 0

    init() {
        defaults.register(defaults: [
            Keys.installImmediately: true,
            Keys.showHUD: true,
            Keys.launchAtLogin: true
        ])
        installImmediately = defaults.bool(forKey: Keys.installImmediately)
        showHUD = defaults.bool(forKey: Keys.showHUD)
        launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)

        jobs = store.load().map { job in
            var recovered = job
            if recovered.status == .installing || recovered.status == .postProcessing {
                recovered.status = .queued
                recovered.progress = nil
                recovered.message = "Recovered after restart"
            }
            return recovered
        }
    }

    var activeJob: InstallJob? {
        jobs.first(where: {
            $0.status == .installing || $0.status == .postProcessing
        })
    }

    var hudJob: InstallJob? {
        activeJob
            ?? jobs.first(where: { $0.status == .queued })
            ?? jobs.first(where: { $0.status == .waiting })
            ?? jobs.last(where: { $0.status == .blocked })
            ?? jobs.last(where: { $0.status == .failed })
            ?? jobs.last(where: { $0.status == .installed })
    }

    var pendingCount: Int {
        jobs.filter { $0.status.isPending }.count
    }

    var developmentBuild: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MacPackDevBuild") as? String,
              !value.isEmpty else { return nil }
        return value
    }

    func start(firstRun _: Bool) {
        refreshSystemState()
        if launchAtLogin {
            configureLaunchAtLogin()
        }
        if jobs.contains(where: { $0.status.isPending }) {
            showHUDNow()
        }
        let retainedSpoolIDs = Set(
            jobs
                .filter { $0.status.keepsStagedCopy }
                .map(\.id)
        )
        stagingQueue.async { [stagingStore] in
            try? stagingStore.removeOrphanedSpools(retaining: retainedSpoolIDs)
        }
        for job in jobs where job.status == .staging {
            stage(jobID: job.id, sourcePath: job.sourcePath ?? job.path)
        }
        watchForHostsQuitting()
        if jobs.contains(where: { $0.status == .blocked }) {
            scheduleBlockedRecheck(after: 0)
        }
    }

    func enqueue(urls: [URL]) {
        var accepted = false
        for url in urls {
            do {
                let path = try PackagePathValidator.validatedPath(url.path)
                let job = InstallJob(path: path, status: .staging)
                jobs.append(job)
                stage(jobID: job.id, sourcePath: path, handBackOnFailure: true)
                accepted = true
            } catch {
                notice = error.localizedDescription
            }
        }

        guard accepted else { return }
        persist()
        showHUDNow(userInitiated: true)
    }

    func approve(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .waiting else { return }
        jobs[index].status = .queued
        jobs[index].message = "Queued"
        persist()
        showHUDNow(userInitiated: true)
        startNextIfPossible()
    }

    func prioritize(_ id: UUID) {
        guard let currentIndex = jobs.firstIndex(where: { $0.id == id }),
              jobs[currentIndex].status == .queued else { return }

        for index in jobs.indices
        where jobs[index].status == .queued && jobs[index].message == "Up next" {
            jobs[index].message = "Queued"
        }

        var promoted = jobs.remove(at: currentIndex)
        promoted.message = "Up next"
        let insertionIndex = jobs.firstIndex(where: { $0.status == .queued })
            ?? jobs.endIndex
        jobs.insert(promoted, at: insertionIndex)
        persist()
        showHUDNow(userInitiated: true)
        startNextIfPossible()
    }

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .queued || jobs[index].status == .waiting
                || jobs[index].status == .blocked else { return }
        let stagedPath = jobs[index].path
        jobs[index].status = .cancelled
        jobs[index].message = "Cancelled"
        persist()
        settleHUDIfIdle()
        if stagingStore.contains(stagedPath) {
            stagingQueue.async { [stagingStore] in
                try? stagingStore.removeStagedPackage(atPath: stagedPath)
            }
        }
    }

    func retry(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .failed || jobs[index].status == .blocked else { return }
        let path = jobs[index].path
        if stagingStore.contains(path), FileManager.default.fileExists(atPath: path) {
            jobs[index].status = .queued
        } else {
            jobs[index].status = .staging
        }
        jobs[index].progress = nil
        jobs[index].message = jobs[index].status == .staging ? "Staging…" : "Queued"
        notice = nil
        persist()
        showHUDNow(userInitiated: true)
        if jobs[index].status == .staging {
            stage(jobID: id, sourcePath: jobs[index].sourcePath ?? jobs[index].path)
        } else {
            startNextIfPossible()
        }
    }

    /// Manual fallback: hands the package to Apple's Installer.app, which shows
    /// the package's own UI and messages. Prefers the user's original file
    /// (same Gatekeeper treatment as double-clicking it); falls back to the
    /// staged copy when the original is gone, e.g. on an ejected disk image.
    func openInInstaller(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .failed || jobs[index].status == .blocked,
              let onManualInstall else { return }

        let fileManager = FileManager.default
        let candidates = [jobs[index].sourcePath, jobs[index].path].compactMap { $0 }
        guard let path = candidates.first(where: { fileManager.fileExists(atPath: $0) }) else {
            notice = "\(jobs[index].fileName) is no longer on disk. Open the original package again."
            return
        }

        jobs[index].status = .handedOff
        jobs[index].progress = nil
        jobs[index].message = "Opened in Installer.app — finish there. MacPack cleanup does not run for manual installs."
        auServiceRetriedJobs.remove(id)
        notice = nil
        persist()
        settleHUDIfIdle()
        onManualInstall(URL(fileURLWithPath: path))
    }

    func clearFinished() {
        // Installer.app may still be reading a handed-off staged copy.
        let installerRunning = !NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.installer").isEmpty
        let stagedPaths = jobs
            .filter {
                $0.status.isFinished && stagingStore.contains($0.path)
                    && !($0.status == .handedOff && installerRunning)
            }
            .map(\.path)
        jobs.removeAll(where: { $0.status.isFinished })
        persist()
        settleHUDIfIdle()
        stagingQueue.async { [stagingStore] in
            for path in stagedPaths {
                try? stagingStore.removeStagedPackage(atPath: path)
            }
        }
    }

    func dismissNotice() {
        notice = nil
    }

    func reportRoutingError(_ error: Error) {
        notice = "Could not route package to MacPack: \(error.localizedDescription)"
        onNeedsAttention?()
    }

    func refreshSystemState() {
        routingState = .ready
        loginItemState = SystemIntegration.loginItemState()
        guard !isCheckingHelper else { return }
        helperRefresh?.cancel()
        helperRefresh = nil
        isCheckingHelper = true
        helperReady = false
        helperState = .checking

        helperClient.ping { [weak self] ready in
            guard let self else { return }
            isCheckingHelper = false
            helperReady = ready
            if ready {
                helperState = .ready
                helperRefreshAttemptsRemaining = 0
                notice = nil
                startNextIfPossible()
            } else {
                let registrationState = SystemIntegration.helperRegistrationState()
                helperState = registrationState == .ready
                    ? .unavailable("The installer service is registered but not responding. Enable it again or reinstall MacPack.")
                    : registrationState
                if jobs.contains(where: { $0.status == .queued }) {
                    notice = helperState == .needsApproval
                        ? "Approve MacPack under Login Items to resume the waiting packages."
                        : "Packages are waiting for the installer service. Enable it below, or reinstall MacPack to repair setup."
                }
                if helperRefreshAttemptsRemaining > 0 {
                    helperRefreshAttemptsRemaining -= 1
                    scheduleHelperRefresh()
                }
            }
        }
    }

    func enableInstallerService() {
        do {
            helperReady = false
            helperState = try SystemIntegration.registerModernHelper()
            if helperState == .needsApproval {
                notice = "Approve MacPack under Login Items to finish one-time setup."
                SystemIntegration.openBackgroundItemSettings()
            }
            helperRefreshAttemptsRemaining = 30
            refreshSystemState()
        } catch {
            helperState = .unavailable(error.localizedDescription)
            notice = "Could not register the installer service: \(error.localizedDescription)"
        }
    }

    func openBackgroundItemSettings() {
        SystemIntegration.openBackgroundItemSettings()
    }

    private func configureLaunchAtLogin() {
        do {
            let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
            let previousPath = defaults.string(forKey: Keys.loginItemBundlePath)
            if launchAtLogin,
               SystemIntegration.loginItemState() == .ready,
               let previousPath,
               previousPath != bundlePath {
                try SystemIntegration.setLaunchAtLogin(false)
            }
            try SystemIntegration.setLaunchAtLogin(launchAtLogin)
            if launchAtLogin {
                defaults.set(bundlePath, forKey: Keys.loginItemBundlePath)
            } else {
                defaults.removeObject(forKey: Keys.loginItemBundlePath)
            }
            loginItemState = SystemIntegration.loginItemState()
        } catch {
            loginItemState = .unavailable(error.localizedDescription)
            notice = "Could not update launch-at-login: \(error.localizedDescription)"
        }
    }

    private func scheduleHelperRefresh() {
        helperRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshSystemState()
        }
        helperRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func startNextIfPossible() {
        guard activeJob == nil,
              let index = jobs.firstIndex(where: { $0.status == .queued }) else { return }
        guard helperReady else {
            refreshSystemState()
            return
        }

        let id = jobs[index].id
        jobs[index].status = .installing
        jobs[index].progress = nil
        jobs[index].message = "Preparing…"
        persist()
        showHUDNow()
        let job = jobs[index]

        helperClient.install(
            job: job,
            progress: { [weak self] stage, percent, message in
                self?.updateProgress(
                    id: id,
                    stage: stage,
                    percent: percent,
                    message: message
                )
            },
            completion: { [weak self] exitCode, summary in
                self?.finish(id: id, exitCode: exitCode, summary: summary)
            }
        )
    }

    private func stage(jobID: UUID, sourcePath: String, handBackOnFailure: Bool = false) {
        stagingQueue.async { [weak self, stagingStore] in
            do {
                let stagedURL = try stagingStore.stage(
                    sourceURL: URL(fileURLWithPath: sourcePath),
                    jobID: jobID
                )
                DispatchQueue.main.async {
                    self?.finishStaging(
                        jobID: jobID,
                        stagedPath: stagedURL.path,
                        error: nil,
                        handBackOnFailure: handBackOnFailure
                    )
                }
            } catch {
                DispatchQueue.main.async {
                    self?.finishStaging(
                        jobID: jobID,
                        stagedPath: nil,
                        error: error,
                        handBackOnFailure: handBackOnFailure
                    )
                }
            }
        }
    }

    private func finishStaging(
        jobID: UUID,
        stagedPath: String?,
        error: Error?,
        handBackOnFailure: Bool
    ) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].status == .staging else { return }

        if let stagedPath {
            jobs[index].path = stagedPath
            jobs[index].status = installImmediately ? .queued : .waiting
            jobs[index].message = jobs[index].status.label
        } else if handBackOnFailure, let onStagingHandBack {
            jobs[index].status = .failed
            jobs[index].message = "Handed back to Installer (MacPack could not stage it)"
            notice = "\(jobs[index].fileName) can't be staged by MacPack — opened in Installer instead."
            persist()
            onStagingHandBack(URL(fileURLWithPath: jobs[index].sourcePath ?? jobs[index].path))
            settleHUDIfIdle()
            return
        } else {
            jobs[index].status = .failed
            jobs[index].message = "Could not stage package: \(error?.localizedDescription ?? "Unknown error")"
            notice = "\(jobs[index].fileName) could not be staged."
        }
        persist()

        if jobs[index].status == .queued {
            startNextIfPossible()
            if !helperReady {
                onNeedsAttention?()
            }
        } else if jobs[index].status == .waiting {
            onNeedsAttention?()
        } else {
            onNeedsAttention?()
            settleHUDIfIdle()
        }
    }

    private func updateProgress(
        id: UUID,
        stage: String,
        percent: Double?,
        message: String?
    ) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .installing
                || jobs[index].status == .postProcessing else { return }

        if stage == MacPackInstallStage.postProcessing {
            jobs[index].status = .postProcessing
            jobs[index].progress = nil
        } else if jobs[index].status != .postProcessing {
            jobs[index].status = .installing
        }
        if let percent {
            jobs[index].progress = percent
        }
        if let message, !message.isEmpty {
            jobs[index].message = message
        }
        persist()
    }

    private func finish(id: UUID, exitCode: Int, summary: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if exitCode == 0 {
            jobs[index].status = .installed
            jobs[index].progress = 1
            jobs[index].message = summary.isEmpty ? "Installed" : summary
            let stagedPath = jobs[index].path
            if stagingStore.contains(stagedPath) {
                stagingQueue.async { [stagingStore] in
                    try? stagingStore.removeStagedPackage(atPath: stagedPath)
                }
            }
        } else if exitCode != Int(EX_UNAVAILABLE),
                  InstallFailureDiagnosis.isBlockedByRunningSoftware(summary) {
            handleBlockedFailure(index: index, summary: summary)
        } else {
            jobs[index].status = .failed
            jobs[index].progress = nil
            jobs[index].message = summary
            notice = "\(jobs[index].fileName) failed: \(summary)"
        }
        if exitCode == 0 || jobs[index].status == .failed {
            auServiceRetriedJobs.remove(id)
        }
        persist()

        if exitCode != 0, exitCode == Int(EX_UNAVAILABLE) {
            helperReady = false
            helperState = .unavailable(summary)
            onNeedsAttention?()
        }

        startNextIfPossible()
        settleHUDIfIdle()
    }

    // MARK: Packages blocked by running apps

    /// A package refused to install because something is running. If audio
    /// hosts are open, wait for them to quit and retry automatically. If only
    /// an orphaned AU hosting service is left, stop it and retry once now.
    private func handleBlockedFailure(index: Int, summary: String) {
        let id = jobs[index].id
        let snapshot = RunningSoftware.scan()
        jobs[index].progress = nil

        if !snapshot.audioHosts.isEmpty {
            let names = Self.list(snapshot.hostNames)
            jobs[index].status = .blocked
            jobs[index].message = "Quit \(names) — MacPack installs it automatically after."
                + Self.blockedReasonMarker + summary
            notice = "\(jobs[index].fileName) is waiting for you to quit \(names). It installs automatically once they close."
            return
        }

        if !snapshot.auHostingServices.isEmpty, !auServiceRetriedJobs.contains(id),
           RunningSoftware.terminateIdleAUHostingServices(in: snapshot) > 0 {
            auServiceRetriedJobs.insert(id)
            jobs[index].status = .blocked
            jobs[index].message = "Stopped an idle AU hosting service — retrying…"
            scheduleBlockedRecheck(after: 2)
            return
        }

        jobs[index].status = .failed
        jobs[index].message = summary
        notice = "\(jobs[index].fileName) failed: \(summary)"
    }

    private func watchForHostsQuitting() {
        guard hostTerminationObserver == nil else { return }
        hostTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, jobs.contains(where: { $0.status == .blocked }) else { return }
            // AU hosting services wind down shortly after their host.
            scheduleBlockedRecheck(after: 3)
        }
    }

    private func scheduleBlockedRecheck(after delay: TimeInterval) {
        blockedRecheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.recheckBlockedJobs()
        }
        blockedRecheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recheckBlockedJobs() {
        guard jobs.contains(where: { $0.status == .blocked }) else { return }
        let snapshot = RunningSoftware.scan()
        guard snapshot.audioHosts.isEmpty else {
            let names = Self.list(snapshot.hostNames)
            for index in jobs.indices where jobs[index].status == .blocked {
                // Keep the package's own reason; only the app list changes.
                let reason = jobs[index].message
                    .components(separatedBy: Self.blockedReasonMarker).dropFirst().first
                jobs[index].message = "Quit \(names) — MacPack installs it automatically after."
                    + (reason.map { Self.blockedReasonMarker + $0 } ?? "")
            }
            persist()
            return
        }

        if idleServiceStopAttempts < 3,
           RunningSoftware.terminateIdleAUHostingServices(in: snapshot) > 0 {
            idleServiceStopAttempts += 1
            scheduleBlockedRecheck(after: 2)
            return
        }
        idleServiceStopAttempts = 0

        for index in jobs.indices where jobs[index].status == .blocked {
            jobs[index].status = .queued
            jobs[index].message = "Apps closed — installing"
        }
        persist()
        showHUDNow(userInitiated: true)
        startNextIfPossible()
    }

    private static let blockedReasonMarker = " Package said: "

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return "the open audio apps"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    private func persist() {
        store.save(jobs)
        objectWillChange.send()
    }

    func dismissHUD() {
        hudDismissed = true
        hideHUDGeneration += 1
        isHUDVisible = false
    }

    private func showHUDNow(userInitiated: Bool = false) {
        if userInitiated { hudDismissed = false }
        hideHUDGeneration += 1
        if showHUD, !hudDismissed {
            isHUDVisible = true
        }
    }

    private func settleHUDIfIdle() {
        guard !jobs.contains(where: { $0.status.isPending }) else { return }
        guard isHUDVisible else {
            hudDismissed = false
            return
        }

        // Failures linger a little longer so they can be read, but never pin
        // the HUD on screen; the queue window keeps the full error.
        let lastStatus = jobs.last?.status
        let delay: TimeInterval = lastStatus == .failed || lastStatus == .blocked ? 6 : 2.5
        hideHUDGeneration += 1
        let generation = hideHUDGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == hideHUDGeneration else { return }
            isHUDVisible = false
        }
    }

    private enum Keys {
        static let installImmediately = "installImmediately"
        static let showHUD = "showHUD"
        static let launchAtLogin = "launchAtLogin"
        static let loginItemBundlePath = "loginItemBundlePath"
    }
}
