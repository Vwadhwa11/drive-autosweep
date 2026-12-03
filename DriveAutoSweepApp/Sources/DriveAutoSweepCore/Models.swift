import Foundation

public enum BackendMode: String, Codable, CaseIterable, Identifiable {
    case auto
    case driveApp = "drive_app"
    case driveApi = "drive_api"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Drive API if signed in, else Google Drive.app)"
        case .driveApp: return "Google Drive.app (Local FileProvider)"
        case .driveApi: return "Google Drive API (Direct Cloud Upload)"
        }
    }
}

public enum ShortcutStyle: String, Codable, CaseIterable, Identifiable {
    case webloc
    case glink
    case symlink

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .webloc: return "Finder Web Shortcut (.webloc)"
        case .glink: return "Google Drive Link (.glink)"
        case .symlink: return "CloudStorage Symlink (Drive.app only)"
        }
    }
}

public enum UtilizationMetric: String, Codable, CaseIterable, Identifiable {
    case spotlightAndModified = "spotlight_and_modified"
    case modifiedOnly = "modified_only"
    case createdOnly = "created_only"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .spotlightAndModified: return "Last Opened (Spotlight) or Modified"
        case .modifiedOnly: return "Last Modified Date only"
        case .createdOnly: return "Date Added / Created only"
        }
    }
}

public enum InactivityPreset: Int, CaseIterable, Identifiable {
    case twoWeeks = 14
    case fourWeeks = 28
    case eightWeeks = 56
    case twelveWeeks = 84
    case sixMonths = 180
    case custom = -1

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .twoWeeks: return "2 Weeks (14 days)"
        case .fourWeeks: return "4 Weeks (28 days)"
        case .eightWeeks: return "8 Weeks (56 days)"
        case .twelveWeeks: return "12 Weeks (84 days)"
        case .sixMonths: return "6 Months (180 days)"
        case .custom: return "Custom"
        }
    }
}

public struct AppSweepConfig: Codable, Equatable {
    public var watchPaths: [String]
    public var staleDays: Int
    public var utilizationMetric: UtilizationMetric
    public var backend: BackendMode
    public var shortcutStyle: ShortcutStyle
    public var driveRootFolder: String
    public var minFileSizeBytes: Int64
    public var evictInDriveApp: Bool
    public var verifyChecksum: Bool
    public var maxConcurrentUploads: Int
    public var uploadChunkSizeMB: Int
    public var minFreeDiskMB: Int
    public var autoSweepOnLaunch: Bool
    public var autoSweepExecutesWithoutPrompt: Bool
    public var backgroundIntervalHours: Int // 0 = disabled
    public var launchAtLogin: Bool
    public var excludeDirNames: [String]
    public var excludeBundleExtensions: [String]
    public var excludeFileExtensions: [String]
    public var excludeFilenames: [String]
    public var stateDir: String

    public static let defaultStateDir: String = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".drive-autosweep").path
    }()

    public static let `default` = AppSweepConfig(
        watchPaths: ["~/Desktop", "~/Downloads", "~/Documents"],
        staleDays: 84,
        utilizationMetric: .spotlightAndModified,
        backend: .auto,
        shortcutStyle: .webloc,
        driveRootFolder: "MacAutoSweep",
        minFileSizeBytes: 1_048_576,
        evictInDriveApp: true,
        verifyChecksum: true,
        maxConcurrentUploads: 4,
        uploadChunkSizeMB: 16,
        minFreeDiskMB: 512,
        autoSweepOnLaunch: false,
        autoSweepExecutesWithoutPrompt: false,
        backgroundIntervalHours: 0,
        launchAtLogin: false,
        excludeDirNames: [
            ".git", ".svn", ".hg", "node_modules", ".venv", "venv",
            "__pycache__", ".Trash", "Library", ".cache", "CloudStorage"
        ],
        excludeBundleExtensions: [
            ".app", ".framework", ".bundle", ".kext", ".plugin", ".xpc",
            ".appex", ".xcodeproj", ".xcworkspace", ".photoslibrary",
            ".musiclibrary", ".tvlibrary", ".vmwarevm", ".utm", ".sparsebundle"
        ],
        excludeFileExtensions: [
            ".webloc", ".glink", ".gdoc", ".gsheet", ".gslides", ".gdrive",
            ".gsweep", ".tmp", ".part", ".crdownload", ".download"
        ],
        excludeFilenames: [".DS_Store", ".localized", "Thumbs.db", "desktop.ini"],
        stateDir: defaultStateDir
    )

    public init(
        watchPaths: [String],
        staleDays: Int,
        utilizationMetric: UtilizationMetric,
        backend: BackendMode,
        shortcutStyle: ShortcutStyle,
        driveRootFolder: String,
        minFileSizeBytes: Int64,
        evictInDriveApp: Bool,
        verifyChecksum: Bool,
        maxConcurrentUploads: Int = 8,
        uploadChunkSizeMB: Int = 32,
        minFreeDiskMB: Int = 512,
        autoSweepOnLaunch: Bool,
        autoSweepExecutesWithoutPrompt: Bool,
        backgroundIntervalHours: Int,
        launchAtLogin: Bool,
        excludeDirNames: [String],
        excludeBundleExtensions: [String],
        excludeFileExtensions: [String],
        excludeFilenames: [String],
        stateDir: String
    ) {
        self.watchPaths = watchPaths
        self.staleDays = staleDays
        self.utilizationMetric = utilizationMetric
        self.backend = backend
        self.shortcutStyle = shortcutStyle
        self.driveRootFolder = driveRootFolder
        self.minFileSizeBytes = minFileSizeBytes
        self.evictInDriveApp = evictInDriveApp
        self.verifyChecksum = verifyChecksum
        self.maxConcurrentUploads = maxConcurrentUploads
        self.uploadChunkSizeMB = uploadChunkSizeMB
        self.minFreeDiskMB = minFreeDiskMB
        self.autoSweepOnLaunch = autoSweepOnLaunch
        self.autoSweepExecutesWithoutPrompt = autoSweepExecutesWithoutPrompt
        self.backgroundIntervalHours = backgroundIntervalHours
        self.launchAtLogin = launchAtLogin
        self.excludeDirNames = excludeDirNames
        self.excludeBundleExtensions = excludeBundleExtensions
        self.excludeFileExtensions = excludeFileExtensions
        self.excludeFilenames = excludeFilenames
        self.stateDir = stateDir
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSweepConfig.default
        watchPaths = try c.decodeIfPresent([String].self, forKey: .watchPaths) ?? d.watchPaths
        staleDays = try c.decodeIfPresent(Int.self, forKey: .staleDays) ?? d.staleDays
        utilizationMetric = try c.decodeIfPresent(UtilizationMetric.self, forKey: .utilizationMetric) ?? d.utilizationMetric
        backend = try c.decodeIfPresent(BackendMode.self, forKey: .backend) ?? d.backend
        shortcutStyle = try c.decodeIfPresent(ShortcutStyle.self, forKey: .shortcutStyle) ?? d.shortcutStyle
        driveRootFolder = try c.decodeIfPresent(String.self, forKey: .driveRootFolder) ?? d.driveRootFolder
        minFileSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .minFileSizeBytes) ?? d.minFileSizeBytes
        evictInDriveApp = try c.decodeIfPresent(Bool.self, forKey: .evictInDriveApp) ?? d.evictInDriveApp
        verifyChecksum = try c.decodeIfPresent(Bool.self, forKey: .verifyChecksum) ?? d.verifyChecksum
        maxConcurrentUploads = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentUploads) ?? d.maxConcurrentUploads
        uploadChunkSizeMB = try c.decodeIfPresent(Int.self, forKey: .uploadChunkSizeMB) ?? d.uploadChunkSizeMB
        minFreeDiskMB = try c.decodeIfPresent(Int.self, forKey: .minFreeDiskMB) ?? d.minFreeDiskMB
        autoSweepOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoSweepOnLaunch) ?? d.autoSweepOnLaunch
        autoSweepExecutesWithoutPrompt = try c.decodeIfPresent(Bool.self, forKey: .autoSweepExecutesWithoutPrompt) ?? d.autoSweepExecutesWithoutPrompt
        backgroundIntervalHours = try c.decodeIfPresent(Int.self, forKey: .backgroundIntervalHours) ?? d.backgroundIntervalHours
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        excludeDirNames = try c.decodeIfPresent([String].self, forKey: .excludeDirNames) ?? d.excludeDirNames
        excludeBundleExtensions = try c.decodeIfPresent([String].self, forKey: .excludeBundleExtensions) ?? d.excludeBundleExtensions
        excludeFileExtensions = try c.decodeIfPresent([String].self, forKey: .excludeFileExtensions) ?? d.excludeFileExtensions
        excludeFilenames = try c.decodeIfPresent([String].self, forKey: .excludeFilenames) ?? d.excludeFilenames
        stateDir = try c.decodeIfPresent(String.self, forKey: .stateDir) ?? d.stateDir
    }

    public var stateURL: URL {
        URL(fileURLWithPath: (stateDir as NSString).expandingTildeInPath).standardizedFileURL
    }

    public var configFileURL: URL { stateURL.appendingPathComponent("app_config.json") }
    public var manifestDBURL: URL { stateURL.appendingPathComponent("manifest.db") }
    public var credentialsURL: URL { stateURL.appendingPathComponent("credentials.json") }
    public var tokenURL: URL { stateURL.appendingPathComponent("token.json") }
    public var logFileURL: URL { stateURL.appendingPathComponent("app_activity.log") }

    public func resolvedWatchURLs() -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for raw in watchPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            if seen.insert(url.path).inserted {
                urls.append(url)
            }
        }
        return urls
    }

    public static func load(stateDir: String? = nil) -> AppSweepConfig {
        let base = stateDir ?? defaultStateDir
        let expandedBase = (base as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedBase).appendingPathComponent("app_config.json")
        guard let data = try? Data(contentsOf: fileURL),
              var decoded = try? JSONDecoder().decode(AppSweepConfig.self, from: data) else {
            var cfg = AppSweepConfig.default
            cfg.stateDir = expandedBase
            return cfg
        }
        if stateDir != nil {
            decoded.stateDir = expandedBase
        }
        return decoded
    }

    public func save() throws {
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: configFileURL, options: .atomic)

        // Keep Python CLI config.json in sync with the app's settings.
        let cliPayload: [String: Any] = [
            "watch_paths": watchPaths,
            "stale_days": staleDays,
            "backend": backend.rawValue,
            "shortcut_style": shortcutStyle.rawValue,
            "drive_root_folder": driveRootFolder,
            "min_file_size_bytes": minFileSizeBytes,
            "use_spotlight_last_used": utilizationMetric == .spotlightAndModified,
            "include_atime": false,
            "evict_in_drive_app": evictInDriveApp,
            "verify_checksum": verifyChecksum,
            "max_concurrent_uploads": maxConcurrentUploads,
            "skip_open_files": true,
            "exclude_dir_names": excludeDirNames,
            "exclude_bundle_extensions": excludeBundleExtensions,
            "exclude_file_extensions": excludeFileExtensions,
            "exclude_filenames": excludeFilenames,
            "exclude_path_globs": [],
            "state_dir": stateURL.path,
        ]
        if let cliData = try? JSONSerialization.data(withJSONObject: cliPayload, options: [.prettyPrinted, .sortedKeys]) {
            try? cliData.write(to: stateURL.appendingPathComponent("config.json"), options: .atomic)
        }
    }
}

public struct CandidateFile: Identifiable, Hashable {
    public let id: String
    public let url: URL
    public let rootURL: URL
    public let relativePath: String
    public let sizeBytes: Int64
    public let modifiedAt: Date
    public let createdAt: Date
    public let spotlightLastUsedAt: Date?
    public let effectiveLastUsedAt: Date
    public let ageDays: Double

    public init(
        url: URL,
        rootURL: URL,
        relativePath: String,
        sizeBytes: Int64,
        modifiedAt: Date,
        createdAt: Date,
        spotlightLastUsedAt: Date?,
        effectiveLastUsedAt: Date,
        ageDays: Double
    ) {
        self.id = url.path
        self.url = url
        self.rootURL = rootURL
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.spotlightLastUsedAt = spotlightLastUsedAt
        self.effectiveLastUsedAt = effectiveLastUsedAt
        self.ageDays = ageDays
    }
}

public struct ScanStats {
    public var scannedFiles: Int = 0
    public var skippedExcluded: Int = 0
    public var skippedTooSmall: Int = 0
    public var skippedRecent: Int = 0
    public var staleCount: Int = 0
    public var totalStaleBytes: Int64 = 0

    public init() {}
}

public struct PendingSweepRecord: Identifiable, Hashable {
    public let id: Int64
    public let filePath: String
    public let rootPath: String
    public let addedAt: Date
    public let attempts: Int
    public let lastError: String?
}

public struct SweptRecord: Identifiable, Hashable {
    public let id: Int64
    public let originalPath: String
    public let shortcutPath: String
    public let shortcutStyle: String
    public let backend: String
    public let driveFileId: String?
    public let driveURL: String
    public let drivePath: String
    public let md5Checksum: String
    public let sizeBytes: Int64
    public let lastUsedAt: Date
    public let sweptAt: Date
    public let status: String
}

public struct UploadResult {
    public let backendName: String
    public let driveFileId: String?
    public let driveURL: String
    public let drivePath: String
    public let md5Checksum: String
    public let sizeBytes: Int64
    public let verified: Bool
    public let accountEmail: String?

    public init(
        backendName: String,
        driveFileId: String?,
        driveURL: String,
        drivePath: String,
        md5Checksum: String,
        sizeBytes: Int64,
        verified: Bool,
        accountEmail: String?
    ) {
        self.backendName = backendName
        self.driveFileId = driveFileId
        self.driveURL = driveURL
        self.drivePath = drivePath
        self.md5Checksum = md5Checksum
        self.sizeBytes = sizeBytes
        self.verified = verified
        self.accountEmail = accountEmail
    }
}

public struct ActivityEntry: Identifiable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let level: String
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), level: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}

public func formatByteSize(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}
