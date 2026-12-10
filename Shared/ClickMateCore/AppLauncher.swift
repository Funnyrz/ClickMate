import AppKit
import Foundation
import OSLog

struct PinnedApplicationSyncSnapshot: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var updatedAt: Date
    var paths: [String]

    init(paths: [String], updatedAt: Date = .now) {
        self.version = Self.currentVersion
        self.updatedAt = updatedAt
        self.paths = PinnedApplicationPathPolicy.normalizedPaths(paths)
    }
}

enum PinnedApplicationPathPolicy {
    static func sanitizedPaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.compactMap { path in
            guard let sanitizedPath = sanitizedPath(path),
                  seen.insert(sanitizedPath).inserted
            else {
                return nil
            }
            return sanitizedPath
        }
    }

    static func sanitizedPath(_ path: String) -> String? {
        guard (path as NSString).isAbsolutePath else { return nil }
        let applicationURL = URL(fileURLWithPath: path).standardizedFileURL
        guard applicationURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame else {
            return nil
        }
        return applicationURL.path
    }

    static func normalizedPaths(
        _ paths: [String],
        fileManager: FileManager = .default
    ) -> [String] {
        var seen = Set<String>()
        return paths.compactMap { path in
            guard let normalizedPath = normalizedPath(path, fileManager: fileManager),
                  seen.insert(normalizedPath).inserted
            else {
                return nil
            }
            return normalizedPath
        }
    }

    static func normalizedPath(
        _ path: String,
        fileManager: FileManager = .default
    ) -> String? {
        guard let sanitizedPath = sanitizedPath(path) else { return nil }
        let applicationURL = URL(fileURLWithPath: sanitizedPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: applicationURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              Bundle(url: applicationURL) != nil
        else {
            return nil
        }
        return applicationURL.path
    }
}

/// Monitoring hints only. Bookmarks and file access remain in the main app.
/// The named pasteboard is not an authenticated source of authorization.
struct FinderFolderSyncSnapshot: Codable, Equatable {
    var version = 1
    var updatedAt: Date
    var paths: [String]

    init(paths: [String], updatedAt: Date = .now) {
        self.paths = paths
        self.updatedAt = updatedAt
    }
}

enum FinderFolderSyncStore {
    static let notificationName = "\(AppConstants.bundleIdentifier).finderFoldersChanged"
    static let pasteboardName = NSPasteboard.Name("\(AppConstants.bundleIdentifier).finder-folders")
    static let pasteboardType = NSPasteboard.PasteboardType("\(AppConstants.bundleIdentifier).finder-folders+json")
    private static let maximumPayloadSize = 256 * 1024

    static var defaultCacheFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClickMate", isDirectory: true)
            .appendingPathComponent("FinderFolderSync.json")
    }

    @discardableResult
    static func publish(
        preferences: ClickMatePreferences,
        updatedAt: Date = .now,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> Bool {
        let paths = Array(Set(preferences.monitoredFolderPaths.filter {
            !(preferences.monitoredFolderBookmarks[$0]?.isEmpty ?? true)
                && MonitoredFolderPolicy.isAllowedExplicitMonitoringPath($0)
        }.map { MonitoredFolderPolicy.canonicalPath(for: URL(fileURLWithPath: $0, isDirectory: true)) })).sorted()
        guard paths.count <= 256 else { return false }
        let snapshot = FinderFolderSyncSnapshot(paths: paths, updatedAt: updatedAt)
        guard let data = try? JSONEncoder().encode(snapshot), data.count <= maximumPayloadSize else { return false }
        let pasteboard = NSPasteboard(name: pasteboardName)
        // Also notify on startup: an extension may have started from a stale cache.
        if decode(pasteboard.data(forType: pasteboardType))?.paths != paths {
            pasteboard.clearContents()
            guard pasteboard.setData(data, forType: pasteboardType) else { return false }
        }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notificationName as CFString), nil, nil, true
        )
        return true
    }

    static func synchronizedPaths(
        cacheFileURL: URL = defaultCacheFileURL,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> [String]? {
        let published = decode(NSPasteboard(name: pasteboardName).data(forType: pasteboardType))
        let cached = decode(try? Data(contentsOf: cacheFileURL))
        // Live state wins even after a clock change. An empty list is a removal,
        // and must replace the cache rather than resurrecting old directories.
        if let published {
            if published != cached, let data = try? JSONEncoder().encode(published) {
                do {
                    try FileManager.default.createDirectory(
                        at: cacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    try data.write(to: cacheFileURL, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheFileURL.path)
                } catch {
                    // Session monitoring can still work; a later refresh retries persistence.
                    Logger(subsystem: AppConstants.bundleIdentifier, category: "FinderSync")
                        .error("Could not persist Finder folder configuration")
                }
            }
            return published.paths
        }
        return cached?.paths
    }

    private static func decode(_ data: Data?) -> FinderFolderSyncSnapshot? {
        guard let data, data.count <= maximumPayloadSize,
              var snapshot = try? JSONDecoder().decode(FinderFolderSyncSnapshot.self, from: data),
              snapshot.version == 1, snapshot.paths.count <= 256,
              snapshot.paths.allSatisfy({
                  $0.utf8.count <= 4096 && !$0.contains("\0")
                      && MonitoredFolderPolicy.isAllowedExplicitMonitoringPath($0)
              }) else { return nil }
        snapshot.paths = Array(Set(snapshot.paths.map {
            MonitoredFolderPolicy.canonicalPath(for: URL(fileURLWithPath: $0, isDirectory: true))
        })).sorted()
        return snapshot
    }
}

/// Display settings for installations without a shared App Group. The main app
/// resolves template IDs against its own preferences when handling actions.
struct FinderMenuSyncSnapshot: Codable, Equatable {
    struct Template: Codable, Equatable {
        let id: String
        let displayName: String

        var menuTemplate: FileTemplate {
            FileTemplate(id: id, displayName: displayName, fileExtension: "", defaultBasename: "Untitled", contents: "")
        }
    }

    static let currentVersion = 1

    let version: Int
    let enabledCommands: Set<MenuCommand>
    let menuCommandOrder: [MenuCommand]
    let foldedMenuGroups: Set<MenuCommandGroup>
    let topLevelShortcutCommands: Set<MenuCommand>
    let topLevelShortcutTemplateIDs: Set<String>
    let removedMenuCommands: Set<MenuCommand>
    let templates: [Template]
    let detectedApplicationOrder: [String]
    let removedDetectedApplicationBundleIDs: Set<String>
    let language: AppLanguage
    let finderToolsEnabled: Bool

    init(preferences: ClickMatePreferences) {
        version = Self.currentVersion
        enabledCommands = preferences.enabledCommands
        menuCommandOrder = preferences.menuCommandOrder
        foldedMenuGroups = preferences.foldedMenuGroups
        topLevelShortcutCommands = preferences.topLevelShortcutCommands
        topLevelShortcutTemplateIDs = preferences.topLevelShortcutTemplateIDs
        removedMenuCommands = preferences.removedMenuCommands
        templates = preferences.templates.map { Template(id: $0.id, displayName: $0.displayName) }
        detectedApplicationOrder = preferences.detectedApplicationOrder
        removedDetectedApplicationBundleIDs = preferences.removedDetectedApplicationBundleIDs
        language = preferences.language
        finderToolsEnabled = preferences.finderToolsEnabled
    }

    func applying(to preferences: ClickMatePreferences) -> ClickMatePreferences {
        var updated = preferences
        updated.enabledCommands = enabledCommands.subtracting(removedMenuCommands)
        updated.menuCommandOrder = ClickMatePreferences.normalizedMenuCommandOrder(menuCommandOrder)
        updated.foldedMenuGroups = foldedMenuGroups
        updated.topLevelShortcutCommands = topLevelShortcutCommands.subtracting(removedMenuCommands)
        updated.topLevelShortcutTemplateIDs = topLevelShortcutTemplateIDs.intersection(templates.map(\.id))
        updated.removedMenuCommands = removedMenuCommands
        updated.templates = templates.map(\.menuTemplate)
        updated.detectedApplicationOrder = AppDetector.normalizedApplicationOrder(detectedApplicationOrder)
        updated.removedDetectedApplicationBundleIDs = removedDetectedApplicationBundleIDs.intersection(AppDetector.defaultApplicationOrder)
        updated.language = language
        updated.finderToolsEnabled = finderToolsEnabled
        return updated
    }

    fileprivate var isValid: Bool {
        version == Self.currentVersion
            && Set(templates.map(\.id)).count == templates.count
            && templates.allSatisfy {
                !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !$0.id.contains("\0")
                    && $0.menuTemplate.validationError == nil
            }
    }
}

enum FinderMenuSyncStore {
    static let notificationName = "\(AppConstants.bundleIdentifier).finderMenuChanged"
    static let pasteboardName = NSPasteboard.Name("\(AppConstants.bundleIdentifier).finder-menu")
    static let pasteboardType = NSPasteboard.PasteboardType("\(AppConstants.bundleIdentifier).finder-menu+json")
    private static let maximumPayloadSize = 256 * 1024

    static var defaultCacheFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClickMate", isDirectory: true)
            .appendingPathComponent("FinderMenuSync.json")
    }

    @discardableResult
    static func publish(
        preferences: ClickMatePreferences,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> Bool {
        let snapshot = FinderMenuSyncSnapshot(preferences: preferences)
        guard snapshot.isValid,
              let data = try? JSONEncoder().encode(snapshot), data.count <= maximumPayloadSize
        else { return false }

        let pasteboard = NSPasteboard(name: pasteboardName)
        if decode(pasteboard.data(forType: pasteboardType)) == snapshot { return true }
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: pasteboardType) else { return false }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notificationName as CFString), nil, nil, true
        )
        return true
    }

    static func synchronizedSnapshot(
        cacheFileURL: URL = defaultCacheFileURL,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> FinderMenuSyncSnapshot? {
        Reader(cacheFileURL: cacheFileURL, pasteboardName: pasteboardName).snapshot()
    }

    /// Finder calls this on the main queue. Decode only when the pasteboard changes.
    final class Reader {
        private let cacheFileURL: URL
        private let pasteboard: NSPasteboard
        private var didLoadCache = false
        private var lastChangeCount: Int?
        private var lastSnapshot: FinderMenuSyncSnapshot?
        private var cachedSnapshot: FinderMenuSyncSnapshot?

        init(
            cacheFileURL: URL = FinderMenuSyncStore.defaultCacheFileURL,
            pasteboardName: NSPasteboard.Name = FinderMenuSyncStore.pasteboardName
        ) {
            self.cacheFileURL = cacheFileURL
            pasteboard = NSPasteboard(name: pasteboardName)
        }

        func snapshot() -> FinderMenuSyncSnapshot? {
            let changeCount = pasteboard.changeCount
            if changeCount == lastChangeCount { return lastSnapshot }
            if !didLoadCache {
                cachedSnapshot = FinderMenuSyncStore.loadCachedSnapshot(from: cacheFileURL)
                lastSnapshot = cachedSnapshot
                didLoadCache = true
            }

            let data = pasteboard.data(forType: pasteboardType)
            // A publisher may be between clearing the board and setting its data.
            // Only memoize a change count after reading a valid publication.
            if let data, let published = FinderMenuSyncStore.decode(data) {
                lastChangeCount = changeCount
                if published != cachedSnapshot, FinderMenuSyncStore.writeCache(data, to: cacheFileURL) {
                    cachedSnapshot = published
                }
                lastSnapshot = published
            }
            return lastSnapshot
        }
    }

    private static func decode(_ data: Data?) -> FinderMenuSyncSnapshot? {
        guard let data, data.count <= maximumPayloadSize,
              let snapshot = try? JSONDecoder().decode(FinderMenuSyncSnapshot.self, from: data),
              snapshot.isValid else { return nil }
        return snapshot
    }

    private static func loadCachedSnapshot(from url: URL) -> FinderMenuSyncSnapshot? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        return decode(try? file.read(upToCount: maximumPayloadSize + 1))
    }

    private static func writeCache(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            Logger(subsystem: AppConstants.bundleIdentifier, category: "FinderSync")
                .error("Could not persist Finder menu settings")
            return false
        }
    }
}

enum PinnedApplicationSyncStore {
    static let notificationName = "\(AppConstants.bundleIdentifier).pinnedApplicationsChanged"
    static let pasteboardName = NSPasteboard.Name("\(AppConstants.bundleIdentifier).pinned-applications")
    static let pasteboardType = NSPasteboard.PasteboardType("\(AppConstants.bundleIdentifier).pinned-applications+json")

    static var defaultCacheFileURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("ClickMate", isDirectory: true)
            .appendingPathComponent("PinnedApplicationSync.json")
    }

    @discardableResult
    static func publish(
        paths: [String],
        updatedAt: Date = .now,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> Bool {
        let snapshot = PinnedApplicationSyncSnapshot(paths: paths, updatedAt: updatedAt)
        let pasteboard = NSPasteboard(name: pasteboardName)
        if loadPublishedSnapshot(from: pasteboard)?.paths == snapshot.paths {
            return true
        }

        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: pasteboardType) else { return false }
        postNotification()
        return true
    }

    static func synchronizedPaths(
        cacheFileURL: URL = defaultCacheFileURL,
        pasteboardName: NSPasteboard.Name = pasteboardName
    ) -> [String]? {
        let publishedSnapshot = loadPublishedSnapshot(
            from: NSPasteboard(name: pasteboardName)
        )
        let cachedSnapshot = loadCachedSnapshot(from: cacheFileURL)
        let latestSnapshot: PinnedApplicationSyncSnapshot?
        if let publishedSnapshot {
            if let cachedSnapshot,
               cachedSnapshot.updatedAt > publishedSnapshot.updatedAt {
                latestSnapshot = cachedSnapshot
            } else {
                latestSnapshot = publishedSnapshot
            }
        } else {
            latestSnapshot = cachedSnapshot
        }

        guard let latestSnapshot else { return nil }
        if publishedSnapshot == latestSnapshot,
           cachedSnapshot != latestSnapshot {
            writeCache(latestSnapshot, to: cacheFileURL)
        }
        return latestSnapshot.paths
    }

    private static func loadPublishedSnapshot(
        from pasteboard: NSPasteboard
    ) -> PinnedApplicationSyncSnapshot? {
        guard let data = pasteboard.data(forType: pasteboardType) else { return nil }
        return decodeValidatedSnapshot(from: data)
    }

    private static func loadCachedSnapshot(
        from fileURL: URL
    ) -> PinnedApplicationSyncSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return decodeValidatedSnapshot(from: data)
    }

    private static func decodeValidatedSnapshot(
        from data: Data
    ) -> PinnedApplicationSyncSnapshot? {
        guard var snapshot = try? JSONDecoder().decode(PinnedApplicationSyncSnapshot.self, from: data),
              snapshot.version == PinnedApplicationSyncSnapshot.currentVersion
        else {
            return nil
        }
        snapshot.paths = PinnedApplicationPathPolicy.sanitizedPaths(snapshot.paths)
        return snapshot
    }

    private static func writeCache(
        _ snapshot: PinnedApplicationSyncSnapshot,
        to fileURL: URL
    ) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            assertionFailure("Could not cache pinned applications: \(error.localizedDescription)")
        }
    }

    private static func postNotification() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notificationName as CFString),
            nil,
            nil,
            true
        )
    }
}

struct ApplicationOpenRoute: Equatable {
    static let host = "openApplication"

    var command: MenuCommand?
    var applicationPath: String?
    var urls: [URL]

    static func url(command: MenuCommand, urls: [URL]) -> URL? {
        routeURL(
            queryItems: [URLQueryItem(name: "command", value: command.rawValue)],
            urls: urls
        )
    }

    static func url(pinnedApplicationPath: String, urls: [URL]) -> URL? {
        guard let applicationPath = PinnedApplicationPathPolicy.sanitizedPath(pinnedApplicationPath) else {
            return nil
        }
        return routeURL(
            queryItems: [URLQueryItem(name: "applicationPath", value: applicationPath)],
            urls: urls
        )
    }

    init?(url: URL) {
        guard url.scheme == AppConstants.urlScheme,
              url.host == Self.host,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            return nil
        }
        let queryItems = components.queryItems ?? []
        let command = queryItems
            .first { $0.name == "command" }?
            .value
            .flatMap(MenuCommand.init(rawValue:))
        let applicationPath = queryItems
            .first { $0.name == "applicationPath" }?
            .value
            .flatMap(PinnedApplicationPathPolicy.sanitizedPath)
        guard (command == nil) != (applicationPath == nil) else { return nil }

        let urls = queryItems
            .filter { $0.name == "url" }
            .compactMap(\.value)
            .compactMap(URL.init(string:))
            .filter(\.isFileURL)
        guard !urls.isEmpty else { return nil }

        self.command = command
        self.applicationPath = applicationPath
        self.urls = urls
    }

    static func isAuthorizedPinnedApplication(
        path: String,
        pinnedApplicationPaths: [String]
    ) -> Bool {
        guard let normalizedPath = PinnedApplicationPathPolicy.normalizedPath(path) else {
            return false
        }
        return PinnedApplicationPathPolicy.normalizedPaths(pinnedApplicationPaths)
            .contains(normalizedPath)
    }

    private static func routeURL(
        queryItems: [URLQueryItem],
        urls: [URL]
    ) -> URL? {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return nil }
        var components = URLComponents()
        components.scheme = AppConstants.urlScheme
        components.host = host
        components.queryItems = queryItems + urls.map {
            URLQueryItem(name: "url", value: $0.absoluteString)
        }
        return components.url
    }
}

enum ArchiveEditorRoute {
    static func supports(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return ["jar", "zip"].contains(url.pathExtension.lowercased())
    }
}

enum FinderActionRoute: Equatable {
    private enum Host {
        static let createFile = "createFile"
        static let copyHash = "copyHash"
        static let openHere = "openHere"
        static let compress = "compress"
        static let batchFileAction = "batchFileAction"
        static let editArchive = "editArchive"
        static let toggleHiddenFiles = "toggleHiddenFiles"
    }

    case createFile(templateID: String, directory: URL)
    case copyHash(algorithm: HashAlgorithm, urls: [URL])
    case openHere(command: MenuCommand, directory: URL)
    case compress(urls: [URL])
    case batchFileAction(command: MenuCommand, urls: [URL])
    case editArchive(url: URL)
    case toggleHiddenFiles

    var url: URL? {
        switch self {
        case .createFile(let templateID, let directory):
            guard !templateID.isEmpty else { return nil }
            return Self.routeURL(
                host: Host.createFile,
                queryItems: [URLQueryItem(name: "template", value: templateID)],
                urls: [directory]
            )
        case .copyHash(let algorithm, let urls):
            return Self.routeURL(
                host: Host.copyHash,
                queryItems: [URLQueryItem(name: "algorithm", value: algorithm.rawValue)],
                urls: urls
            )
        case .openHere(let command, let directory):
            guard Self.isAllowedOpenHereCommand(command) else { return nil }
            return Self.routeURL(
                host: Host.openHere,
                queryItems: [URLQueryItem(name: "command", value: command.rawValue)],
                urls: [directory]
            )
        case .compress(let urls):
            return Self.routeURL(host: Host.compress, queryItems: [], urls: urls)
        case .batchFileAction(let command, let urls):
            guard Self.isAllowedBatchFileAction(command), !urls.isEmpty else { return nil }
            return Self.routeURL(
                host: Host.batchFileAction,
                queryItems: [URLQueryItem(name: "command", value: command.rawValue)],
                urls: urls
            )
        case .editArchive(let url):
            guard ArchiveEditorRoute.supports(url) else { return nil }
            return Self.routeURL(host: Host.editArchive, queryItems: [], urls: [url])
        case .toggleHiddenFiles:
            return Self.routeURL(host: Host.toggleHiddenFiles, queryItems: [], urls: [])
        }
    }

    var pendingCommand: PendingCommand {
        switch self {
        case .createFile(let templateID, let directory):
            PendingCommand.createFile(templateID: templateID, directoryURL: directory)
        case .copyHash(let algorithm, let urls):
            PendingCommand.copyHash(algorithm: algorithm, urls: urls)
        case .openHere(let command, let directory):
            PendingCommand.openHere(command: command, directoryURL: directory)
        case .compress(let urls):
            PendingCommand.compress(urls: urls)
        case .batchFileAction(let command, let urls):
            PendingCommand.batchFileAction(command: command, urls: urls)
        case .editArchive(let url):
            PendingCommand.editArchive(url: url)
        case .toggleHiddenFiles:
            PendingCommand.toggleHiddenFiles()
        }
    }

    var requiresVisibleWindow: Bool {
        switch self {
        case .editArchive, .compress, .copyHash, .batchFileAction: return true
        default: return false
        }
    }

    init?(url: URL) {
        guard url.scheme == AppConstants.urlScheme,
              let host = url.host,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            return nil
        }
        let queryItems = components.queryItems ?? []
        let requestItems = queryItems.filter { $0.name == "requestID" }
        guard requestItems.isEmpty || (
            requestItems.count == 1 && requestItems[0].value.flatMap(UUID.init(uuidString:)) != nil
        ) else { return nil }
        let actionItems = queryItems.filter { $0.name != "requestID" }

        switch host {
        case Host.createFile:
            guard let templateID = Self.singleValue(named: "template", in: queryItems),
                  !templateID.isEmpty,
                  let directory = Self.fileURLs(in: queryItems, expectedCount: 1)?.first
            else {
                return nil
            }
            self = .createFile(templateID: templateID, directory: directory)
        case Host.copyHash:
            guard let algorithmValue = Self.singleValue(named: "algorithm", in: queryItems),
                  let algorithm = HashAlgorithm(rawValue: algorithmValue),
                  let urls = Self.fileURLs(in: queryItems),
                  !urls.isEmpty
            else {
                return nil
            }
            self = .copyHash(algorithm: algorithm, urls: urls)
        case Host.openHere:
            guard let commandValue = Self.singleValue(named: "command", in: queryItems),
                  let command = MenuCommand(rawValue: commandValue),
                  Self.isAllowedOpenHereCommand(command),
                  let directory = Self.fileURLs(in: queryItems, expectedCount: 1)?.first
            else {
                return nil
            }
            self = .openHere(command: command, directory: directory)
        case Host.compress:
            guard let urls = Self.fileURLs(in: queryItems), !urls.isEmpty else { return nil }
            self = .compress(urls: urls)
        case Host.batchFileAction:
            guard let commandValue = Self.singleValue(named: "command", in: queryItems),
                  let command = MenuCommand(rawValue: commandValue),
                  Self.isAllowedBatchFileAction(command),
                  let urls = Self.fileURLs(in: queryItems), !urls.isEmpty
            else { return nil }
            self = .batchFileAction(command: command, urls: urls)
        case Host.editArchive:
            guard let url = Self.fileURLs(in: queryItems, expectedCount: 1)?.first,
                  ArchiveEditorRoute.supports(url)
            else {
                return nil
            }
            self = .editArchive(url: url)
        case Host.toggleHiddenFiles:
            guard actionItems.isEmpty else { return nil }
            self = .toggleHiddenFiles
        default:
            return nil
        }
    }

    private static func routeURL(
        host: String,
        queryItems: [URLQueryItem],
        urls: [URL]
    ) -> URL? {
        guard urls.allSatisfy(\.isFileURL) else { return nil }
        var components = URLComponents()
        components.scheme = AppConstants.urlScheme
        components.host = host
        components.queryItems = [URLQueryItem(name: "requestID", value: UUID().uuidString)] + queryItems + urls.map {
            URLQueryItem(name: "url", value: $0.absoluteString)
        }
        return components.url
    }

    private static func singleValue(named name: String, in queryItems: [URLQueryItem]) -> String? {
        let values = queryItems.filter { $0.name == name }.compactMap(\.value)
        guard values.count == 1 else { return nil }
        return values[0]
    }

    private static func fileURLs(
        in queryItems: [URLQueryItem],
        expectedCount: Int? = nil
    ) -> [URL]? {
        let values = queryItems.filter { $0.name == "url" }.compactMap(\.value)
        if let expectedCount, values.count != expectedCount {
            return nil
        }
        let urls = values.compactMap(URL.init(string:))
        guard urls.count == values.count, urls.allSatisfy(\.isFileURL) else { return nil }
        return urls
    }

    private static func isAllowedOpenHereCommand(_ command: MenuCommand) -> Bool {
        command == .openTerminal || command == .openITerm
    }

    private static func isAllowedBatchFileAction(_ command: MenuCommand) -> Bool {
        command == .duplicateTimestamp || command == .createAlias || command == .moveToNewFolder
    }
}

enum AppLauncher {
    @discardableResult
    static func openTerminal(at directory: URL) -> Bool {
        let appURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else { return false }
        NSWorkspace.shared.open([directory], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    @discardableResult
    static func openBundle(identifier: String, with urls: [URL]) -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return false }
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    @discardableResult
    static func openPinnedApplication(path: String, with urls: [URL]) -> Bool {
        guard let sanitizedPath = PinnedApplicationPathPolicy.sanitizedPath(path) else { return false }
        let appURL = URL(fileURLWithPath: sanitizedPath)
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    @discardableResult
    static func openHere(command: MenuCommand, directory: URL) -> Bool {
        switch command {
        case .openTerminal:
            openTerminal(at: directory)
        case .openITerm:
            openBundle(identifier: "com.googlecode.iterm2", with: [directory])
        default:
            false
        }
    }

    @discardableResult
    static func openApplication(command: MenuCommand?, applicationPath: String?, urls: [URL]) -> Bool {
        guard let applicationURL = applicationURL(
            command: command,
            applicationPath: applicationPath
        ) else { return false }
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: applicationURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
        return true
    }

    static func openApplication(
        command: MenuCommand?,
        applicationPath: String?,
        urls: [URL],
        completion: @escaping @Sendable (Bool, String?) -> Void
    ) {
        guard !urls.isEmpty,
              urls.allSatisfy(\.isFileURL),
              let applicationURL = applicationURL(
                command: command,
                applicationPath: applicationPath
              )
        else {
            completion(false, "Invalid application or file URLs")
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: applicationURL,
            configuration: configuration
        ) { application, error in
            if let error {
                completion(false, error.localizedDescription)
            } else if application == nil {
                completion(false, "LaunchServices returned no running application")
            } else {
                completion(true, nil)
            }
        }
    }

    @discardableResult
    static func requestContainingAppToOpenApplication(
        command: MenuCommand,
        urls: [URL],
        activates: Bool = false
    ) -> Bool {
        guard let url = ApplicationOpenRoute.url(command: command, urls: urls) else {
            return false
        }
        return openContainingApp(url: url, activates: activates)
    }

    @discardableResult
    static func requestContainingAppToOpenPinnedApplication(
        path: String,
        urls: [URL],
        activates: Bool = false
    ) -> Bool {
        guard let url = ApplicationOpenRoute.url(pinnedApplicationPath: path, urls: urls) else {
            return false
        }
        return openContainingApp(url: url, activates: activates)
    }

    @discardableResult
    static func requestContainingAppToPerform(
        _ action: FinderActionRoute,
        activates: Bool = false
    ) -> Bool {
        guard let url = action.url else { return false }
        return openContainingApp(url: url, activates: activates)
    }

    @discardableResult
    static func openContainingApp(
        action: String,
        urls: [URL],
        queryItems: [URLQueryItem] = [],
        activates: Bool = true
    ) -> Bool {
        var components = URLComponents()
        components.scheme = AppConstants.urlScheme
        components.host = action
        components.queryItems = queryItems + urls.map { URLQueryItem(name: "url", value: $0.absoluteString) }
        guard let url = components.url else { return false }
        return openContainingApp(url: url, activates: activates)
    }

    private static func openContainingApp(url: URL, activates: Bool) -> Bool {
        let logger = Logger(subsystem: AppConstants.bundleIdentifier, category: "FinderDispatch")
        let action = url.host ?? "unknown"
        guard let applicationURL = containingApplicationURL(for: Bundle.main.bundleURL) else {
            logger.error("Cannot locate containing app for action=\(action, privacy: .public)")
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        // A URL-scheme lookup can select an old build with the same Bundle ID.
        // Always return to the app that actually contains this extension/Helper.
        configuration.allowsRunningApplicationSubstitution = false
        logger.notice("Dispatching action=\(action, privacy: .public) to app=\(applicationURL.path, privacy: .private)")
        NSWorkspace.shared.open([url], withApplicationAt: applicationURL, configuration: configuration) { application, error in
            if let error {
                let failure = error as NSError
                logger.error("Dispatch failed action=\(action, privacy: .public), domain=\(failure.domain, privacy: .public), code=\(failure.code)")
                ActionNotifier.notify(titleKey: "notification.failureTitle", bodyKey: "notification.openFailed")
            } else {
                logger.notice("Delivered action=\(action, privacy: .public), pid=\(application?.processIdentifier ?? 0)")
            }
        }
        // Accepted for asynchronous delivery; execution is reported by the host.
        return true
    }

    static func containingApplicationURL(
        for bundleURL: URL,
        bundleIdentifier: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> URL? {
        guard bundleURL.isFileURL else { return nil }
        var candidate = bundleURL.standardizedFileURL
        while candidate.path != "/" {
            if candidate.pathExtension == "app", bundleIdentifier(candidate) == AppConstants.bundleIdentifier {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        return nil
    }

    private static func applicationURL(
        command: MenuCommand?,
        applicationPath: String?
    ) -> URL? {
        if let applicationPath,
           let sanitizedPath = PinnedApplicationPathPolicy.sanitizedPath(applicationPath) {
            return URL(fileURLWithPath: sanitizedPath)
        }

        guard let bundleIdentifier = command?.applicationBundleIdentifier else {
            return nil
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }
}
