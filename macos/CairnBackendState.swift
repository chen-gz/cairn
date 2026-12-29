import Foundation
import Darwin

/// Only allow schemes that the email reader supports, even when a URL is
/// received through WebKit's native message bridge.
func externalEmailURL(_ raw: String) -> URL? {
    guard let url = URL(string: raw),
          let scheme = url.scheme?.lowercased() else { return nil }
    switch scheme {
    case "http", "https":
        guard let host = url.host, !host.isEmpty else { return nil }
    case "mailto":
        break
    default:
        return nil
    }
    return url
}

func cairnConfigDirectory(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
) -> URL {
    let base: URL
    if let configHome = environment["XDG_CONFIG_HOME"], configHome.hasPrefix("/") {
        base = URL(fileURLWithPath: configHome, isDirectory: true)
    } else {
        base = home.appendingPathComponent(".config", isDirectory: true)
    }
    return base.appendingPathComponent("cairn", isDirectory: true)
}

enum APITokenStorageError: LocalizedError {
    case unsafeDirectory
    case unsafeFile
    case invalidToken

    var errorDescription: String? {
        switch self {
        case .unsafeDirectory: return "The Cairn configuration directory must belong to the current user."
        case .unsafeFile: return "The API token must be a regular file belonging to the current user."
        case .invalidToken: return "The saved API token is invalid."
        }
    }
}

private func tokenStoragePOSIXError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

/// Keep the token private and publish a fully written file before another
/// instance can read it. Existing tokens are reused even across app updates.
func loadOrCreateAPIToken(in directory: URL = cairnConfigDirectory()) throws -> String {
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directoryFD >= 0 else { throw tokenStoragePOSIXError() }
    defer { close(directoryFD) }

    var directoryStat = stat()
    guard fstat(directoryFD, &directoryStat) == 0 else { throw tokenStoragePOSIXError() }
    guard directoryStat.st_uid == getuid(),
          directoryStat.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
        throw APITokenStorageError.unsafeDirectory
    }
    guard fchmod(directoryFD, 0o700) == 0 else { throw tokenStoragePOSIXError() }

    func readExisting() throws -> String? {
        let fd = openat(directoryFD, "api-token", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw tokenStoragePOSIXError()
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw tokenStoragePOSIXError() }
        guard info.st_uid == getuid(), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw APITokenStorageError.unsafeFile
        }
        guard fchmod(fd, 0o600) == 0 else { throw tokenStoragePOSIXError() }
        guard info.st_size <= 256,
              let data = try file.read(upToCount: 257),
              let text = String(data: data, encoding: .utf8) else {
            throw APITokenStorageError.invalidToken
        }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard (32...256).contains(token.utf8.count),
              token.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw APITokenStorageError.invalidToken
        }
        return token
    }

    if let token = try readExisting() { return token }

    let token = UUID().uuidString + UUID().uuidString
    let temporaryName = ".api-token-" + UUID().uuidString
    let fd = openat(directoryFD, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard fd >= 0 else { throw tokenStoragePOSIXError() }
    defer { unlinkat(directoryFD, temporaryName, 0) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    guard fchmod(fd, 0o600) == 0 else { throw tokenStoragePOSIXError() }
    try file.write(contentsOf: Data(token.utf8))
    try file.synchronize()

    // A hard link publishes the complete token atomically and never replaces
    // a token another Cairn process has already created.
    if linkat(directoryFD, temporaryName, directoryFD, "api-token", 0) == 0 {
        return token
    }
    guard errno == EEXIST else { throw tokenStoragePOSIXError() }
    guard let existing = try readExisting() else { throw APITokenStorageError.invalidToken }
    return existing
}

struct EmailListResponse: Decodable {
    let total: Int
    let unread: Int
    let emails: [EmailSummary]
}

struct EmailSummary: Decodable {
    let id: UInt64
    let account: String
    let mailbox: String
    let subject: String
    let from: String
    let from_name: String
    let flags: [String]
}

func isCompatibleCairnHealth(_ value: [String: Any]) -> Bool {
    value["service"] as? String == "cairn" &&
    value["protocol"] as? Int == 2 &&
    value["status"] as? String == "ok"
}

func normalizeRemoteHosts(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]")
    let entries = trimmed.split(separator: ",", omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespaces)
    }
    for entry in entries {
        guard !entry.isEmpty, entry.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let components = URLComponents(string: "https://" + entry),
              let hostname = components.host, !hostname.isEmpty, components.url != nil else { return nil }
        if entry.first == "[" {
            guard entry.contains("]") else { return nil }
        } else {
            let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
            guard hostname.count <= 253, labels.allSatisfy({
                !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-"
            }) else { return nil }
        }
        if entry.hasSuffix(":") { return nil }
        if let port = components.port, !(1...65535).contains(port) { return nil }
    }
    return entries.joined(separator: ",")
}

struct InboxMessageKey: Hashable {
    let account: String
    let mailbox: String
    let id: UInt64

    init(_ email: EmailSummary) {
        account = email.account
        mailbox = email.mailbox
        id = email.id
    }
}

final class InboxNotificationTracker {
    private let lock = NSLock()
    private var known = Set<InboxMessageKey>()
    private var seeded = false

    func update(_ emails: [EmailSummary]) -> [EmailSummary] {
        lock.lock()
        defer { lock.unlock() }
        let newUnread = emails.filter { email in
            let new = known.insert(InboxMessageKey(email)).inserted
            return seeded && new && !email.flags.contains("\\Seen")
        }
        seeded = true
        return newUnread
    }
}

/// A partial or inconsistent scan cannot seed the notification baseline.
struct InboxScan {
    enum Step: Equatable { case next(Int), retry, complete }
    private(set) var emails: [EmailSummary] = []
    private(set) var unread = 0
    private var expectedTotal: Int?
    private var keys = Set<InboxMessageKey>()

    mutating func append(_ page: EmailListResponse, offset: Int) -> Step {
        if expectedTotal == nil {
            expectedTotal = page.total
            unread = page.unread
        }
        guard expectedTotal == page.total, offset == emails.count else { return .retry }
        for email in page.emails {
            guard keys.insert(InboxMessageKey(email)).inserted else { return .retry }
            emails.append(email)
        }
        if emails.count == page.total { return .complete }
        guard !page.emails.isEmpty, emails.count < page.total else { return .retry }
        return .next(emails.count)
    }
}
