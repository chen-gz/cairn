import Foundation

func email(_ id: UInt64, seen: Bool = false) -> EmailSummary {
    EmailSummary(id: id, account: "gmail", mailbox: "INBOX", subject: "Fixture",
                 from: "", from_name: "", flags: seen ? ["\\Seen"] : [])
}

precondition(!isCompatibleCairnHealth(["status": "ok"]))
precondition(!isCompatibleCairnHealth(["status": "ok", "service": "cairn", "protocol": 1]))
precondition(isCompatibleCairnHealth(["status": "ok", "service": "cairn", "protocol": 2]))
precondition(normalizeRemoteHosts(" mail.example.com, proxy.example.com:8443 ") == "mail.example.com,proxy.example.com:8443")
precondition(normalizeRemoteHosts("") == "")
precondition(normalizeRemoteHosts("https://mail.example.com") == nil)
precondition(normalizeRemoteHosts("*.example.com") == nil)
precondition(normalizeRemoteHosts("mail.example.com:99999") == nil)
precondition(normalizeRemoteHosts("mail.example.com,") == nil)
precondition(externalEmailURL("https://example.invalid/view?token=a%2Fb%3D&next=%2Fmessage")?.absoluteString == "https://example.invalid/view?token=a%2Fb%3D&next=%2Fmessage")
precondition(externalEmailURL("http://example.invalid/") != nil)
precondition(externalEmailURL("mailto:alice@example.invalid") != nil)
precondition(externalEmailURL("javascript:alert(1)") == nil)
precondition(externalEmailURL("file:///etc/passwd") == nil)
precondition(externalEmailURL("https:///path") == nil)

let storageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("cairn-token-tests-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: storageRoot) }
let home = storageRoot.appendingPathComponent("home", isDirectory: true)
precondition(cairnConfigDirectory(environment: [:], home: home).path == home.appendingPathComponent(".config/cairn").path)
precondition(cairnConfigDirectory(environment: ["XDG_CONFIG_HOME": "/tmp/custom-config"], home: home).path == "/tmp/custom-config/cairn")
precondition(cairnConfigDirectory(environment: ["XDG_CONFIG_HOME": "relative"], home: home).path == home.appendingPathComponent(".config/cairn").path)

let config = storageRoot.appendingPathComponent("cairn", isDirectory: true)
let firstToken = try loadOrCreateAPIToken(in: config)
let secondToken = try loadOrCreateAPIToken(in: config)
precondition(firstToken == secondToken)
let tokenPath = config.appendingPathComponent("api-token")
let fileAttributes = try FileManager.default.attributesOfItem(atPath: tokenPath.path)
let dirAttributes = try FileManager.default.attributesOfItem(atPath: config.path)
precondition((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
precondition((dirAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tokenPath.path)
let protectedToken = try loadOrCreateAPIToken(in: config)
precondition(protectedToken == firstToken)
let updatedAttributes = try FileManager.default.attributesOfItem(atPath: tokenPath.path)
precondition((updatedAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

final class ConcurrentTokens: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [String] = []
    private(set) var failures = 0

    func record(_ result: Result<String, Error>) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case .success(let token): values.append(token)
        case .failure: failures += 1
        }
    }
}

let concurrent = ConcurrentTokens()
let raceConfig = storageRoot.appendingPathComponent("concurrent", isDirectory: true)
DispatchQueue.concurrentPerform(iterations: 8) { _ in
    concurrent.record(Result { try loadOrCreateAPIToken(in: raceConfig) })
}
precondition(concurrent.failures == 0 && concurrent.values.count == 8 && Set(concurrent.values).count == 1)

let corrupt = storageRoot.appendingPathComponent("corrupt", isDirectory: true)
try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: false)
let corruptToken = corrupt.appendingPathComponent("api-token")
try Data("invalid".utf8).write(to: corruptToken)
do {
    _ = try loadOrCreateAPIToken(in: corrupt)
    preconditionFailure("A corrupt token must not be silently replaced")
} catch APITokenStorageError.invalidToken {}
let corruptContents = try Data(contentsOf: corruptToken)
precondition(corruptContents == Data("invalid".utf8))

let linked = storageRoot.appendingPathComponent("linked", isDirectory: true)
try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false)
try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("api-token"), withDestinationURL: tokenPath)
do {
    _ = try loadOrCreateAPIToken(in: linked)
    preconditionFailure("A symlink must not be used as the token file")
} catch is POSIXError {}

let tracker = InboxNotificationTracker()
var baseline = InboxScan()
let old = (1...250).map { email(UInt64($0)) }
precondition(baseline.append(EmailListResponse(total: 250, unread: 250, emails: Array(old.prefix(200))), offset: 0) == .next(200))
precondition(baseline.append(EmailListResponse(total: 250, unread: 250, emails: Array(old.suffix(50))), offset: 200) == .complete)
precondition(tracker.update(baseline.emails).isEmpty)
let arrivals = (251...310).map { email(UInt64($0)) }
precondition(tracker.update(Array(old.dropFirst(40)) + arrivals).count == 60)
precondition(tracker.update(old + arrivals).isEmpty)
precondition(tracker.update([email(311, seen: true)]).isEmpty)

var inconsistent = InboxScan()
precondition(inconsistent.append(EmailListResponse(total: 250, unread: 250, emails: Array(old.prefix(200))), offset: 0) == .next(200))
precondition(inconsistent.append(EmailListResponse(total: 251, unread: 251, emails: Array(old.suffix(50))), offset: 200) == .retry)
print("macOS backend health, persistent token and notification tests passed")
