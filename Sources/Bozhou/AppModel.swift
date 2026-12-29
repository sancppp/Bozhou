import AppKit
import SwiftUI
import UserNotifications
import BozhouCore
import BozhouExtensions

typealias Host = BozhouCore.Host

enum Page: String, CaseIterable, Identifiable {
    case hosts, identities, snippets, pins, history, knownHosts, logs, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hosts: return L10n.tr("Hosts")
        case .identities: return L10n.tr("Keys")
        case .snippets: return L10n.tr("Snippets")
        case .pins: return L10n.tr("Pins")
        case .history: return L10n.tr("History")
        case .knownHosts: return L10n.tr("Known Hosts")
        case .logs: return L10n.tr("Logs")
        case .settings: return L10n.tr("Settings")
        }
    }
    var symbol: String {
        switch self {
        case .hosts: return "server.rack"
        case .identities: return "key.horizontal"
        case .snippets: return "curlybraces"
        case .pins: return "pin"
        case .history: return "clock.arrow.circlepath"
        case .knownHosts: return "checkmark.shield"
        case .logs: return "text.alignleft"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var paths: AppPaths
    private(set) var store: Store
    private(set) var log: AppLog
    let workingDirectory: URL
    let updater = AppUpdater()
    let plugins = PluginRegistry()
    var metadata: MetadataCoordinator { plugins.metadata }
    @Published var hosts: [Host] = [] {
        didSet { libraryRevision &+= 1; hostSearchRevision &+= 1; updateHostSearch() }
    }
    @Published var folders: [HostFolder] = []
    @Published var identities: [Identity] = []
    @Published var identityFolders: [IdentityFolder] = []
    @Published var selectedIdentityGroup = ""
    @Published var snippets: [Snippet] = []
    @Published var history: [Interaction] = [] {
        didSet { libraryRevision &+= 1 }
    }
    @Published var pins: [Pin] = [] {
        didSet { libraryRevision &+= 1 }
    }
    @Published var settings: AppSettings {
        didSet {
            if oldValue.plugins != settings.plugins {
                hostSearchRevision &+= 1; updateHostSearch()
            }
        }
    }
    @Published var page: Page = .hosts
    @Published var selectedGroup = ""
    @Published var hostSort: HostSort = .folders
    @Published var sortAscending = true
    @Published var search = "" {
        didSet { if oldValue != search { updateHostSearch() } }
    }
    @Published private(set) var hostSearchMatches: Set<UUID> = []
    @Published private(set) var isSearchingHosts = false
    private let hostSearchIndex = HostSearchIndex()
    private var hostSearchRevision = 0
    private(set) var hostSearchTask: Task<Void, Never>?
    @Published var sessions: [TerminalSession] = []
    @Published var activeSession: UUID?
    @Published var focusedSession: UUID?
    @Published var splitSession: UUID?
    @Published var splitVertical = false
    @Published var draggedSession: UUID?
    let sessionDragScope = UUID()
    @Published var editorHost: Host?
    @Published var sftpHost: Host?
    @Published var error: String?
    @Published var toast: String?
    @Published var passwordCopyHostID: UUID?
    @Published private(set) var libraryRevision = 0

    var builder: ConnectionBuilder {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BozhouAskPass").path
        let sibling = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("BozhouAskPass").path
        return ConnectionBuilder(paths: paths, askPass: FileManager.default.isExecutableFile(atPath: bundled) ? bundled : sibling)
    }
    var active: TerminalSession? { sessions.first { $0.id == activeSession } }
    var commandSession: TerminalSession? {
        guard let active else { return nil }
        if let focusedSession, focusedSession == splitSession,
           let focused = sessions.first(where: { $0.id == focusedSession }) {
            return focused
        }
        return active
    }
    func displayName(for item: Interaction) -> HostDisplayName {
        HostDisplayName(name: item.hostName, hostname: item.hostname ?? hosts.first { $0.id == item.hostID }?.displayName.hostname)
    }
    var groups: [String] { Array(Set(folders.map(\.path) + hosts.flatMap { HostTree.ancestors($0.group) })).sorted() }
    var filteredHosts: [Host] {
        HostTree.sorted(hosts.filter {
            HostTree.contains($0.group, in: selectedGroup) &&
            (search.isEmpty || hostSearchMatches.contains($0.id))
        }, by: hostSort, ascending: sortAscending)
    }
    private func updateHostSearch() {
        hostSearchTask?.cancel()
        hostSearchMatches = []
        isSearchingHosts = !search.isEmpty
        guard !search.isEmpty else { hostSearchTask = nil; return }
        let hosts = hosts, query = search, revision = hostSearchRevision, index = hostSearchIndex
        let providers = Set(plugins.metadataProviders.map(\.id))
        hostSearchTask = Task { [weak self] in
            let matches = await index.matches(hosts: hosts, enabledProviders: providers, revision: revision, query: query)
            guard !Task.isCancelled, let self, self.search == query, self.hostSearchRevision == revision else { return }
            hostSearchMatches = matches; isSearchingHosts = false
        }
    }
    deinit { hostSearchTask?.cancel() }
    var colorScheme: ColorScheme? {
        settings.appearance == "dark" ? .dark : settings.appearance == "light" ? .light : nil
    }
    init() throws {
        let env = ProcessInfo.processInfo.environment["BOZHOU_DATA_DIR"]
        workingDirectory = env == nil ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let location = env ?? UserDefaults.standard.string(forKey: "workspacePath")
        let paths = try AppPaths(root: location.map { URL(fileURLWithPath: $0) } ?? support.appendingPathComponent("Bozhou"))
        self.paths = paths
        store = try Store(url: paths.database)
        log = AppLog(paths: paths)
        settings = try store.loadSettings()
        L10n.configure(settings.language)
        L10n.configureSystemUI()
        if NSFont(name: settings.fontName, size: settings.fontSize) == nil { settings.fontName = "Menlo-Regular" }
        try reload()
        try BuiltInPlugins.register(in: plugins)
        plugins.configure(settings.plugins)
        plugins.onChange = { [weak self] in
            guard let self else { return }
            objectWillChange.send()
            hostSearchRevision &+= 1; updateHostSearch()
        }
        metadata.onSnapshot = { [weak self] id, snapshot in
            guard let self else { return }
            if try store.saveMetadata(snapshot, hostID: id) { hosts = try store.list(Host.self) }
        }
        log.write(L10n.tr("Application started"))
    }
    func reload() throws {
        hosts = try store.list(Host.self); folders = try store.list(HostFolder.self); identities = try store.list(Identity.self)
        identityFolders = try store.list(IdentityFolder.self)
        snippets = try store.list(Snippet.self); history = try store.list(Interaction.self); pins = try store.list(Pin.self)
    }
    func perform(_ action: () throws -> Void) {
        do { try action() } catch { report(error) }
    }
    func report(_ error: Error) {
        self.error = error.localizedDescription
        log.write(L10n.tr("Operation failed: \(error.localizedDescription)"), level: .error)
    }
    func copySSHCommand(_ host: Host, to clipboard: NSPasteboard = .general) {
        passwordCopyHostID = nil
        perform {
            let command = try builder.terminalCommand(for: host, hosts: hosts, identities: identities)
            clipboard.clearContents()
            guard clipboard.setString(command, forType: .string) else {
                throw BozhouError.invalid(L10n.tr("Could not copy the SSH command"))
            }
            notify(L10n.tr("SSH command copied"))
            if host.authentication == .password && !host.password.isEmpty { passwordCopyHostID = host.id }
        }
    }
    func copySSHPassword(for id: UUID, to clipboard: NSPasteboard = .general) {
        guard let host = hosts.first(where: { $0.id == id }), host.authentication == .password, !host.password.isEmpty else { return }
        let item = NSPasteboardItem()
        item.setString(host.password, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        clipboard.prepareForNewContents(with: .currentHostOnly)
        if clipboard.writeObjects([item]) {
            notify(L10n.tr("Password copied"))
        } else {
            report(BozhouError.invalid(L10n.tr("Could not copy the password")))
        }
    }
    func saveHost(_ host: Host) throws {
        var host = host
        host.group = try HostTree.normalize(host.group)
        try builder.validate(host, hosts: hosts.filter { $0.id != host.id } + [host], identities: identities)
        metadata.cancel(hostID: host.id)
        try store.saveHostPreservingObservations(host) {
            try ensureFolders(host.group)
        }
        try reload()
        if let saved = hosts.first(where: { $0.id == host.id }) { metadata.request(saved) }
        editorHost = nil; notify(L10n.tr("Host saved"))
    }
    func deleteHost(_ host: Host) {
        perform {
            guard !hosts.contains(where: { $0.id != host.id && $0.jumpHosts.contains(host.id) }) else {
                throw BozhouError.invalid(L10n.tr("This host is still used as a jump host. Remove those references first."))
            }
            metadata.cancel(hostID: host.id)
            try store.delete(Host.self, id: host.id); try reload()
        }
    }
    func connect(_ host: Host) {
        perform {
            hosts = try store.list(Host.self)
            let host = hosts.first { $0.id == host.id } ?? host
            let launch = try builder.build(host: host, hosts: hosts, identities: identities)
            let session = TerminalSession(host: host, launch: launch, settings: settings, directory: workingDirectory)
            session.makeLaunch = { [weak self] in
                guard let self else { throw BozhouError.cancelled }
                hosts = try store.list(Host.self)
                let current = hosts.first { $0.id == host.id } ?? host
                return try builder.build(host: current, hosts: hosts, identities: identities)
            }
            session.onReady = { [weak self] profile in
                guard let self, var current = try? self.store.list(Host.self).first(where: { $0.id == host.id }) else { return }
                current.lastLoginAt = Date()
                current.systemProfile = profile
                self.perform { try self.store.save(current); try self.reload() }
                self.metadata.request(current, priority: true)
            }
            session.onExit = { [weak self] message in
                self?.log.write("\(host.name): \(message)", level: .warning, category: "SSH lifecycle")
                self?.sendNotification(title: L10n.tr("Connection ended"), body: host.name)
            }
            session.onLifecycle = { [weak self] message in self?.log.write("\(host.name): \(message)", category: "SSH lifecycle") }
            addSession(session)
            log.write("Connecting \(host.name) \(host.address):\(host.port)", category: "SSH lifecycle")
        }
    }
    func localTerminal() {
        perform {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let directory = paths.sessions.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var env = ProcessInfo.processInfo.environment
            env["TERM"] = "xterm-256color"
            env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
            var local = Host(); local.shell = "/bin/zsh"
            let launch = SSHLaunch(executable: "/bin/sh", arguments: ["-c", ShellIntegration.bootstrap(host: local, token: id, local: true)], environment: env, directory: directory, token: id)
            let session = TerminalSession(host: nil, launch: launch, settings: settings, directory: workingDirectory)
            addSession(session)
        }
    }
    func addSession(_ session: TerminalSession) {
        session.diagnosticsDirectory = paths.logs
        session.onInteraction = { [weak self] interaction in self?.record(interaction) }
        session.onFocus = { [weak self, weak session] in self?.focusedSession = session?.id }
        session.onCompletion = { [weak self, weak session] in
            // Let SwiftTerm finish delivering its process callback before unmounting the view.
            DispatchQueue.main.async { [weak self, weak session] in
                guard let session else { return }
                self?.closeSession(session.id)
            }
        }
        sessions.append(session); activeSession = session.id; focusedSession = session.id; splitSession = nil
    }
    func closeSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.close()
        sessions.removeAll { $0.id == id }
        if draggedSession == id { draggedSession = nil }
        if activeSession == id {
            activeSession = splitSession.flatMap { other in sessions.first { $0.id == other }?.id } ?? sessions.last?.id
            splitSession = nil
        } else if splitSession == id { splitSession = nil }
        if focusedSession == id { focusedSession = activeSession }
        if sessions.isEmpty { page = .hosts }
    }
    func closeAll() { plugins.shutdown(); for session in sessions { session.close(immediately: true) }; sessions = []; activeSession = nil; focusedSession = nil; splitSession = nil; draggedSession = nil }
    func showWorkspace(_ page: Page? = nil) {
        activeSession = nil; splitSession = nil; focusedSession = nil; draggedSession = nil
        if let page { self.page = page }
    }
    func selectSession(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        activeSession = id; splitSession = nil; focusSession(id)
    }
    func moveSession(_ id: UUID, relativeTo target: UUID, after: Bool) {
        guard id != target, let source = sessions.firstIndex(where: { $0.id == id }),
              sessions.contains(where: { $0.id == target }) else { return }
        var reordered = sessions
        let session = reordered.remove(at: source)
        guard let destination = reordered.firstIndex(where: { $0.id == target }) else { return }
        reordered.insert(session, at: destination + (after ? 1 : 0))
        sessions = reordered
    }
    func canSplitSession(_ id: UUID, beside target: UUID) -> Bool {
        id != target && (target == activeSession || target == splitSession) &&
            sessions.contains(where: { $0.id == id }) && sessions.contains(where: { $0.id == target })
    }
    func splitSession(_ id: UUID, beside target: UUID, edge: SessionSplitEdge) {
        guard canSplitSession(id, beside: target) else { return }
        activeSession = edge.insertsFirst ? id : target
        splitSession = edge.insertsFirst ? target : id
        splitVertical = edge.vertical
        focusSession(id)
    }
    private func focusSession(_ id: UUID) {
        focusedSession = id
        DispatchQueue.main.async { [weak self] in
            guard let self, focusedSession == id, id == activeSession || id == splitSession,
                  let session = sessions.first(where: { $0.id == id }) else { return }
            session.terminal.window?.makeFirstResponder(session.terminal)
        }
    }
    func record(_ interaction: Interaction) {
        guard settings.saveHistory else { return }
        perform {
            try store.save(interaction)
            try store.trimHistory(limit: settings.historyLimit)
            history.insert(interaction, at: 0)
            if history.count > settings.historyLimit {
                history.removeLast(history.count - settings.historyLimit)
            }
        }
    }
    func pin(_ interaction: Interaction) {
        var interaction = interaction
        interaction.hostname = displayName(for: interaction).hostname
        guard !pins.contains(where: { $0.interaction.command == interaction.command && $0.interaction.output == interaction.output }) else {
            notify(L10n.tr("This command and output are already pinned")); return
        }
        perform { try store.save(Pin(interaction)); pins = try store.list(Pin.self); notify(L10n.tr("Saved to pins")) }
    }
    private func ensureFolders(_ path: String) throws {
        let existing = Set(try store.list(HostFolder.self).map(\.path))
        for path in HostTree.ancestors(path) where !existing.contains(path) { try store.save(HostFolder(path: path)) }
    }
    var identityGroups: [String] {
        Array(Set(identityFolders.flatMap { HostTree.ancestors($0.path) } + identities.flatMap { HostTree.ancestors($0.group) })).sorted()
    }
    func saveIdentity(_ key: Identity) throws {
        try store.saveIdentity(key); try reload()
    }
    func finishIdentityImport(_ key: Identity, from source: Store) throws {
        // A completed file read belongs to the workspace where the import began.
        guard store === source else { return }
        guard !key.fingerprint.isEmpty else {
            throw BozhouError.invalid(L10n.tr("Could not recognize the SSH key. Check the selected file."))
        }
        if identities.contains(where: { $0.fingerprint == key.fingerprint }) {
            notify(L10n.tr("This key has already been imported")); return
        }
        try saveIdentity(key); notify(L10n.tr("Key imported"))
    }
    func createIdentityFolder(_ path: String) {
        perform { try store.createIdentityFolder(path); try reload() }
    }
    func renameIdentityFolder(_ path: String, to destination: String) {
        perform {
            let target = try HostTree.normalize(destination)
            try store.renameIdentityFolder(path, to: target)
            settings = try store.loadSettings()
            if HostTree.contains(selectedIdentityGroup, in: path) {
                selectedIdentityGroup = target + selectedIdentityGroup.dropFirst(path.count)
            }
            try reload()
        }
    }
    func deleteIdentityFolder(_ path: String) {
        perform {
            try store.deleteIdentityFolder(path)
            settings = try store.loadSettings()
            if selectedIdentityGroup == path { selectedIdentityGroup = HostTree.parent(path) }
            try reload()
        }
    }
    func setIdentityGroupExpanded(_ path: String, expanded: Bool) {
        perform {
            var updated = settings
            if expanded { updated.expandedIdentityGroups.insert(path) }
            else { updated.expandedIdentityGroups.remove(path) }
            try store.saveSettings(updated); settings = updated
        }
    }
    func setTabPlacement(_ placement: SessionTabPlacement) {
        settings.tabPlacement = placement
        saveSettings()
    }
    func createFolder(_ path: String) {
        perform {
            let normalized = try HostTree.normalize(path)
            guard !normalized.isEmpty else { throw BozhouError.invalid(L10n.tr("Enter a folder name")) }
            try ensureFolders(normalized); try reload()
        }
    }
    func setHostGroupExpanded(_ path: String, expanded: Bool) {
        guard settings.expandedHostGroups.contains(path) != expanded else { return }
        perform {
            var updated = settings
            if expanded { updated.expandedHostGroups.insert(path) }
            else { updated.expandedHostGroups.remove(path) }
            try store.saveSettings(updated)
            settings = updated
        }
    }
    func renameFolder(_ path: String, to destination: String) {
        perform {
            let target = try HostTree.normalize(destination)
            guard !target.isEmpty, target != path, !HostTree.contains(target, in: path), !groups.contains(target) else {
                throw BozhouError.invalid(L10n.tr("Destination folder already exists or the path is invalid"))
            }
            var updated = settings
            updated.expandedHostGroups = Set(settings.expandedHostGroups.map {
                HostTree.contains($0, in: path) ? target + $0.dropFirst(path.count) : $0
            })
            try store.transaction {
                for var folder in folders where HostTree.contains(folder.path, in: path) {
                    folder.path = target + folder.path.dropFirst(path.count)
                    try store.save(folder)
                }
                for var host in hosts where HostTree.contains(host.group, in: path) {
                    host.group = target + host.group.dropFirst(path.count)
                    try store.save(host)
                }
                try ensureFolders(target)
                try store.saveSettings(updated)
            }
            settings = updated
            if HostTree.contains(selectedGroup, in: path) { selectedGroup = target + selectedGroup.dropFirst(path.count) }
            try reload()
        }
    }
    func deleteFolder(_ path: String) {
        perform {
            guard !hosts.contains(where: { HostTree.contains($0.group, in: path) }),
                  !groups.contains(where: { $0 != path && HostTree.contains($0, in: path) }) else {
                throw BozhouError.invalid(L10n.tr("Only empty folders can be deleted. Move their hosts or subfolders first."))
            }
            var updated = settings
            updated.expandedHostGroups = settings.expandedHostGroups.filter { !HostTree.contains($0, in: path) }
            try store.transaction {
                for folder in folders where folder.path == path { try store.delete(HostFolder.self, id: folder.id) }
                try store.saveSettings(updated)
            }
            settings = updated
            if selectedGroup == path { selectedGroup = HostTree.parent(path) }
            try reload()
        }
    }
    func changeDataLocation(to url: URL) {
        perform {
            guard sessions.isEmpty, sftpHost == nil else { throw BozhouError.storage(L10n.tr("Close all terminal and SFTP sessions first")) }
            guard ProcessInfo.processInfo.environment["BOZHOU_DATA_DIR"] == nil else {
                throw BozhouError.storage(L10n.tr("The data directory is set by BOZHOU_DATA_DIR. Remove that variable before changing locations."))
            }
            let copied = try WorkspaceLocation.copy(store: store, from: paths, to: url)
            let newStore = try Store(url: copied.database)
            plugins.stopWorkspace()
            store = newStore; paths = copied; log = AppLog(paths: copied)
            UserDefaults.standard.set(copied.root.path, forKey: "workspacePath")
            try reload(); notify(L10n.tr("Data location changed. Original directory retained."))
            startPlugins()
        }
    }
    func checkWorkspaceSwitch() throws {
        guard sessions.isEmpty, sftpHost == nil, editorHost == nil else {
            throw BozhouError.storage(L10n.tr("Close all terminal and SFTP sessions first"))
        }
        guard ProcessInfo.processInfo.environment["BOZHOU_DATA_DIR"] == nil else {
            throw BozhouError.storage(L10n.tr("The data directory is set by BOZHOU_DATA_DIR. Remove that variable before changing locations."))
        }
    }
    func useRestoredWorkspace(_ restored: AppPaths) throws {
        try checkWorkspaceSwitch()
        let next = try Store(url: restored.database)
        let nextSettings = try next.loadSettings()
        // Decode everything before committing the startup pointer.
        _ = try next.list(Host.self); _ = try next.list(HostFolder.self)
        _ = try next.list(Identity.self); _ = try next.list(IdentityFolder.self)
        _ = try next.list(Snippet.self); _ = try next.list(Interaction.self); _ = try next.list(Pin.self)
        plugins.stopWorkspace()
        store = next; paths = restored; log = AppLog(paths: restored); settings = nextSettings
        selectedGroup = ""; selectedIdentityGroup = ""; search = ""
        UserDefaults.standard.set(restored.root.path, forKey: "workspacePath")
        try reload()
        startPlugins()
    }
    func saveSettings() {
        perform { try store.saveSettings(settings) }
        plugins.configure(settings.plugins)
        refreshMetadata()
        for session in sessions { session.apply(settings) }
        if settings.notifications {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }
    func startPlugins() {
        plugins.configure(settings.plugins)
        refreshMetadata()
    }
    func refreshMetadata(providerID: String? = nil, force: Bool = false) {
        for host in hosts { metadata.request(host, providerID: providerID, force: force) }
    }
    func notify(_ text: String) {
        toast = text
        Task { try? await Task.sleep(for: .seconds(3)); if toast == text { toast = nil } }
    }
    func sendNotification(title: String, body: String) {
        guard settings.notifications else { return }
        let content = UNMutableNotificationContent(); content.title = title; content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
