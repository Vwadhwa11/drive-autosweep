import AppKit
import CryptoKit
import Darwin
import Foundation

private struct OAuthClientConfig {
    let clientId: String
    let clientSecret: String
    let authURI: String
    let tokenURI: String
}

private struct StoredOAuthToken: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: TimeInterval
    var clientId: String
    var clientSecret: String
    var tokenURI: String
    var email: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case clientId = "client_id"
        case clientSecret = "client_secret"
        case tokenURI = "token_uri"
        case email
    }
}

private actor DriveFolderCoordinator {
    private var folderCache: [String: String] = [:]
    private var inFlightFolders: [String: Task<String, Error>] = [:]
    private var folderFilesCache: [String: [String: (id: String, md5: String, webURL: String?)]] = [:]
    private var inFlightListings: [String: Task<[String: (id: String, md5: String, webURL: String?)], Error>] = [:]

    func getOrCreateFolder(
        parentId: String,
        name: String,
        token: String,
        session: URLSession
    ) async throws -> String {
        let key = "\(parentId)/\(name)"
        if let cached = folderCache[key] {
            return cached
        }
        if let existingTask = inFlightFolders[key] {
            return try await existingTask.value
        }

        let task = Task<String, Error> {
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            let query = "name = '\(escaped)' and '\(parentId)' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            comps.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "fields", value: "files(id,name)"),
                URLQueryItem(name: "pageSize", value: "1"),
            ]
            var listReq = URLRequest(url: comps.url!)
            listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (listData, _) = try await DriveApiBackend.sendWithRetry(session: session, request: listReq)
            let listJSON = try JSONSerialization.jsonObject(with: listData) as? [String: Any]
            if let files = listJSON?["files"] as? [[String: Any]], let firstId = files.first?["id"] as? String {
                return firstId
            }

            var createReq = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!)
            createReq.httpMethod = "POST"
            createReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            createReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            createReq.httpBody = try JSONSerialization.data(withJSONObject: [
                "name": name,
                "mimeType": "application/vnd.google-apps.folder",
                "parents": [parentId],
            ])
            let (cData, _) = try await DriveApiBackend.sendWithRetry(session: session, request: createReq)
            let cJSON = try JSONSerialization.jsonObject(with: cData) as? [String: Any]
            guard let newId = cJSON?["id"] as? String else {
                throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed creating folder \(name)"])
            }
            return newId
        }

        inFlightFolders[key] = task
        defer { inFlightFolders.removeValue(forKey: key) }
        let resolvedId = try await task.value
        folderCache[key] = resolvedId
        return resolvedId
    }

    func findExistingFile(
        parentId: String,
        name: String,
        md5: String,
        token: String,
        session: URLSession
    ) async throws -> (id: String, webURL: String)? {
        let map: [String: (id: String, md5: String, webURL: String?)]
        if let cached = folderFilesCache[parentId] {
            map = cached
        } else if let inFlight = inFlightListings[parentId] {
            map = try await inFlight.value
        } else {
            let task = Task<[String: (id: String, md5: String, webURL: String?)], Error> {
                var built: [String: (id: String, md5: String, webURL: String?)] = [:]
                var pageToken: String?
                repeat {
                    var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
                    var items = [
                        URLQueryItem(name: "q", value: "'\(parentId)' in parents and trashed = false"),
                        URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,md5Checksum,webViewLink)"),
                        URLQueryItem(name: "pageSize", value: "1000"),
                    ]
                    if let pt = pageToken {
                        items.append(URLQueryItem(name: "pageToken", value: pt))
                    }
                    comps.queryItems = items
                    var req = URLRequest(url: comps.url!)
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    let (data, _) = try await DriveApiBackend.sendWithRetry(session: session, request: req)
                    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    for f in (json?["files"] as? [[String: Any]] ?? []) {
                        if let fname = f["name"] as? String,
                           let fid = f["id"] as? String,
                           let fmd5 = f["md5Checksum"] as? String
                        {
                            built["\(fname)\0\(fmd5)"] = (fid, fmd5, f["webViewLink"] as? String)
                        }
                    }
                    pageToken = json?["nextPageToken"] as? String
                } while pageToken != nil
                return built
            }
            inFlightListings[parentId] = task
            defer { inFlightListings.removeValue(forKey: parentId) }
            map = try await task.value
            folderFilesCache[parentId] = map
        }

        if let hit = map["\(name)\0\(md5)"] {
            return (hit.id, hit.webURL ?? "https://drive.google.com/file/d/\(hit.id)/view")
        }
        return nil
    }
}

private actor OAuthTokenManager {
    private let tokenURL: URL
    private var cached: StoredOAuthToken?
    private var inFlightRefresh: Task<(token: String, email: String?), Error>?

    init(tokenURL: URL) {
        self.tokenURL = tokenURL
    }

    func invalidateCache() {
        cached = nil
    }

    func save(_ token: StoredOAuthToken) throws {
        try FileManager.default.createDirectory(at: tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode(token)
        try data.write(to: tokenURL, options: .atomic)
        chmod(tokenURL.path, 0o600)
        cached = token
    }

    func ensureAccessToken(session: URLSession) async throws -> (token: String, email: String?) {
        if cached == nil {
            let data = try Data(contentsOf: tokenURL)
            cached = try JSONDecoder().decode(StoredOAuthToken.self, from: data)
        }
        if let current = cached, Date().timeIntervalSince1970 < current.expiresAt, !current.accessToken.isEmpty {
            return (current.accessToken, current.email)
        }
        if let running = inFlightRefresh {
            return try await running.value
        }

        let current = cached!
        let task = Task<(token: String, email: String?), Error> {
            guard let refreshToken = current.refreshToken, !refreshToken.isEmpty else {
                throw NSError(
                    domain: "DriveAutoSweep.OAuth",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "OAuth token expired. Please Sign In again in Settings."]
                )
            }
            var params: [String: String] = [
                "client_id": current.clientId,
                "refresh_token": refreshToken,
                "grant_type": "refresh_token",
            ]
            if !current.clientSecret.isEmpty {
                params["client_secret"] = current.clientSecret
            }
            var req = URLRequest(url: URL(string: current.tokenURI)!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = DriveApiBackend.formEncoded(params)

            let (respData, _) = try await DriveApiBackend.sendWithRetry(session: session, request: req)
            let json = try JSONSerialization.jsonObject(with: respData) as? [String: Any] ?? [:]
            guard let access = json["access_token"] as? String else {
                throw NSError(domain: "DriveAutoSweep.OAuth", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed refreshing access token"])
            }
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            var updated = current
            updated.accessToken = access
            updated.expiresAt = Date().timeIntervalSince1970 + expiresIn - 60
            try self.save(updated)
            return (updated.accessToken, updated.email)
        }
        inFlightRefresh = task
        defer { inFlightRefresh = nil }
        return try await task.value
    }
}

public final class DriveApiBackend: SweepBackend {
    public let name = "drive_api"
    private let config: AppSweepConfig
    private let coordinator = DriveFolderCoordinator()
    private let tokenManager: OAuthTokenManager
    private let session: URLSession

    private static let multipartThresholdBytes: Int64 = 5 * 1024 * 1024
    private static let parallelDownloadThresholdBytes: Int64 = 16 * 1024 * 1024

    public init(config: AppSweepConfig) {
        self.config = config
        self.tokenManager = OAuthTokenManager(tokenURL: config.tokenURL)
        let sessionCfg = URLSessionConfiguration.default
        sessionCfg.httpMaximumConnectionsPerHost = max(8, min(20, config.maxConcurrentUploads + 4))
        sessionCfg.urlCache = nil
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionCfg.timeoutIntervalForRequest = 90
        sessionCfg.timeoutIntervalForResource = 7200
        self.session = URLSession(configuration: sessionCfg)
    }

    public func isReady() -> (ready: Bool, message: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: config.tokenURL.path) {
            if !fm.fileExists(atPath: config.credentialsURL.path) {
                return (false, "Missing OAuth credentials.json. Select credentials in Settings and click Sign In.")
            }
            return (false, "Credentials loaded. Click Sign In with Google Drive to authorize.")
        }
        return (true, "Google Drive API authenticated")
    }

    public func signOut() {
        try? FileManager.default.removeItem(at: config.tokenURL)
        Task { await tokenManager.invalidateCache() }
    }

    private func readClientConfig() throws -> OAuthClientConfig {
        let data = try Data(contentsOf: config.credentialsURL)
        let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let section = (raw["installed"] as? [String: Any])
            ?? (raw["web"] as? [String: Any])
            ?? raw
        guard let clientId = section["client_id"] as? String, !clientId.isEmpty else {
            throw NSError(
                domain: "DriveAutoSweep.OAuth",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing client_id in \(config.credentialsURL.path)"]
            )
        }
        return OAuthClientConfig(
            clientId: clientId,
            clientSecret: (section["client_secret"] as? String) ?? "",
            authURI: (section["auth_uri"] as? String) ?? "https://accounts.google.com/o/oauth2/v2/auth",
            tokenURI: (section["token_uri"] as? String) ?? "https://oauth2.googleapis.com/token"
        )
    }

    public func authenticate() async throws -> String? {
        let clientCfg = try readClientConfig()
        var verifierBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, verifierBytes.count, &verifierBytes)
        let codeVerifier = Data(verifierBytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let challengeHash = SHA256.hash(data: Data(codeVerifier.utf8))
        let codeChallenge = Data(challengeHash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        var stateBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, stateBytes.count, &stateBytes)
        let stateToken = Data(stateBytes).map { String(format: "%02x", $0) }.joined()

        let (listenFD, port) = try openLoopbackSocket()
        let redirectURI = "http://127.0.0.1:\(port)"

        var comps = URLComponents(string: clientCfg.authURI)!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientCfg.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/drive"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: stateToken),
        ]

        if let authURL = comps.url {
            await MainActor.run {
                _ = NSWorkspace.shared.open(authURL)
            }
        }

        let authCode = try await waitForLoopbackCode(listenFD: listenFD, expectedState: stateToken)

        var bodyParams: [String: String] = [
            "client_id": clientCfg.clientId,
            "code": authCode,
            "code_verifier": codeVerifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
        ]
        if !clientCfg.clientSecret.isEmpty {
            bodyParams["client_secret"] = clientCfg.clientSecret
        }

        var tokenReq = URLRequest(url: URL(string: clientCfg.tokenURI)!)
        tokenReq.httpMethod = "POST"
        tokenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenReq.httpBody = Self.formEncoded(bodyParams)

        let (tokData, _) = try await Self.sendWithRetry(session: session, request: tokenReq)
        let tokJSON = try JSONSerialization.jsonObject(with: tokData) as? [String: Any] ?? [:]
        guard let accessToken = tokJSON["access_token"] as? String else {
            throw NSError(domain: "DriveAutoSweep.OAuth", code: 2, userInfo: [NSLocalizedDescriptionKey: "No access_token returned"])
        }
        let expiresIn = (tokJSON["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        var stored = StoredOAuthToken(
            accessToken: accessToken,
            refreshToken: tokJSON["refresh_token"] as? String,
            expiresAt: Date().timeIntervalSince1970 + expiresIn - 60,
            clientId: clientCfg.clientId,
            clientSecret: clientCfg.clientSecret,
            tokenURI: clientCfg.tokenURI,
            email: nil
        )
        stored.email = try? await fetchEmail(accessToken: accessToken)
        try await tokenManager.save(stored)
        return stored.email
    }

    private func ensureAccessToken() async throws -> (token: String, email: String?) {
        try await tokenManager.ensureAccessToken(session: session)
    }

    private func fetchEmail(accessToken: String) async throws -> String? {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await Self.sendWithRetry(session: session, request: req)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let user = json?["user"] as? [String: Any]
        return user?["emailAddress"] as? String
    }

    public func uploadFile(_ candidate: CandidateFile, config: AppSweepConfig) async throws -> UploadResult {
        try Task.checkCancellation()
        let (token, email) = try await ensureAccessToken()
        let preloadedSmallBytes: Data?
        let localMD5: String
        if candidate.sizeBytes <= Self.multipartThresholdBytes {
            let bytes = try Data(contentsOf: candidate.url)
            preloadedSmallBytes = bytes
            localMD5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } else {
            preloadedSmallBytes = nil
            localMD5 = try ChecksumHelper.md5Hex(of: candidate.url)
        }
        let rootLabel = candidate.rootURL.lastPathComponent.isEmpty ? "root" : candidate.rootURL.lastPathComponent
        let relParent = (candidate.relativePath as NSString).deletingLastPathComponent
        var folderParts = [config.driveRootFolder, rootLabel]
        if !relParent.isEmpty && relParent != "." {
            folderParts.append(contentsOf: relParent.split(separator: "/").map(String.init))
        }

        var parentId = "root"
        for part in folderParts {
            try Task.checkCancellation()
            parentId = try await coordinator.getOrCreateFolder(
                parentId: parentId,
                name: part,
                token: token,
                session: session
            )
        }
        let remotePath = (folderParts + [candidate.url.lastPathComponent]).joined(separator: "/")

        if let existing = try await coordinator.findExistingFile(
            parentId: parentId,
            name: candidate.url.lastPathComponent,
            md5: localMD5,
            token: token,
            session: session
        ) {
            return UploadResult(
                backendName: name,
                driveFileId: existing.id,
                driveURL: existing.webURL,
                drivePath: remotePath,
                md5Checksum: localMD5,
                sizeBytes: candidate.sizeBytes,
                verified: true,
                accountEmail: email
            )
        }

        let remoteMeta: [String: Any]
        if let smallBytes = preloadedSmallBytes {
            remoteMeta = try await uploadMultipart(
                filename: candidate.url.lastPathComponent,
                fileBytes: smallBytes,
                parentId: parentId,
                token: token
            )
        } else {
            let chunkBytes = max(4, min(32, config.uploadChunkSizeMB)) * 1024 * 1024
            remoteMeta = try await uploadResumable(
                fileURL: candidate.url,
                totalSize: candidate.sizeBytes,
                chunkBytes: chunkBytes,
                parentId: parentId,
                token: token
            )
        }

        if config.verifyChecksum {
            let remoteSize = Int64((remoteMeta["size"] as? String) ?? "") ?? -1
            if remoteSize != candidate.sizeBytes {
                throw NSError(
                    domain: "DriveAutoSweep.DriveAPI",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Size mismatch after upload: local=\(candidate.sizeBytes) remote=\(remoteSize)"]
                )
            }
            if let remoteMD5 = remoteMeta["md5Checksum"] as? String, remoteMD5 != localMD5 {
                throw NSError(
                    domain: "DriveAutoSweep.DriveAPI",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "MD5 mismatch after upload"]
                )
            }
        }

        guard let fid = remoteMeta["id"] as? String else {
            throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing file id in upload response"])
        }
        let webURL = (remoteMeta["webViewLink"] as? String) ?? "https://drive.google.com/file/d/\(fid)/view"
        return UploadResult(
            backendName: name,
            driveFileId: fid,
            driveURL: webURL,
            drivePath: remotePath,
            md5Checksum: localMD5,
            sizeBytes: candidate.sizeBytes,
            verified: true,
            accountEmail: email
        )
    }

    private func uploadMultipart(
        filename: String,
        fileBytes: Data,
        parentId: String,
        token: String
    ) async throws -> [String: Any] {
        let boundary = "DriveAutoSweep_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let metaData = try JSONSerialization.data(withJSONObject: [
            "name": filename,
            "parents": [parentId],
        ])

        var body = Data(capacity: metaData.count + fileBytes.count + 256)
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(metaData)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(fileBytes)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(
            url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,md5Checksum,size,webViewLink")!
        )
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")
        req.httpBody = body

        let (data, _) = try await Self.sendWithRetry(session: session, request: req)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func uploadResumable(
        fileURL: URL,
        totalSize: Int64,
        chunkBytes: Int,
        parentId: String,
        token: String
    ) async throws -> [String: Any] {
        var initReq = URLRequest(
            url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,md5Checksum,size,webViewLink")!
        )
        initReq.httpMethod = "POST"
        initReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        initReq.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        initReq.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        initReq.setValue(String(totalSize), forHTTPHeaderField: "X-Upload-Content-Length")
        initReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": fileURL.lastPathComponent,
            "parents": [parentId],
        ])

        let (_, initResp) = try await Self.sendWithRetry(session: session, request: initReq)
        guard let httpInit = initResp as? HTTPURLResponse,
              let locationStr = httpInit.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: locationStr)
        else {
            throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing resumable upload Location header"])
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var offset: Int64 = 0
        while offset < totalSize {
            try Task.checkCancellation()
            let chunk: Data = autoreleasepool {
                handle.readData(ofLength: chunkBytes)
            }
            if chunk.isEmpty { break }
            let end = offset + Int64(chunk.count) - 1

            var putReq = URLRequest(url: uploadURL)
            putReq.httpMethod = "PUT"
            putReq.setValue("\(chunk.count)", forHTTPHeaderField: "Content-Length")
            putReq.setValue("bytes \(offset)-\(end)/\(totalSize)", forHTTPHeaderField: "Content-Range")
            putReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            putReq.httpBody = chunk

            let (data, resp) = try await Self.sendWithRetry(
                session: session,
                request: putReq,
                accept308: true
            )
            if let http = resp as? HTTPURLResponse, http.statusCode == 308 {
                offset = end + 1
                continue
            }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 7, userInfo: [NSLocalizedDescriptionKey: "Upload ended without completion metadata"])
    }

    public func downloadFile(
        driveFileId: String?,
        drivePath: String,
        to destinationURL: URL,
        expectedMD5: String?
    ) async throws -> URL {
        guard let fid = driveFileId, !fid.isEmpty else {
            throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 8, userInfo: [NSLocalizedDescriptionKey: "Missing Drive file ID for restore"])
        }
        let (token, _) = try await ensureAccessToken()
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).restore_tmp")
        try? FileManager.default.removeItem(at: staging)

        // Check remote size to decide between torrent-style 4-segment Range download vs single stream.
        var metaReq = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fid)?fields=size")!)
        metaReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        var remoteSize: Int64 = 0
        if let (metaData, _) = try? await Self.sendWithRetry(session: session, request: metaReq),
           let metaJSON = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any]
        {
            remoteSize = Int64((metaJSON["size"] as? String) ?? "") ?? 0
        }

        if remoteSize >= Self.parallelDownloadThresholdBytes {
            let downloadedOK = try await parallelRangeDownload(
                fileId: fid,
                totalSize: remoteSize,
                token: token,
                stagingURL: staging
            )
            if !downloadedOK {
                try? FileManager.default.removeItem(at: staging)
                try await singleStreamDownload(fileId: fid, token: token, stagingURL: staging)
            }
        } else {
            try await singleStreamDownload(fileId: fid, token: token, stagingURL: staging)
        }

        if let expectedMD5 {
            let actual = try ChecksumHelper.md5Hex(of: staging)
            guard actual == expectedMD5 else {
                try? FileManager.default.removeItem(at: staging)
                throw NSError(domain: "DriveAutoSweep.DriveAPI", code: 9, userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch during restore"])
            }
        }
        if Darwin.rename(staging.path, destinationURL.path) != 0 {
            try? FileManager.default.removeItem(at: staging)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return destinationURL
    }

    private func singleStreamDownload(fileId: String, token: String, stagingURL: URL) async throws {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fileId)?alt=media")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (tempDownloaded, resp) = try await session.download(for: req)
        try Self.validateHTTP(resp, data: nil)
        try FileManager.default.moveItem(at: tempDownloaded, to: stagingURL)
    }

    private func parallelRangeDownload(
        fileId: String,
        totalSize: Int64,
        token: String,
        stagingURL: URL,
        segments: Int = 4
    ) async throws -> Bool {
        FileManager.default.createFile(atPath: stagingURL.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: stagingURL)
        try writeHandle.truncate(atOffset: UInt64(totalSize))
        try writeHandle.close()

        let segSize = (totalSize + Int64(segments) - 1) / Int64(segments)
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileId)?alt=media")!
        let writeLock = NSLock()
        let outHandle = try FileHandle(forWritingTo: stagingURL)
        defer { try? outHandle.close() }

        let streamFlushBytes = 512 * 1024

        let allPartial: Bool = try await withThrowingTaskGroup(of: Bool.self) { group in
            for idx in 0..<segments {
                let start = Int64(idx) * segSize
                if start >= totalSize { continue }
                let end = min(totalSize - 1, start + segSize - 1)
                group.addTask {
                    var req = URLRequest(url: url)
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                    let (asyncBytes, resp) = try await self.session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, http.statusCode == 206 else {
                        return false
                    }
                    var writeOffset = start
                    var buffer = Data()
                    buffer.reserveCapacity(streamFlushBytes)
                    for try await byte in asyncBytes {
                        try Task.checkCancellation()
                        buffer.append(byte)
                        if buffer.count >= streamFlushBytes {
                            let chunk = buffer
                            writeLock.withLock {
                                try? outHandle.seek(toOffset: UInt64(writeOffset))
                                try? outHandle.write(contentsOf: chunk)
                            }
                            writeOffset += Int64(chunk.count)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty {
                        writeLock.withLock {
                            try? outHandle.seek(toOffset: UInt64(writeOffset))
                            try? outHandle.write(contentsOf: buffer)
                        }
                    }
                    return true
                }
            }
            for try await ok in group {
                if !ok { return false }
            }
            return true
        }
        return allPartial
    }

    fileprivate static func sendWithRetry(
        session: URLSession,
        request: URLRequest,
        accept308: Bool = false,
        maxAttempts: Int = 4
    ) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                let (data, resp) = try await session.data(for: request)
                if let http = resp as? HTTPURLResponse {
                    if accept308 && http.statusCode == 308 {
                        return (data, resp)
                    }
                    if [429, 500, 502, 503, 504].contains(http.statusCode), attempt < maxAttempts {
                        let jitter = UInt64.random(in: 0...250_000_000)
                        let delay = UInt64(pow(2.0, Double(attempt - 1)) * 1_000_000_000) + jitter
                        try await Task.sleep(nanoseconds: delay)
                        continue
                    }
                }
                try validateHTTP(resp, data: data)
                return (data, resp)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where attempt < maxAttempts {
                let jitter = UInt64.random(in: 0...200_000_000)
                let delay = UInt64(pow(2.0, Double(attempt - 1)) * 500_000_000) + jitter
                _ = urlErr
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    private static func validateHTTP(_ response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw NSError(
                domain: "DriveAutoSweep.HTTP",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(body)"]
            )
        }
    }

    fileprivate static func formEncoded(_ params: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let body = params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private func openLoopbackSocket() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        return (fd, port)
    }

    private func waitForLoopbackCode(listenFD: Int32, expectedState: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(listenFD) }
                let clientFD = Darwin.accept(listenFD, nil, nil)
                guard clientFD >= 0 else {
                    cont.resume(throwing: POSIXError(.ECONNABORTED))
                    return
                }
                defer { Darwin.close(clientFD) }

                var buf = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.read(clientFD, &buf, buf.count)
                let reqStr = n > 0 ? String(decoding: buf[..<n], as: UTF8.self) : ""
                let firstLine = reqStr.components(separatedBy: "\r\n").first ?? ""
                let pathPart = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

                let html = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<html><body><h2>Drive Auto-Sweep Connected</h2><p>You may close this tab and return to Drive Auto-Sweep.</p></body></html>"
                _ = html.withCString { ptr in
                    Darwin.write(clientFD, ptr, strlen(ptr))
                }

                guard let comps = URLComponents(string: "http://127.0.0.1\(pathPart)"),
                      let items = comps.queryItems
                else {
                    cont.resume(throwing: NSError(domain: "DriveAutoSweep.OAuth", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid OAuth callback request"]))
                    return
                }

                let state = items.first { $0.name == "state" }?.value
                if state != expectedState {
                    cont.resume(throwing: NSError(domain: "DriveAutoSweep.OAuth", code: 11, userInfo: [NSLocalizedDescriptionKey: "OAuth state mismatch"]))
                    return
                }
                if let err = items.first(where: { $0.name == "error" })?.value {
                    cont.resume(throwing: NSError(domain: "DriveAutoSweep.OAuth", code: 12, userInfo: [NSLocalizedDescriptionKey: "OAuth error: \(err)"]))
                    return
                }
                guard let code = items.first(where: { $0.name == "code" })?.value else {
                    cont.resume(throwing: NSError(domain: "DriveAutoSweep.OAuth", code: 13, userInfo: [NSLocalizedDescriptionKey: "No authorization code received"]))
                    return
                }
                cont.resume(returning: code)
            }
        }
    }
}
