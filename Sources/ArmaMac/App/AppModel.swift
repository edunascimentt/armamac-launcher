import AppKit
import Foundation
import Observation

/// Root coordinator: owns settings, the detected installs, the mod library, the server
/// browser and the download queue, and implements the flows that span them.
@MainActor
@Observable
final class AppModel {
    // MARK: - State

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            store.scheduleSave(settings)
        }
    }

    private(set) var installations: [GameInstallation] = []
    private(set) var libraries: [SteamLibrary] = []
    /// Libraries holding Arma 3 on drives that are not plugged in right now.
    private(set) var offlineLibraries: [OfflineLibrary] = []
    var selectedInstallation: GameInstallation? {
        didSet {
            if selectedInstallation?.directory != oldValue?.directory {
                refreshAppleSiliconStatus()
            }
            // A fallback picked while the usual drive is unplugged must not overwrite the
            // remembered choice, or plugging the drive back in would not switch back.
            guard persistsSelection, let selectedInstallation else { return }
            settings.selectedInstallationPath = selectedInstallation
                .directory.path(percentEncoded: false)
        }
    }
    private var persistsSelection = true

    /// State of the macOS 27 fix for the Apple Silicon build of the selected install.
    private(set) var appleSiliconStatus: AppleSiliconPatch.Status = .notNeeded
    private(set) var isPatchingAppleSilicon = false

    /// The remembered install's drive, when it is unplugged or unreadable.
    private(set) var driveProblem: OfflineLibrary?

    var missingDriveName: String? { driveProblem?.volumeName }

    private func computeDriveProblem() -> OfflineLibrary? {
        if let saved = settings.selectedInstallationPath,
           !installations.contains(where: { $0.directory.path(percentEncoded: false) == saved }),
           let problem = OfflineLibrary.classify(saved) {
            return problem
        }
        return installations.isEmpty ? offlineLibraries.first : nil
    }

    let library = ModLibraryModel()
    let gameSettings = GameSettingsModel()
    let browser = ServerBrowserModel()
    let downloader = WorkshopDownloader()

    private(set) var isBootstrapped = false
    private(set) var runningProcess: Process?
    var statusMessage: String?
    var alert: AlertPayload?
    /// Pending "this server needs mods you do not have" prompt.
    var pendingJoin: PendingJoin?

    private let store = SettingsStore()
    private let locator = SteamLocator()
    private let launcher = GameLauncher()

    struct AlertPayload: Identifiable {
        var id = UUID()
        var title: String
        var message: String
        var isError = true
    }

    struct PendingJoin: Identifiable {
        var id: ServerAddress { server.address }
        var server: GameServer
        var missing: [ServerMod]
        var present: [ServerMod]
        /// The server never answered the mod-list query, so we cannot tell what it needs.
        var modListUnavailable = false
        var retryFailed = false
        var password: String = ""
    }

    init() {
        self.settings = store.load()
    }

    // MARK: - Startup

    func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        installTerminationHandler()
        observeGameLifecycle()
        observeDrives()

        // A finished download changes what is on disk, so rescan instead of making the
        // user press Rescan before their new mods show up.
        downloader.onFinished = { [weak self] in
            Task { @MainActor in
                await self?.rescanMods()
                self?.downloadsFinished()
            }
        }

        library.enabledIDs = settings.enabledModIDs
        browser.favourites = Set(settings.favouriteServers)
        browser.recents = settings.recentServers
        browser.filter.hideEmpty = settings.hideEmptyServers
        browser.filter.hideFull = settings.hideFullServers
        browser.filter.hidePasswordProtected = settings.hidePasswordProtected
        if !settings.sortRules.isEmpty { browser.sortRules = settings.sortRules }

        await detectInstallations()
        await rescanMods()

        if settings.autoRefreshOnOpen {
            browser.refresh(settings: settings)
        }
    }

    /// Saves settings synchronously when the app quits.
    ///
    /// Writes are debounced, so without this anything changed in the last fraction of a
    /// second — a tab switch, a favourite, a newly enabled mod — dies with the process.
    private func installTerminationHandler() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.store.save(self.settings)
            }
        }
    }

    /// Rescans the filesystem for Steam libraries and Arma installs.
    func detectInstallations() async {
        let locator = self.locator
        let custom = settings.customInstallPaths.map { URL(filePath: $0) }
        let found = await Task.detached(priority: .userInitiated) {
            let libraries = locator.discoverLibraries()
            return (
                libraries,
                locator.discoverInstallations(in: libraries, customDirectories: custom),
                locator.offlineLibraries()
            )
        }.value

        libraries = found.0
        installations = found.1
        offlineLibraries = found.2
        // The Steam client route needs libsteam_api.dylib, which ships with the game.
        let dylib = SteamClientServerList.locateDylib(installations: installations)
        browser.steamDylib = dylib
        downloader.steamDylib = dylib

        if let saved = settings.selectedInstallationPath,
           let match = installations.first(where: {
               $0.directory.path(percentEncoded: false) == saved
           }) {
            selectedInstallation = match
        } else if let saved = settings.selectedInstallationPath,
                  OfflineLibrary.classify(saved) != nil {
            // The usual drive is unplugged: use what is here, but keep remembering it.
            persistsSelection = false
            selectedInstallation = installations.first
            persistsSelection = true
        } else {
            // The remembered folder is gone for good (the game was moved): follow it.
            selectedInstallation = installations.first
        }

        gameSettings.refresh(installation: selectedInstallation)
        refreshGameRunning()
        refreshAppleSiliconStatus()

        driveProblem = computeDriveProblem()
        // The drive problem has its own banner; the status line only covers the rest.
        if installations.isEmpty, driveProblem == nil {
            statusMessage = "No Arma 3 install found. Choose its folder in Settings."
        } else {
            statusMessage = nil
        }
    }

    // MARK: - Drives

    /// Rescans when a drive comes or goes, so plugging in the external disk is enough.
    private func observeDrives() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task {
                        let before = self.selectedInstallation?.directory
                        await self.detectInstallations()
                        if self.selectedInstallation?.directory != before {
                            await self.rescanMods()
                        }
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckDriveIfNeeded() }
        }
    }

    /// Rechecks a blocked or missing drive whenever the launcher comes back to the front:
    /// allowing access in System Settings sends no notification of its own.
    func recheckDriveIfNeeded() {
        guard driveProblem != nil || installations.isEmpty else { return }
        Task {
            await detectInstallations()
            if selectedInstallation != nil { await rescanMods() }
        }
    }

    /// Adds an Arma 3 folder by hand. Returns false when it does not contain the game.
    @discardableResult
    func addCustomInstallation(_ url: URL) async -> Bool {
        guard SteamLocator.isArmaDirectory(url) else {
            alert = AlertPayload(
                title: "Not an Arma 3 folder",
                message: "“\(url.lastPathComponent)” has no ArmA3.app or ArmA3 AS Native.app inside. Choose the “Arma 3” folder in steamapps/common."
            )
            return false
        }
        let path = url.path(percentEncoded: false)
        if !settings.customInstallPaths.contains(path) {
            settings.customInstallPaths.append(path)
        }
        settings.selectedInstallationPath = path
        await detectInstallations()
        await rescanMods()
        return true
    }

    func removeCustomInstallation(_ path: String) async {
        settings.customInstallPaths.removeAll { $0 == path }
        await detectInstallations()
        await rescanMods()
    }

    // MARK: - Apple Silicon build on macOS 27

    func refreshAppleSiliconStatus() {
        guard let installation = selectedInstallation,
              let patch = AppleSiliconPatch.forInstallation(installation)
        else {
            appleSiliconStatus = .notNeeded
            return
        }
        let status = patch.status()
        appleSiliconStatus = status
    }

    /// Patches `ArmA3 AS Native.app` so it starts on macOS 27. Returns true on success.
    @discardableResult
    func fixAppleSiliconBuild() async -> Bool {
        guard let installation = selectedInstallation,
              let patch = AppleSiliconPatch.forInstallation(installation),
              !isPatchingAppleSilicon
        else { return false }

        isPatchingAppleSilicon = true
        statusMessage = "Fixing the Apple Silicon build for macOS 27…"
        defer { isPatchingAppleSilicon = false }

        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Result { try patch.apply() }
        }.value
        refreshAppleSiliconStatus()

        switch result {
        case .success:
            statusMessage = nil
            return true
        case let .failure(error):
            statusMessage = nil
            alert = AlertPayload(
                title: "Could not fix the Apple Silicon build",
                message: error.localizedDescription
            )
            return false
        }
    }

    func rescanMods() async {
        await library.scan(
            installation: selectedInstallation,
            extraDirectories: settings.extraModDirectories.map { URL(filePath: $0) },
            includeOfficial: settings.showOfficialMods
        )
        browser.installedWorkshopIDs = Set(library.mods.compactMap(\.publishedFileID))
        persistModSelection()
    }

    // MARK: - Persistence bridges

    /// The sub-models own their own state; mirror the persistent parts back into settings.
    func persistModSelection() {
        settings.enabledModIDs = library.enabledIDs
    }

    func persistBrowserState() {
        settings.favouriteServers = Array(browser.favourites).sorted()
        settings.recentServers = browser.recents
        settings.hideEmptyServers = browser.filter.hideEmpty
        settings.hideFullServers = browser.filter.hideFull
        settings.hidePasswordProtected = browser.filter.hidePasswordProtected
        settings.sortRules = browser.sortRules
    }

    // MARK: - Launching

    var canLaunch: Bool { selectedInstallation != nil }

    /// The mods a launch in `mode` would load.
    func mods(for mode: LaunchMode) -> [Mod] {
        mode == .vanilla ? [] : library.enabledMods
    }

    /// Builds the plan the Play button would run, for preview in the UI.
    func previewPlan(mode: LaunchMode? = nil, connect: ConnectTarget? = nil) -> LaunchPlan? {
        guard let installation = selectedInstallation else { return nil }
        let mods = mods(for: mode ?? settings.launchMode)
        return try? launcher.makePlan(
            installation: installation,
            mods: mods,
            options: settings.launchOptions,
            connect: connect,
            // The links are only made at launch, so predict them — otherwise the command
            // shown here is not the command that runs.
            linkedMods: settings.linkWorkshopMods
                ? ModLinker(installation: installation).plannedLinks(for: mods)
                : [:]
        )
    }

    /// Options for one launch. Joining a BattlEye server on the automatic build forces
    /// BattlEye on, or the arm64 build would start and the server would kick it.
    func launchOptions(requireBattlEye: Bool) -> LaunchOptions {
        var options = settings.launchOptions
        if requireBattlEye, options.macBuild == .automatic { options.useBattlEye = true }
        return options
    }

    @discardableResult
    func launch(
        mode: LaunchMode? = nil, connect: ConnectTarget? = nil, requireBattlEye: Bool = false
    ) -> Bool {
        guard let installation = selectedInstallation else {
            let message = driveProblem?.message
                ?? GameLauncher.LaunchError.noInstallation.localizedDescription
            alert = AlertPayload(title: "No Arma 3 install", message: message)
            return false
        }
        guard installation.isReachable else {
            alert = AlertPayload(
                title: "Arma 3 is unavailable",
                message: GameLauncher.LaunchError.installationOffline(
                    installation.directory.path(percentEncoded: false)
                ).localizedDescription
            )
            Task { await detectInstallations() }
            return false
        }

        let options = launchOptions(requireBattlEye: requireBattlEye)

        // The Apple Silicon build crashes at start on macOS 27 until patched. Patch first,
        // then come back here — the launch itself is quick, the patch takes a few seconds.
        if installation.executable(for: options)?.kind == .macOSAppleSilicon {
            refreshAppleSiliconStatus()
            if appleSiliconStatus == .needsPatch {
                guard settings.autoFixAppleSiliconBuild else {
                    alert = AlertPayload(
                        title: "The Apple Silicon build needs a fix",
                        message: "On macOS 27 it crashes at launch until patched. Use “Fix Apple Silicon build” in Settings, or pick the Intel build."
                    )
                    return false
                }
                Task {
                    if await fixAppleSiliconBuild() {
                        launch(mode: mode, connect: connect, requireBattlEye: requireBattlEye)
                    }
                }
                return true
            }
        }

        // Steam treats an open API session as "the game is running", which confuses the
        // real launch, so close ours first.
        downloader.releaseSteamSession()

        let mods = mods(for: mode ?? settings.launchMode)
        var linked: [String: URL] = [:]

        if settings.linkWorkshopMods, mods.contains(where: { $0.origin == .workshop }) {
            do {
                let linker = ModLinker(installation: installation)
                linked = try linker.synchronise(mods: mods).linked
            } catch {
                alert = AlertPayload(
                    title: "Could not prepare mods",
                    message: error.localizedDescription
                        + "\n\nThe game can still start with absolute mod paths."
                )
            }
        }

        do {
            let plan = try launcher.makePlan(
                installation: installation,
                mods: mods,
                options: options,
                connect: connect,
                linkedMods: linked
            )
            runningProcess = try launcher.launch(
                plan: plan,
                viaSteam: settings.launchThroughSteam
            ) { message in
                Task { @MainActor [weak self] in
                    self?.alert = AlertPayload(title: "Launch failed", message: message)
                    self?.statusMessage = nil
                }
            }
            statusMessage = connect.map { "Launching and connecting to \($0.address)…" }
                ?? "Launching Arma 3…"
            refreshGameRunning()
            return true
        } catch {
            alert = AlertPayload(title: "Launch failed", message: error.localizedDescription)
            return false
        }
    }

    // MARK: - Joining a server

    /// Works out what a server needs, then either joins straight away or raises the
    /// "missing mods" prompt.
    func prepareJoin(server: GameServer) async {
        var target = server
        if !target.modsLoaded {
            statusMessage = "Reading \(server.displayName)'s mod list…"
            target = await browser.refreshDetails(for: server.address, settings: settings) ?? server
        }
        statusMessage = nil

        // A failed rules query looks exactly like a vanilla server — both report no mods.
        // Launching on that assumption drops the player into a modded server with nothing
        // loaded, so ask instead of guessing.
        guard target.modsLoaded else {
            pendingJoin = PendingJoin(
                server: target, missing: [], present: [], modListUnavailable: true
            )
            return
        }

        let installed = Set(library.mods.compactMap(\.publishedFileID))
        let missing = target.mods.filter { !installed.contains($0.publishedFileID) }
        let present = target.mods.filter { installed.contains($0.publishedFileID) }

        guard missing.isEmpty else {
            let pending = PendingJoin(server: target, missing: missing, present: present)
            pendingJoin = pending
            // The sheet still comes up — it is where the progress lives — but nothing has
            // to be clicked: Steam is asked for the mods straight away and the join
            // continues on its own once they land.
            if settings.autoInstallServerMods, !downloader.isRunning {
                downloadMissingMods(for: pending, joinWhenReady: true)
            }
            return
        }

        applyServerModSelection(target)
        if target.isPasswordProtected {
            pendingJoin = PendingJoin(server: target, missing: [], present: present)
            return
        }
        join(server: target, password: nil)
    }

    /// Re-runs the mod-list query for the server in the join sheet.
    func retryModList() async {
        guard let join = pendingJoin else { return }
        let refreshed = await browser.refreshDetails(
            for: join.server.address, settings: settings
        )
        guard let refreshed, refreshed.modsLoaded else {
            pendingJoin?.retryFailed = true
            return
        }
        pendingJoin = nil
        await prepareJoin(server: refreshed)
    }

    /// Switches the enabled mods to exactly what the server runs, keeping the server's order.
    func applyServerModSelection(_ server: GameServer) {
        var ids: [String] = []
        for entry in server.mods {
            if let mod = library.mod(publishedFileID: entry.publishedFileID) {
                ids.append(mod.id)
            }
        }
        // Creator DLC are loaded by folder name, not workshop id. Matching on the display
        // name failed for every one of them: the server advertises "S.O.G. Prairie Fire"
        // while the folder on disk is `vn`.
        for dlc in server.dlcs where dlc.isCreatorDLC {
            if let mod = installedCreatorDLC(dlc) { ids.append(mod.id) }
        }
        library.replaceEnabled(with: ids, source: server.displayName)
        persistModSelection()
    }

    /// The locally installed folder for a Creator DLC, if it is there.
    func installedCreatorDLC(_ dlc: ServerDLC) -> Mod? {
        guard let folder = ArmaServerBrowserProtocol.creatorDLCFolders[dlc.appID] else {
            // Unknown CDLC: fall back to a name match rather than giving up.
            return library.mods.first {
                $0.origin == .bundled && $0.name.localizedCaseInsensitiveContains(dlc.name)
            }
        }
        return library.mods.first {
            $0.origin == .bundled
                && $0.folderName.compare(folder, options: .caseInsensitive) == .orderedSame
        }
    }

    /// Creator DLC a server needs that are not installed. These cannot be downloaded from
    /// the Workshop — they are paid content — so they need saying out loud.
    func missingCreatorDLC(for server: GameServer) -> [ServerDLC] {
        server.dlcs.filter { $0.isCreatorDLC && installedCreatorDLC($0) == nil }
    }

    func join(server: GameServer, password: String?) {
        browser.noteJoined(server)
        persistBrowserState()
        let target = ConnectTarget(address: server.address, password: password)
        // A server dictates its own mod set, so joining always runs the modded path —
        // even if the launcher is parked on Vanilla for solo play.
        launch(
            mode: server.mods.isEmpty ? settings.launchMode : .modded,
            connect: target,
            requireBattlEye: server.battlEye
        )
        pendingJoin = nil
    }

    // MARK: - Is the game already up?

    /// True when Arma appears to be running already.
    ///
    /// Cached rather than computed: `runningApplications` enumerates every process, and a
    /// computed property would run that on every render of the launch bar. It is refreshed
    /// from the workspace's launch/quit notifications instead, which also keeps it live.
    private(set) var isGameRunning = false

    private func refreshGameRunning() {
        if let runningProcess, runningProcess.isRunning {
            isGameRunning = true
            return
        }
        isGameRunning = runningGameApplication() != nil
    }

    private func runningGameApplication() -> NSRunningApplication? {
        guard let installation = selectedInstallation else { return nil }
        let bundles = Set(
            installation.executables
                .filter { $0.url.pathExtension == "app" }
                .map(\.url.standardizedFileURL)
        )
        guard !bundles.isEmpty else { return nil }

        return NSWorkspace.shared.runningApplications.first { application in
            guard let url = application.bundleURL?.standardizedFileURL else { return false }
            return bundles.contains(url)
        }
    }

    /// Watches for the game starting or quitting, so the Play button reflects reality
    /// without polling.
    private func observeGameLifecycle() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshGameRunning() }
            }
        }
    }

    /// Brings the running game forward instead of starting another copy.
    func focusRunningGame() {
        runningGameApplication()?.activate(options: [.activateAllWindows])
    }

    // MARK: - Player profile

    /// The Arma profile the game will start with. Without an explicit `-name=`, Arma uses
    /// its default profile.
    var activeProfile: ArmaProfile? {
        let configured = settings.launchOptions.profileName
        if let configured, !configured.isEmpty {
            return gameSettings.profiles.first { $0.name == configured }
        }
        return gameSettings.profiles.first(where: \.isDefault) ?? gameSettings.profiles.first
    }

    /// Name shown in the UI, even when the profile file has not been found yet.
    var activeProfileName: String {
        if let activeProfile { return activeProfile.name }
        let configured = settings.launchOptions.profileName
        if let configured, !configured.isEmpty { return configured }
        return "Default"
    }

    func useProfile(_ profile: ArmaProfile) {
        // The default profile is the one Arma picks with no argument at all.
        settings.launchOptions.profileName = profile.isDefault ? nil : profile.name
        gameSettings.selectedProfile = profile
    }

    func refreshProfiles() {
        gameSettings.refresh(installation: selectedInstallation)
    }

    /// The server the player most recently joined, if it is still in the browser's list.
    var lastPlayedServer: GameServer? {
        guard let key = browser.recents.first,
              let address = ServerBrowserModel.parseAddress(key)
        else { return nil }
        return browser.serversByAddress[address]
    }

    /// Starts downloading the mods a server needs.
    ///
    /// `joinWhenReady` carries the join through to the other side of the download, so an
    /// automatic install ends in the game starting rather than in another prompt.
    func downloadMissingMods(for join: PendingJoin, joinWhenReady: Bool = false) {
        let ids = join.missing.map(\.publishedFileID)
        let names = Dictionary(
            join.missing.map { ($0.publishedFileID, $0.name.isEmpty ? "Workshop item \($0.publishedFileID)" : $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        joinAfterDownload = joinWhenReady ? join.server.address : nil
        downloader.start(ids: ids, names: names)
    }

    /// Server to join once the running download finishes, if the user asked for a join.
    private var joinAfterDownload: ServerAddress?

    /// Downloads any workshop item, from the mod manager or a pasted collection link.
    func download(ids: [UInt64], names: [UInt64: String] = [:]) {
        guard !ids.isEmpty else { return }
        joinAfterDownload = nil
        downloader.start(ids: ids, names: names)
    }

    /// Runs after every download, once the library has been rescanned.
    ///
    /// A join that was waiting on mods only goes ahead when every one of them actually
    /// arrived; anything less leaves the sheet up with the failures visible.
    private func downloadsFinished() {
        guard let address = joinAfterDownload else { return }
        joinAfterDownload = nil
        guard let pending = pendingJoin, pending.server.address == address else { return }

        let installed = Set(library.mods.compactMap(\.publishedFileID))
        let stillMissing = pending.missing.filter { !installed.contains($0.publishedFileID) }
        guard stillMissing.isEmpty else {
            statusMessage = nil
            return
        }
        guard !pending.server.isPasswordProtected else {
            statusMessage = "Mods installed — enter the server password to join."
            return
        }
        applyServerModSelection(pending.server)
        join(server: pending.server, password: nil)
    }

    /// Puts back the load order from before the last server join or preset.
    func restorePreviousLoadOrder() {
        guard library.canRestorePreviousOrder else { return }
        library.restorePreviousOrder()
        persistModSelection()
        statusMessage = "Load order restored."
    }

    /// Re-downloads every mod with a newer version on the Workshop.
    func updateOutdatedMods() {
        let outdated = library.outdatedMods
        guard !outdated.isEmpty else {
            statusMessage = "All Workshop mods are up to date."
            return
        }
        let ids = outdated.compactMap(\.publishedFileID)
        let names = Dictionary(
            outdated.compactMap { mod in mod.publishedFileID.map { ($0, mod.name) } },
            uniquingKeysWith: { first, _ in first }
        )
        download(ids: ids, names: names)
    }

    /// Resolves a Workshop collection URL or id into its items and queues them.
    func importCollection(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let id = PresetHTML.workshopID(fromURL: trimmed) ?? UInt64(trimmed)
        guard let id else {
            alert = AlertPayload(
                title: "Not a collection link",
                message: "Paste a Steam Workshop collection URL or its numeric id."
            )
            return
        }
        do {
            let api = SteamWorkshopAPI()
            let items = try await api.collectionItems(collectionID: id)
            guard !items.isEmpty else {
                alert = AlertPayload(
                    title: "Empty collection",
                    message: "Steam returned no items for collection \(id).",
                    isError: false
                )
                return
            }
            let details = (try? await api.details(for: items)) ?? [:]
            let names = details.mapValues(\.title)
            let installed = Set(library.mods.compactMap(\.publishedFileID))
            let missing = items.filter { !installed.contains($0) }

            // Apply the order straight away, keeping the raw workshop id for anything not
            // installed yet — the same trick presets use, so the entries resolve by
            // themselves once the downloads land. Previously a collection with missing mods
            // downloaded them and set no order at all.
            library.replaceEnabled(
                with: items.map { id in
                    library.mod(publishedFileID: id)?.id ?? String(id)
                },
                source: "collection"
            )
            persistModSelection()
            settings.launchMode = .modded

            if missing.isEmpty {
                statusMessage = "Collection applied — all \(items.count) mods were already installed."
            } else {
                statusMessage = "Collection applied. Installing \(missing.count) missing mod(s)…"
                download(ids: missing, names: names)
            }
        } catch {
            alert = AlertPayload(title: "Could not read collection", message: error.localizedDescription)
        }
    }

    // MARK: - Presets

    func savePreset(named name: String) {
        var preset = library.makePreset(named: name)
        if let index = settings.presets.firstIndex(where: {
            $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) {
            preset.id = settings.presets[index].id
            preset.createdAt = settings.presets[index].createdAt
            preset.updatedAt = .now
            settings.presets[index] = preset
        } else {
            settings.presets.append(preset)
        }
    }

    func deletePreset(_ preset: Preset) {
        settings.presets.removeAll { $0.id == preset.id }
    }

    func applyPreset(_ preset: Preset) {
        library.applyPreset(preset)
        persistModSelection()
    }

    func exportPreset(named name: String) -> String {
        PresetHTML.export(name: name, mods: library.enabledMods)
    }

    /// Imports an Arma 3 Launcher HTML preset, offering to download whatever is missing.
    func importPreset(html: String, fallbackName: String) {
        let imported = PresetHTML.parse(html: html, fallbackName: fallbackName)
        let missing = library.apply(imported: imported)
        persistModSelection()
        savePreset(named: imported.name)

        guard !missing.isEmpty else {
            statusMessage = "Imported “\(imported.name)” — all \(imported.mods.count) mods present."
            return
        }
        let ids = missing.compactMap(\.publishedFileID)
        let names = Dictionary(
            missing.compactMap { mod in mod.publishedFileID.map { ($0, mod.name) } },
            uniquingKeysWith: { first, _ in first }
        )
        if ids.isEmpty {
            alert = AlertPayload(
                title: "Some mods are missing",
                message: missing.map(\.name).joined(separator: "\n"),
                isError: false
            )
        } else {
            download(ids: ids, names: names)
        }
    }

    // MARK: - Utilities

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openInSteam(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
