import CryptoKit
import Darwin
import Foundation

public enum ChecksumHelper {
    public static func md5Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 4 * 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum ShortcutCreator {
    public static func shortcutURL(for originalURL: URL, style: ShortcutStyle) -> URL {
        let dir = originalURL.deletingLastPathComponent()
        let name = originalURL.lastPathComponent
        switch style {
        case .webloc:
            return dir.appendingPathComponent("\(name) [Google Drive].webloc")
        case .glink:
            return dir.appendingPathComponent("\(name).glink")
        case .symlink:
            return originalURL
        }
    }

    public static func create(
        originalURL: URL,
        upload: UploadResult,
        style: ShortcutStyle
    ) throws -> URL {
        let dest = shortcutURL(for: originalURL, style: style)
        switch style {
        case .webloc:
            let plist: [String: Any] = ["URL": upload.driveURL]
            let data = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            try data.write(to: dest, options: .atomic)
            annotateFinderItem(
                at: dest,
                comment: "Referenced in Google Drive only (swept by Drive Auto-Sweep). Original: \(originalURL.lastPathComponent) | Drive: \(upload.drivePath) | URL: \(upload.driveURL)"
            )
            return dest

        case .glink:
            let payload: [String: String] = [
                "url": upload.driveURL,
                "doc_id": upload.driveFileId ?? "",
                "email": upload.accountEmail ?? "",
                "original_path": originalURL.path,
                "drive_path": upload.drivePath,
                "note": "Referenced in Google Drive only (Drive Auto-Sweep).",
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: dest, options: .atomic)
            annotateFinderItem(
                at: dest,
                comment: "Google Drive shortcut (.glink). Drive: \(upload.drivePath)"
            )
            return dest

        case .symlink:
            let targetURL = URL(fileURLWithPath: upload.drivePath)
            guard targetURL.path.hasPrefix("/") else {
                throw NSError(
                    domain: "DriveAutoSweep.Shortcut",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Symlink shortcuts require Google Drive.app local CloudStorage path."
                    ]
                )
            }
            let tmp = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).symlink_tmp")
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.createSymbolicLink(at: tmp, withDestinationURL: targetURL)
            if Darwin.rename(tmp.path, dest.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            annotateFinderItem(
                at: dest,
                comment: "Symlink to Google Drive CloudStorage (\(targetURL.path))."
            )
            return dest
        }
    }

    private static func annotateFinderItem(at url: URL, comment: String) {
        if let commentData = try? PropertyListSerialization.data(
            fromPropertyList: comment,
            format: .binary,
            options: 0
        ) {
            commentData.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = setxattr(
                        url.path,
                        "com.apple.metadata:kMDItemFinderComment",
                        base,
                        rawBuf.count,
                        0,
                        XATTR_NOFOLLOW
                    )
                }
            }
        }
        if let tagsData = try? PropertyListSerialization.data(
            fromPropertyList: ["Google Drive Only\n4"],
            format: .binary,
            options: 0
        ) {
            tagsData.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = setxattr(
                        url.path,
                        "com.apple.metadata:_kMDItemUserTags",
                        base,
                        rawBuf.count,
                        0,
                        XATTR_NOFOLLOW
                    )
                }
            }
        }
    }
}
