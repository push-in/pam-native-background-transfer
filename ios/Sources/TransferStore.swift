import Foundation

/// Encrypted, non-backed-up storage of each transfer's last response body.
protocol ResponseBodies {
    func read(_ id: String) throws -> String?
    func write(_ id: String, _ body: String) throws
    func delete(_ id: String)
}

/// Persistent registry of public transfer records with live listeners.
/// Progress is published at most every 200 ms and persisted at most once per
/// second; lifecycle changes are always persisted and published.
///
/// The record in `UserDefaults` (which iCloud and computer backups include)
/// never holds the response body: bodies (up to 256 KiB each, kept until
/// `prune()`/`forget()`) live in `responses` and are read the first time a
/// record is asked for, not at start.
final class TransferStore: @unchecked Sendable {
    static let shared = TransferStore()
    private let key = "dev.pam.background-transfer.v3"
    private let defaults: UserDefaults
    private let responses: ResponseBodies
    private let lock = NSLock()
    private var records: [String: TransferRecord] = [:]
    private var unread: Set<String> = []
    private var listeners: [String: [UUID: (TransferRecord) -> Void]] = [:]
    private var lastPublished: [String: TimeInterval] = [:]
    private var lastPersisted: [String: TimeInterval] = [:]

    init(defaults: UserDefaults = .standard, responses: ResponseBodies = TransferFiles.Responses()) {
        self.defaults = defaults
        self.responses = responses
        var plainBodies: [TransferRecord] = []
        for (id, value) in defaults.dictionary(forKey: key) ?? [:] {
            guard let data = value as? Data, var record = try? JSONDecoder().decode(TransferRecord.self, from: data) else { continue }
            // 0.5.0 and older kept the body in the plain-text record.
            if let legacy = try? JSONDecoder().decode(PlainResponse.self, from: data), let body = legacy.responseBody, !body.isEmpty {
                record.responseBody = body
                plainBodies.append(record)
            } else {
                unread.insert(id)
            }
            records[id] = record
        }
        for record in plainBodies { persist(record, bodyChanged: true) }
    }

    func get(_ id: String) -> TransferRecord? {
        lock.lock()
        defer { lock.unlock() }
        return loaded(id)
    }

    func all(tag: String? = nil) -> [TransferRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.filter { tag == nil || $0.tag == tag }.sorted { $0.createdAt > $1.createdAt }.compactMap { loaded($0.id) }
    }

    func findUnfinished(unique: String) -> TransferRecord? {
        lock.lock()
        defer { lock.unlock() }
        return records.values.first { $0.unique == unique && !TransferStates.finished($0.state) }.flatMap { loaded($0.id) }
    }

    /// Identifiers of transfers that have not finished, without reading any body.
    func unfinishedIDs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.filter { !TransferStates.finished($0.state) }.map(\.id)
    }

    /// Finished transfers last changed at or before `cutoff`, without reading any body.
    func finished(before cutoff: Int64) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.filter { TransferStates.finished($0.state) && $0.updatedAt <= cutoff }.map(\.id)
    }

    func ids() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(records.keys)
    }

    func put(_ record: TransferRecord) {
        lock.lock()
        records[record.id] = record
        unread.remove(record.id)
        lock.unlock()
        persist(record, bodyChanged: true)
        publish(record)
    }

    @discardableResult
    func update(_ id: String, _ change: (inout TransferRecord) -> Void) -> TransferRecord? {
        lock.lock()
        guard var record = loaded(id) else {
            lock.unlock()
            return nil
        }
        let previousBody = record.responseBody
        change(&record)
        record.updatedAt = TransferRecord.now()
        records[id] = record
        lock.unlock()
        persist(record, bodyChanged: record.responseBody != previousBody)
        publish(record)
        return record
    }

    func progress(_ id: String, transferred: Int64, total: Int64) {
        lock.lock()
        guard var record = records[id], !TransferStates.finished(record.state) else {
            lock.unlock()
            return
        }
        record.transferred = transferred
        record.total = total
        record.updatedAt = TransferRecord.now()
        records[id] = record
        let now = Date().timeIntervalSince1970
        let shouldPersist = now - (lastPersisted[id] ?? 0) >= 1
        let shouldPublish = now - (lastPublished[id] ?? 0) >= 0.2 || (total > 0 && transferred >= total)
        if shouldPersist { lastPersisted[id] = now }
        lock.unlock()
        if shouldPersist { persist(record, bodyChanged: false) }
        if shouldPublish { publish(record) }
    }

    func remove(_ id: String) {
        lock.lock()
        records[id] = nil
        unread.remove(id)
        lastPersisted[id] = nil
        lastPublished[id] = nil
        var stored = defaults.dictionary(forKey: key) ?? [:]
        stored[id] = nil
        defaults.set(stored, forKey: key)
        lock.unlock()
        responses.delete(id)
    }

    func observe(_ id: String, _ listener: @escaping (TransferRecord) -> Void) -> () -> Void {
        let token = UUID()
        lock.lock()
        listeners[id, default: [:]][token] = listener
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.listeners[id]?[token] = nil
            self.lock.unlock()
        }
    }

    /// Caller holds `lock`, so an update never races the first read of a body.
    private func loaded(_ id: String) -> TransferRecord? {
        guard var record = records[id] else { return nil }
        guard unread.remove(id) != nil else { return record }
        if let body = (try? responses.read(id)) ?? nil, !body.isEmpty {
            record.responseBody = body
            records[id] = record
        }
        return record
    }

    private func persist(_ record: TransferRecord, bodyChanged: Bool) {
        if bodyChanged {
            // If the key is unavailable the body stays in memory only: it is never written in clear.
            if record.responseBody.isEmpty {
                responses.delete(record.id)
            } else {
                try? responses.write(record.id, record.responseBody)
            }
        }
        guard let data = try? JSONEncoder().encode(record) else { return }
        lock.lock()
        var stored = defaults.dictionary(forKey: key) ?? [:]
        stored[record.id] = data
        defaults.set(stored, forKey: key)
        lock.unlock()
    }

    private func publish(_ record: TransferRecord) {
        lock.lock()
        lastPublished[record.id] = Date().timeIntervalSince1970
        let targets = Array((listeners[record.id] ?? [:]).values)
        lock.unlock()
        targets.forEach { $0(record) }
    }

    private struct PlainResponse: Decodable {
        var responseBody: String?
    }
}

/// Encrypted spec, checkpoint and response files of one transfer.
enum TransferFiles {
    private static let response = "response.enc"

    static func writeSpec(_ id: String, _ json: String) throws {
        try TransferCrypto.writeFile(TransferPaths.workDirectory(id).appendingPathComponent("spec.enc"), json)
    }

    static func readSpec(_ id: String) throws -> TransferSpec {
        try TransferSpec.parse(TransferCrypto.readFile(TransferPaths.workDirectory(id).appendingPathComponent("spec.enc")))
    }

    static func hasSpec(_ id: String) -> Bool {
        (try? TransferPaths.workDirectory(id).appendingPathComponent("spec.enc")).map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false
    }

    static func writeProgress(_ id: String, _ progress: TransferProgress) throws {
        let json = String(decoding: try JSONEncoder().encode(progress), as: UTF8.self)
        try TransferCrypto.writeFile(TransferPaths.workDirectory(id).appendingPathComponent("progress.enc"), json)
    }

    static func readProgress(_ id: String) -> TransferProgress {
        guard let file = try? TransferPaths.workDirectory(id).appendingPathComponent("progress.enc"),
              let json = try? TransferCrypto.readFile(file),
              let progress = try? JSONDecoder().decode(TransferProgress.self, from: Data(json.utf8)) else {
            return TransferProgress()
        }
        return progress
    }

    static func delete(_ id: String) {
        if let directory = try? TransferPaths.workDirectory(id) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// After a success: drops the spec, checkpoint and transcodes, keeps the response body.
    static func deletePayload(_ id: String) {
        guard let directory = try? TransferPaths.workDirectory(id) else { return }
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent != response {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Deletes working directories of transfers that no longer have a record.
    static func deleteOrphans(known: Set<String>) {
        let root = TransferPaths.workRoot
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where !known.contains(entry.lastPathComponent) {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// The last response body of each transfer, sealed next to its payload
    /// (excluded from backups, protected until first unlock) until `forget()`/`prune()`.
    struct Responses: ResponseBodies {
        func read(_ id: String) throws -> String? {
            guard let file = Self.existing(id), FileManager.default.fileExists(atPath: file.path) else { return nil }
            return try TransferCrypto.readFile(file)
        }

        func write(_ id: String, _ body: String) throws {
            try TransferCrypto.writeFile(TransferPaths.workDirectory(id).appendingPathComponent(TransferFiles.response), body)
        }

        func delete(_ id: String) {
            if let file = Self.existing(id) { try? FileManager.default.removeItem(at: file) }
        }

        /// Reading or deleting must not create the working directory of a transfer that has none.
        private static func existing(_ id: String) -> URL? {
            guard id.range(of: "^[A-Za-z0-9-]{8,64}$", options: .regularExpression) != nil else { return nil }
            return TransferPaths.workRoot.appendingPathComponent(id, isDirectory: true).appendingPathComponent(TransferFiles.response)
        }
    }
}
