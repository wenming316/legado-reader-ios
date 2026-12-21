import Foundation
import Security
import UIKit

/// Stores WebDAV passwords in the iOS Keychain rather than UserDefaults,
/// with a scoped fallback file in Application Support when running in an
/// unsigned/simulator environment that lacks a Keychain entitlement.
enum WebDAVKeychain {
    private static let service = "com.epiboly.legado.webdav"
    private static let account = "primary-password"

    static func loadPassword() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) {
            return value
        }
        guard status == errSecItemNotFound || status == errSecMissingEntitlement else { return "" }
        return loadFallbackPassword() ?? ""
    }

    static func savePassword(_ password: String) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if password.isEmpty {
            let status = SecItemDelete(baseQuery as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            try removeFallbackPassword()
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(baseQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        if status == errSecSuccess {
            try removeFallbackPassword()
        } else if status == errSecMissingEntitlement {
            try saveFallbackPassword(password)
        } else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static var fallbackURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent(".webdav-secret")
    }

    private static func loadFallbackPassword() -> String? {
        guard let url = fallbackURL,
              let data = try? Data(contentsOf: url),
              let decoded = Data(base64Encoded: data) else { return nil }
        return String(data: decoded, encoding: .utf8)
    }

    private static func saveFallbackPassword(_ password: String) throws {
        guard var url = fallbackURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded = Data(password.utf8).base64EncodedData()
        try encoded.write(to: url, options: [.atomic, .completeFileProtection])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
    }

    private static func removeFallbackPassword() throws {
        guard let url = fallbackURL, FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

/// Manages WebDAV settings persistence, manual and automatic backups, history
/// browsing, retention pruning, and preview-before-merge cloud restores.
@MainActor
final class WebDAVBackupCoordinator: ObservableObject {
    static let shared = WebDAVBackupCoordinator()
    private static let settingsKey = "webdavBackupSettingsV1"

    @Published var settings: WebDAVBackupSettings {
        didSet {
            if settings.serverURL != oldValue.serverURL || settings.remoteDirectory != oldValue.remoteDirectory
                || settings.username != oldValue.username {
                backups = []
                previewBackup = nil
                previewFileName = nil
                settings.lastBackupAt = nil
                settings.lastFailureAt = nil
                settings.lastStatusMessage = nil
                clearStatus()
            }
        }
    }
    @Published var password: String
    @Published private(set) var backups: [WebDAVRemoteBackup] = []
    @Published private(set) var isWorking = false
    @Published private(set) var workingLabel = ""
    @Published var previewBackup: PreparedLibraryBackup?
    @Published var previewFileName: String?
    @Published var statusMessage: String?
    @Published var statusDetail: String?
    @Published var isStatusError = false

    private let client: WebDAVClient
    private var persistedPassword: String

    init(client: WebDAVClient = WebDAVClient()) {
        self.client = client
        if let raw = UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(WebDAVBackupSettings.self, from: raw) {
            self.settings = decoded
        } else {
            self.settings = WebDAVBackupSettings()
        }
        let savedPassword = WebDAVKeychain.loadPassword()
        self.password = savedPassword
        self.persistedPassword = savedPassword
    }

    var credentials: WebDAVCredentials {
        WebDAVCredentials(
            serverURL: settings.serverURL,
            remoteDirectory: settings.remoteDirectory,
            username: settings.username,
            password: password
        )
    }

    @discardableResult
    func persistConfiguration() -> Bool {
        if password != persistedPassword {
            do {
                try WebDAVKeychain.savePassword(password)
                persistedPassword = password
            } catch {
                setError("无法保存 WebDAV 密码：\(error.localizedDescription)")
                return false
            }
        }
        if let encoded = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(encoded, forKey: Self.settingsKey)
        }
        return true
    }

    func testConnection() async {
        guard !isWorking else { return }
        guard persistConfiguration() else { return }
        isWorking = true
        workingLabel = "正在测试 WebDAV 连接…"
        clearStatus()
        defer { isWorking = false }
        do {
            try await client.testConnection(credentials: credentials)
            try await client.ensureDirectory(credentials: credentials)
            backups = try await client.listBackups(credentials: credentials)
            setSuccess("连接成功", detail: "云端共有 \(backups.count) 份历史备份")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func refreshHistory() async {
        guard !isWorking else { return }
        guard persistConfiguration() else { return }
        guard credentials.isConfigured else {
            setError("请先填写 WebDAV 地址、账号和密码")
            return
        }
        isWorking = true
        workingLabel = "正在获取云端历史备份…"
        clearStatus()
        defer { isWorking = false }
        do {
            backups = try await client.listBackups(credentials: credentials)
            setSuccess("列表已更新", detail: backups.isEmpty ? "云端暂无备份文件" : "共找到 \(backups.count) 份历史备份")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func backupNow(flushLibraries: @escaping @MainActor () async -> Void) async {
        guard !isWorking else { return }
        guard persistConfiguration() else { return }
        guard credentials.isConfigured else {
            setError("请先填写 WebDAV 地址、账号和密码")
            return
        }
        isWorking = true
        workingLabel = settings.includeLocalBooks ? "正在打包书库并上传至 WebDAV…" : "正在上传书库备份…"
        clearStatus()
        defer { isWorking = false }
        do {
            await flushLibraries()
            let summary = try await executeBackupUpload()
            setSuccess("已上传云端备份", detail: summary)
        } catch {
            settings.lastFailureAt = Date()
            settings.lastStatusMessage = "失败：\(error.localizedDescription)"
            persistConfiguration()
            setError(error.localizedDescription)
        }
    }

    func runAutomaticBackupIfDue(flushLibraries: @escaping @MainActor () async -> Void) {
        guard !isWorking else { return }
        guard WebDAVAutoBackupPolicy.shouldRunAutomaticBackup(
            settings: settings,
            hasPassword: !password.isEmpty
        ) else { return }

        isWorking = true
        workingLabel = "正在自动备份书库…"
        Task {
            defer { self.isWorking = false }
            do {
                await flushLibraries()
                let detail = try await self.executeBackupUpload()
                DiagnosticLog.shared.record(category: "云同步", message: "WebDAV 自动备份成功：\(detail)")
            } catch {
                self.settings.lastFailureAt = Date()
                self.settings.lastStatusMessage = "自动备份失败：\(error.localizedDescription)"
                self.persistConfiguration()
                DiagnosticLog.shared.record(.error, category: "云同步", message: "WebDAV 自动备份失败：\(error.localizedDescription)")
            }
        }
    }

    func downloadAndPreview(_ remote: WebDAVRemoteBackup) async {
        guard !isWorking else { return }
        guard persistConfiguration() else { return }
        isWorking = true
        workingLabel = "正在下载并校验 \(remote.fileName)…"
        clearStatus()
        previewBackup = nil
        previewFileName = nil
        defer { isWorking = false }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-dl-\(UUID().uuidString).legadobackup")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        do {
            _ = try await client.download(remoteFileName: remote.fileName, credentials: credentials, to: tempFile)
            let service = try await Task.detached(priority: .userInitiated) {
                try LibraryBackupService.live()
            }.value
            previewBackup = try await service.prepare(tempFile)
            previewFileName = remote.fileName
        } catch {
            setError(error.localizedDescription)
        }
    }

    func commitRestore(
        flushLibraries: @escaping @MainActor () async -> Void,
        reloadLibraries: @escaping @MainActor () async -> Void
    ) async {
        guard !isWorking, let prepared = previewBackup else { return }
        isWorking = true
        workingLabel = "正在合并云端备份到当前书库…"
        clearStatus()
        defer { isWorking = false }
        do {
            await flushLibraries()
            let service = try await Task.detached(priority: .userInitiated) {
                try LibraryBackupService.live()
            }.value
            try await service.restore(prepared)
            await reloadLibraries()
            let restoredName = previewFileName ?? "云端备份"
            previewBackup = nil
            previewFileName = nil
            setSuccess("已从云端恢复书库", detail: "来源：\(restoredName)")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func deleteRemoteBackup(_ remote: WebDAVRemoteBackup) async {
        guard !isWorking else { return }
        isWorking = true
        workingLabel = "正在删除云端备份…"
        clearStatus()
        defer { isWorking = false }
        do {
            try await client.delete(remoteFileName: remote.fileName, credentials: credentials)
            backups.removeAll { $0.id == remote.id }
            if previewFileName == remote.fileName {
                previewBackup = nil
                previewFileName = nil
            }
            setSuccess("已删除云端备份", detail: remote.fileName)
        } catch {
            setError(error.localizedDescription)
        }
    }

    private func executeBackupUpload() async throws -> String {
        let includeLocal = settings.includeLocalBooks
        let service = try await Task.detached(priority: .userInitiated) {
            try LibraryBackupService.live()
        }.value
        let exported = try await service.exportDetailed(includeLocalBooks: includeLocal)
        defer { try? FileManager.default.removeItem(at: exported.url) }

        let fileName = WebDAVAutoBackupPolicy.makeBackupFileName()
        let activeCreds = credentials
        try await client.upload(fileURL: exported.url, remoteFileName: fileName, credentials: activeCreds)

        let listed = try await client.listBackups(credentials: activeCreds)
        let obsolete = WebDAVAutoBackupPolicy.backupsToPrune(
            from: listed,
            maxRetained: settings.maxRetainedBackups,
            keeping: fileName
        )
        var deleted = Set<String>()
        for item in obsolete {
            do {
                try await client.delete(remoteFileName: item.fileName, credentials: activeCreds)
                deleted.insert(item.id)
            } catch {
                DiagnosticLog.shared.record(.error, category: "云同步", message: "清理 \(item.fileName) 失败：\(error.localizedDescription)")
            }
        }
        backups = listed.filter { !deleted.contains($0.id) }

        settings.lastBackupAt = Date()
        settings.lastFailureAt = nil
        var notes: [String] = [fileName]
        if !exported.skippedLocalBooks.isEmpty {
            notes.append("跳过 \(exported.skippedLocalBooks.count) 本缺失本地文件的书")
        }
        if !deleted.isEmpty {
            notes.append("已自动清理 \(deleted.count) 份过期备份")
        }
        if deleted.count < obsolete.count {
            notes.append("\(obsolete.count - deleted.count) 份过期备份清理失败")
        }
        let detail = notes.joined(separator: "；")
        settings.lastStatusMessage = "最近备份：\(fileName)"
        persistConfiguration()
        return detail
    }

    private func clearStatus() {
        statusMessage = nil
        statusDetail = nil
        isStatusError = false
    }

    private func setSuccess(_ title: String, detail: String? = nil) {
        isStatusError = false
        statusMessage = title
        statusDetail = detail
    }

    private func setError(_ detail: String) {
        isStatusError = true
        statusMessage = detail
        statusDetail = nil
    }
}

@MainActor
final class ReaderProgressSync: ObservableObject {
    struct Conflict {
        let remote: WebDAVClient.ProgressFile
        let key: String
        let credentials: WebDAVCredentials
    }

    @Published private(set) var conflict: Conflict?
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    private let client = WebDAVClient()
    private var job: Task<Void, Never>?
    private var revision = UUID()
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private func context(_ book: BookProgress) -> (WebDAVCredentials, String)? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "webdavReadingProgress") else { return nil }
        var credentials = WebDAVBackupCoordinator.shared.credentials
        guard credentials.isConfigured else { return nil }
        credentials.remoteDirectory = WebDAVClient.progressDirectory(readingDirectory: defaults.string(forKey: "webdavReadingDirectory"))
        let parts = [credentials.serverURL, credentials.remoteDirectory, credentials.username, book.name, book.author]
        let key = "readingSync." + ((try? JSONEncoder().encode(parts)) ?? Data()).base64EncodedString()
        return (credentials, key)
    }

    private func remember(_ local: BookProgress, _ remote: BookProgress, key: String) {
        if let data = try? JSONEncoder().encode(BookProgress.SyncBaseline(local: local, remote: remote)) {
            UserDefaults.standard.set(data, forKey: key)
        }
        conflict = nil
    }

    func reset() {
        cancelSync()
        conflict = nil
        status = ""
    }

    private func cancelSync() {
        revision = UUID()
        job?.cancel()
        job = nil
        endBackgroundTask()
        busy = false
    }

    private func startSync(_ operation: @escaping @MainActor (UUID) async -> Void) {
        let token = UUID()
        revision = token
        busy = true
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Sync reading progress") { [weak self] in
            guard let self, revision == token else { return }
            cancelSync()
        }
        job = Task {
            guard !Task.isCancelled else { return }
            await operation(token)
            guard revision == token else { return }
            job = nil
            endBackgroundTask()
            busy = false
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func check(_ local: BookProgress) {
        reset()
        guard let (credentials, key) = context(local) else { status = "请先在 WebDAV 云备份中配置跨设备续读"; return }
        startSync { [self] token in
            do {
                let file = try await client.readProgress(for: local, credentials: credentials)
                guard revision == token, !Task.isCancelled else { return }
                if let file {
                    let baseline = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(BookProgress.SyncBaseline.self, from: $0) }
                    let remote = file.progress
                    switch local.syncAction(remote: remote, since: baseline) {
                    case .synchronized:
                        remember(local, remote, key: key)
                        status = "进度已同步"
                        return
                    case .choose:
                        conflict = Conflict(remote: file, key: key, credentials: credentials)
                        status = "发现不同的云端进度"
                        return
                    case .upload: break
                    }
                }
                try await client.writeProgress(local, replacing: file, credentials: credentials)
                guard revision == token, !Task.isCancelled else { return }
                remember(local, local, key: key)
                status = "已保存本机进度"
            } catch {
                await handle(error, local: local, credentials: credentials, key: key, token: token)
            }
        }
    }

    func keepLocal(_ local: BookProgress) {
        guard !busy, let choice = conflict, let (credentials, key) = context(local), key == choice.key, credentials == choice.credentials else { return }
        startSync { [self] token in
            do {
                try await client.writeProgress(local, replacing: choice.remote, credentials: credentials)
                guard revision == token, !Task.isCancelled else { return }
                remember(local, local, key: choice.key)
                status = "已保存本机进度"
            } catch {
                await handle(error, local: local, credentials: credentials, key: key, token: token)
            }
        }
    }

    private func handle(_ error: Error, local: BookProgress, credentials: WebDAVCredentials, key: String, token: UUID) async {
        guard revision == token, !Task.isCancelled else { return }
        guard case WebDAVError.unexpectedStatus(412, _) = error else { status = error.localizedDescription; return }
        do {
            let updated = try await client.readProgress(for: local, credentials: credentials)
            guard revision == token, !Task.isCancelled else { return }
            if let updated {
                conflict = Conflict(remote: updated, key: key, credentials: credentials)
                status = "另一台设备刚更新了进度，请重新选择"
            } else {
                conflict = nil
                status = "云端记录已被移除，请重新检查"
            }
        } catch { if revision == token { status = error.localizedDescription } }
    }

    func accept(_ local: BookProgress) -> Bool {
        guard let choice = conflict, let (credentials, key) = context(local), key == choice.key, credentials == choice.credentials else { return false }
        remember(local, choice.remote.progress, key: choice.key)
        status = "已采用云端位置"
        return true
    }
}

// MARK: - WebDAV 书库（扫描网盘目录生成书目，勾选导入后可点击直接阅读）

/// WebDAV 网盘中的一个远端文件条目（书或子目录）。
struct WebDAVBookEntry: Identifiable, Hashable, Sendable {
    let id: String                 // 去重标识：绝对 URL
    let name: String               // 文件名（含扩展名）
    let href: String               // 服务器原始 href（保留百分号编码）
    let downloadURL: URL           // 可直接 GET 的绝对地址
    let isDirectory: Bool
    let sizeBytes: Int64
    let lastModified: Date?
    let relativePath: String       // 相对书库根目录的路径，用于分门别类

    /// 只有 epub / txt 是可导入阅读的书籍（与本地书支持格式一致）。
    var isSupportedBook: Bool {
        guard !isDirectory else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "epub" || ext == "txt"
    }

    var displaySize: String {
        guard sizeBytes > 0 else { return "—" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: sizeBytes)
    }
}

enum WebDAVLibraryError: LocalizedError, Sendable {
    case invalidAddress(String)
    case unauthorized
    case notFound(String)
    case unexpectedStatus(Int)
    case malformedListing
    case notAFile
    case emptySelection

    var errorDescription: String? {
        switch self {
        case .invalidAddress(let detail):
            return "WebDAV 地址无效：\(detail)"
        case .unauthorized:
            return "WebDAV 认证失败，请检查账号或应用专用密码"
        case .notFound(let path):
            return "远端目录不存在：\(path)"
        case .unexpectedStatus(let code):
            return "WebDAV 请求失败（HTTP \(code)）"
        case .malformedListing:
            return "无法解析 WebDAV 返回的目录列表"
        case .notAFile:
            return "该条目不是可下载的文件"
        case .emptySelection:
            return "请先勾选要导入的书籍"
        }
    }
}

extension WebDAVLibraryError {
    /// 把底层 URLSession/URLError 转成可操作的中文提示（借鉴 QuillNote 沉淀 F2：
    /// 证书/TLS 错误码统一判定并给出中文步骤，不再只显示系统裸文案
    /// "TLS 错误导致安全连接失败"）。
    static func friendlyMessage(for error: Error) -> String {
        if let lib = error as? WebDAVLibraryError { return lib.localizedDescription }
        if error is CancellationError { return "已取消" }

        // 递归收集错误链上的 code：TLS 错误常藏在 NSUnderlyingError 里。
        let ns = error as NSError
        var codes: [Int] = [ns.code]
        var current = ns
        for _ in 0..<6 {
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            codes.append(underlying.code)
            current = underlying
        }
        let contains: (Int) -> Bool = { codes.contains($0) }

        // 证书 / TLS 握手失败：-1200 安全连接失败、-1201~1205 证书无效/不受信任、
        // -98xx 为 SecureTransport 底层 SSL 错误码。
        let tlsCodes = [-1200, -1201, -1202, -1203, -1204, -1205, -1206,
                        -9801, -9802, -9803, -9804, -9805, -9806, -9807, -9808,
                        -9811, -9812, -9813, -9814, -9815, -9816, -9819, -9820, -9824]
        if tlsCodes.contains(where: contains) {
            return "HTTPS 证书校验失败（TLS 连接被拒绝）。请在「服务器设置」打开「信任自签 HTTPS 证书」后重试；若已打开仍失败，请确认用的是 HTTPS 端口（极空间 https 用 5006、http 用 5005），不要用 http 地址访问 https 端口。"
        }
        // 超时 / 连不上：地址、端口、同网段或防火墙问题。
        if contains(-1001) || contains(-1008) {
            return "连接超时，请检查服务器地址和端口是否正确、手机与 NAS 是否在同一网络（或 VPN 已连接）、NAS 防火墙是否放行。"
        }
        if contains(-1003) || contains(-1004) || contains(-1005) {
            return "无法连接到服务器，请检查地址/端口是否正确，手机与 NAS 是否同网段（或 VPN 已连接）。"
        }
        if contains(-999) { return "已取消" }
        // 兜底：保留系统文案，避免空提示。
        return error.localizedDescription
    }
}

/// Namespace 容错解析 WebDAV `PROPFIND` 的 `multistatus`，返回目录下所有
/// 文件与子目录（兼容 D:/d:/DAV:/默认命名空间，覆盖坚果云、Nextcloud、
/// ownCloud、AList、群晖、Caddy、Apache mod_dav 等）。
enum WebDAVLibraryParser {
    static func parse(_ data: Data, root: URL) throws -> [WebDAVBookEntry] {
        let delegate = ParserDelegate(root: root)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.isMultistatus else {
            throw WebDAVLibraryError.malformedListing
        }
        return delegate.entries
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        let root: URL
        var entries: [WebDAVBookEntry] = []
        private(set) var isMultistatus = false
        private var sawRoot = false
        private var inResponse = false
        private var buffer = ""
        private var href = ""
        private var contentLength: Int64 = 0
        private var lastModified: Date?
        private var isCollection = false

        init(root: URL) { self.root = root }

        private static func localName(_ qualified: String) -> String {
            if let colon = qualified.lastIndex(of: ":") {
                return String(qualified[qualified.index(after: colon)...]).lowercased()
            }
            return qualified.lowercased()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = Self.localName(elementName)
            if !sawRoot {
                sawRoot = true
                isMultistatus = name == "multistatus"
            }
            if name == "response" {
                inResponse = true
                href = ""
                contentLength = 0
                lastModified = nil
                isCollection = false
            } else if inResponse {
                if name == "collection" { isCollection = true }
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inResponse else { return }
            buffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            let name = Self.localName(elementName)
            guard inResponse else { return }
            let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "href":
                href = value
            case "getcontentlength":
                if let bytes = Int64(value), bytes >= 0 { contentLength = bytes }
            case "getlastmodified":
                lastModified = Self.parseDate(value)
            case "response":
                finalizeResponse()
                inResponse = false
            default:
                break
            }
            buffer = ""
        }

        private func finalizeResponse() {
            guard !href.isEmpty else { return }
            let absolute = Self.absoluteURL(for: href, base: root)
            // 跳过目录自身（根响应），只保留其下的条目。
            guard let absolute, absolute.absoluteString != root.absoluteString else { return }
            let decoded = absolute.absoluteString.removingPercentEncoding ?? absolute.absoluteString
            let name = (decoded as NSString).lastPathComponent
            guard !name.isEmpty else { return }
            let relative = Self.relativePath(of: absolute, root: root)
            entries.append(WebDAVBookEntry(
                id: absolute.absoluteString,
                name: name,
                href: href,
                downloadURL: absolute,
                isDirectory: isCollection || href.hasSuffix("/"),
                sizeBytes: contentLength,
                lastModified: lastModified,
                relativePath: relative
            ))
        }

        private static func absoluteURL(for href: String, base: URL) -> URL? {
            if let full = URL(string: href), full.scheme != nil, full.host != nil { return full }
            return URL(string: href, relativeTo: base)?.absoluteURL
        }

        private static func relativePath(of url: URL, root: URL) -> String {
            let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard url.path.hasPrefix(rootPath) else { return "" }
            return String(url.path.dropFirst(rootPath.count))
        }

        private static func parseDate(_ raw: String) -> Date? {
            guard !raw.isEmpty else { return nil }
            for format in [
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEEE, dd-MMM-yy HH:mm:ss zzz",
                "yyyy-MM-dd'T'HH:mm:ssXXXXX",
                "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
            ] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = format
                if let date = formatter.date(from: raw) { return date }
            }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: raw) { return date }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: raw)
        }
    }
}

/// 证书质询处理：开启「信任自签 HTTPS 证书」后，对 serverTrust 质询直接信任，
/// 解决自签证书 / IP 地址证书被系统拒绝（"可能伪装成服务器"）的问题。
/// 关闭时走系统默认验证，公共 CA 证书不受影响。
private final class WebDAVLibrarySessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let allowSelfSigned: Bool

    init(allowSelfSigned: Bool) {
        self.allowSelfSigned = allowSelfSigned
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if allowSelfSigned, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// 独立的 WebDAV 书库客户端：扫描网盘目录（可递归子目录）生成书目，
/// 并把选中的书下载到本地临时文件供 BookLibraryModel 导入书架。
/// 备份/进度同步仍使用原有的 WebDAVClient，两者互不干扰。
struct WebDAVLibraryClient: Sendable {
    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:">
      <d:prop>
        <d:resourcetype/>
        <d:getcontentlength/>
        <d:getlastmodified/>
      </d:prop>
    </d:propfind>
    """.utf8)

    private let session: URLSession

    /// - Parameter allowSelfSigned: 是否信任自签 / 无效 HTTPS 证书（对应 UI 开关）。
    init(allowSelfSigned: Bool = false) {
        let delegate = WebDAVLibrarySessionDelegate(allowSelfSigned: allowSelfSigned)
        session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    /// 扫描书库根目录，recursive=true 时递归所有子目录。
    func listBooks(credentials: WebDAVCredentials, recursive: Bool) async throws -> [WebDAVBookEntry] {
        let endpoint = try WebDAVEndpoint(serverURL: credentials.serverURL, remoteDirectory: credentials.remoteDirectory)
        let root = endpoint.directoryURL
        let collected = try await walk(url: root, root: root, credentials: credentials,
                                       recursive: recursive, depth: 0, visited: [])
        // 只保留可阅读的书籍，按相对路径排序以便分门别类。
        return collected
            .filter { $0.isSupportedBook }
            .sorted { lhs, rhs in
                if lhs.relativePath != rhs.relativePath { return lhs.relativePath < rhs.relativePath }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// 递归返回条目集合；visited 用值传递（Set 为值类型），避免 inout 跨 await，
    /// 满足 Swift 6 严格并发要求。
    private func walk(url: URL, root: URL, credentials: WebDAVCredentials, recursive: Bool,
                      depth: Int, visited: Set<String>) async throws -> [WebDAVBookEntry] {
        guard depth <= 8, !visited.contains(url.absoluteString) else { return [] }
        try Task.checkCancellation()
        var nextVisited = visited
        nextVisited.insert(url.absoluteString)
        let data = try await propfind(url: url, credentials: credentials, depth: "1")
        let entries = try WebDAVLibraryParser.parse(data, root: root)
        guard recursive else { return entries }
        var result = entries
        for directory in entries where directory.isDirectory {
            let nested = try await walk(url: directory.downloadURL, root: root, credentials: credentials,
                                        recursive: true, depth: depth + 1, visited: nextVisited)
            result.append(contentsOf: nested)
        }
        return result
    }

    /// 下载一本书到本地临时文件，返回带正确扩展名的 URL。
    func download(entry: WebDAVBookEntry, credentials: WebDAVCredentials) async throws -> URL {
        guard !entry.isDirectory else { throw WebDAVLibraryError.notAFile }
        var request = makeRequest(method: "GET", url: entry.downloadURL, credentials: credentials)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (tempURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw WebDAVLibraryError.unexpectedStatus(0)
        }
        guard http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tempURL)
            if http.statusCode == 401 || http.statusCode == 403 { throw WebDAVLibraryError.unauthorized }
            throw WebDAVLibraryError.unexpectedStatus(http.statusCode)
        }
        // 保留原始书名作为文件名，导入书架后书名即正确显示；LocalFileService
        // 会自动为同名文件加序号，无需担心冲突。
        let safeName = Self.safeFileName(entry.name)
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-import-\(UUID().uuidString)")
            .appendingPathComponent(safeName)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    /// 去除文件名中的路径分隔符与控制字符，避免下载落盘失败。
    private static func safeFileName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled.epub" : cleaned
    }

    private func propfind(url: URL, credentials: WebDAVCredentials, depth: String) async throws -> Data {
        var request = makeRequest(method: "PROPFIND", url: url, credentials: credentials)
        request.setValue(depth, forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.propfindBody
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WebDAVLibraryError.unexpectedStatus(0) }
        switch http.statusCode {
        case 200, 207: return data
        case 401, 403: throw WebDAVLibraryError.unauthorized
        case 404: throw WebDAVLibraryError.notFound(url.lastPathComponent)
        default: throw WebDAVLibraryError.unexpectedStatus(http.statusCode)
        }
    }

    private func makeRequest(method: String, url: URL, credentials: WebDAVCredentials) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method
        let rawAuth = "\(credentials.username):\(credentials.password)"
        request.setValue("Basic \(Data(rawAuth.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.setValue("Legado-iOS/WebDAVLibrary", forHTTPHeaderField: "User-Agent")
        return request
    }
}
