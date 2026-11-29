import Foundation
import SQLite3
import Darwin

struct Stamp: Codable, Equatable {
    let inode: UInt64
    let device: Int32
    let size: Int64
    let seconds: Int
    let nanos: Int
    let born: Int
    let type: UInt16
    var folder: Bool { type == S_IFDIR }
    var identity: String { "\(device)/\(inode)/\(born)" }
    static func read(_ url: URL) throws -> Stamp? {
        var s = stat()
        guard lstat(url.path, &s) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Stamp(inode: s.st_ino, device: s.st_dev, size: s.st_size, seconds: s.st_mtimespec.tv_sec,
                     nanos: s.st_mtimespec.tv_nsec, born: s.st_birthtimespec.tv_sec, type: s.st_mode & S_IFMT)
    }
}

struct Base: Codable {
    var item: RemoteItem
    var stamp: Stamp
}

struct Pair: Codable {
    let server: URL
    let owner: Int
    let bookmark: Data
    let rootID: String
    let database: UUID
    func root() throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard try Stamp.read(url)?.identity == rootID else { throw SyncError("Reconnect the original sync folder to continue.") }
        return url
    }
}

final class State {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Altus Mac")
    }
    private var db: OpaquePointer?
    init(_ id: UUID, directory: URL = State.directory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(id.uuidString + ".sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw SyncError("Could not open sync history.") }
        try execute("CREATE TABLE IF NOT EXISTS records(bucket TEXT,key TEXT,value BLOB,PRIMARY KEY(bucket,key))")
    }
    deinit { sqlite3_close(db) }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SyncError(String(cString: sqlite3_errmsg(db))) }
    }
    func read<T: Decodable>(_ bucket: String, _: T.Type) throws -> [String: T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT key,value FROM records WHERE bucket=?", -1, &stmt, nil) == SQLITE_OK else { throw error }
        defer { sqlite3_finalize(stmt) }
        bind(bucket, stmt, 1)
        var values = [String: T]()
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            let data = Data(bytes: sqlite3_column_blob(stmt, 1), count: Int(sqlite3_column_bytes(stmt, 1)))
            values[String(cString: sqlite3_column_text(stmt, 0))] = try JSONDecoder().decode(T.self, from: data)
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw error }
        return values
    }
    private var error: SyncError { SyncError(String(cString: sqlite3_errmsg(db))) }
    private func bind(_ value: String, _ stmt: OpaquePointer?, _ index: Int32) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    func set<T: Encodable>(_ bucket: String, _ key: String, _ value: T?) throws {
        var stmt: OpaquePointer?
        let sql = value == nil ? "DELETE FROM records WHERE bucket=? AND key=?" : "INSERT OR REPLACE INTO records VALUES(?,?,?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw error }
        defer { sqlite3_finalize(stmt) }
        bind(bucket, stmt, 1)
        bind(key, stmt, 2)
        if let value {
            let data = try JSONEncoder().encode(value)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error }
    }
}
