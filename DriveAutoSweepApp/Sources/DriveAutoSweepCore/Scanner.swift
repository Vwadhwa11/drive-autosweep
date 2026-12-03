import CoreServices
import Foundation

public struct FileScanner {
    public init() {}

    public static func spotlightLastUsedDate(for url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else {
            return nil
        }
        guard let attr = MDItemCopyAttribute(item, kMDItemLastUsedDate) else {
            return nil
        }
        return attr as? Date
    }

    public func scan(
        config: AppSweepConfig,
        now: Date = Date(),
        spotlightResolver: ((URL) -> Date?)? = nil,
        progressHandler: ((Int) -> Void)? = nil
    ) -> (candidates: [CandidateFile], stats: ScanStats) {
        let resolver = spotlightResolver ?? Self.spotlightLastUsedDate(for:)
        let staleSeconds = TimeInterval(config.staleDays) * 86_400.0
        let excludedDirs = Set(config.excludeDirNames)
        let excludedFilenames = Set(config.excludeFilenames)
        let excludedBundleExts = config.excludeBundleExtensions.map { $0.lowercased() }
        let excludedFileExts = config.excludeFileExtensions.map { $0.lowercased() }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey,
        ]

        var stats = ScanStats()
        var candidates: [CandidateFile] = []
        let fm = FileManager.default

        let cloudStoragePath = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage")
            .resolvingSymlinksInPath()
            .path

        for rootURL in config.resolvedWatchURLs() {
            let resolvedRoot = rootURL.resolvingSymlinksInPath().path
            if resolvedRoot == cloudStoragePath || resolvedRoot.hasPrefix(cloudStoragePath + "/") {
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsPackageDescendants],
                errorHandler: { _, _ in true }
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator {
                if Task.isCancelled { break }
                autoreleasepool {
                    let name = fileURL.lastPathComponent
                    let values = try? fileURL.resourceValues(forKeys: keys)
                    let isSymlink = values?.isSymbolicLink ?? false
                    let isDirectory = values?.isDirectory ?? false
                    let isPackage = values?.isPackage ?? false

                    if isDirectory {
                        let lower = name.lowercased()
                        if isSymlink
                            || name.hasPrefix(".")
                            || excludedDirs.contains(name)
                            || isPackage
                            || excludedBundleExts.contains(where: { lower.hasSuffix($0) })
                        {
                            stats.skippedExcluded += 1
                            enumerator.skipDescendants()
                        }
                        return
                    }

                    stats.scannedFiles += 1
                    if stats.scannedFiles % 1000 == 0 {
                        progressHandler?(stats.scannedFiles)
                    }

                    let lowerName = name.lowercased()
                    guard !isSymlink,
                          values?.isRegularFile == true,
                          !name.hasPrefix("."),
                          !excludedFilenames.contains(name),
                          !name.contains("[Google Drive]"),
                          !excludedFileExts.contains(where: { lowerName.hasSuffix($0) })
                    else {
                        stats.skippedExcluded += 1
                        return
                    }

                    let sizeBytes = Int64(values?.fileSize ?? 0)
                    if sizeBytes < config.minFileSizeBytes {
                        stats.skippedTooSmall += 1
                        return
                    }

                    let modifiedAt = values?.contentModificationDate ?? now
                    let createdAt = values?.creationDate ?? modifiedAt

                    let baseDate: Date
                    switch config.utilizationMetric {
                    case .spotlightAndModified, .modifiedOnly:
                        baseDate = max(modifiedAt, createdAt)
                    case .createdOnly:
                        baseDate = createdAt
                    }

                    if now.timeIntervalSince(baseDate) <= staleSeconds {
                        stats.skippedRecent += 1
                        return
                    }

                    var spotlightDate: Date?
                    var effectiveDate = baseDate
                    if config.utilizationMetric == .spotlightAndModified {
                        spotlightDate = resolver(fileURL)
                        if let sp = spotlightDate, sp > effectiveDate {
                            effectiveDate = sp
                        }
                    }

                    let ageSeconds = now.timeIntervalSince(effectiveDate)
                    if ageSeconds <= staleSeconds {
                        stats.skippedRecent += 1
                        return
                    }

                    let relPath = Self.relativePath(of: fileURL, from: rootURL)
                    candidates.append(
                        CandidateFile(
                            url: fileURL,
                            rootURL: rootURL,
                            relativePath: relPath,
                            sizeBytes: sizeBytes,
                            modifiedAt: modifiedAt,
                            createdAt: createdAt,
                            spotlightLastUsedAt: spotlightDate,
                            effectiveLastUsedAt: effectiveDate,
                            ageDays: ageSeconds / 86_400.0
                        )
                    )
                    stats.staleCount += 1
                    stats.totalStaleBytes += sizeBytes
                }
            }
        }

        candidates.sort {
            if $0.sizeBytes != $1.sizeBytes {
                return $0.sizeBytes > $1.sizeBytes
            }
            return $0.effectiveLastUsedAt < $1.effectiveLastUsedAt
        }
        progressHandler?(stats.scannedFiles)
        return (candidates, stats)
    }

    private static func relativePath(of url: URL, from root: URL) -> String {
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        if url.path.hasPrefix(rootPrefix) {
            return String(url.path.dropFirst(rootPrefix.count))
        }
        return url.lastPathComponent
    }
}
