import Foundation
import UniformTypeIdentifiers

enum SharedInbox {
    static let group = "group.app.altus.cloud"
    static func root() throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var root = container.appendingPathComponent("Incoming")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        return root
    }

    struct Destination: Codable {
        let library: String
        let folder: Int
    }

    static func stage(_ source: URL, suggestedName: String?, destination: Destination? = nil) throws -> String {
        let manager = FileManager.default
        let root = try root()
        let id = UUID().uuidString
        let staging = root.appendingPathComponent("." + id)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        let name = ((suggestedName ?? source.lastPathComponent) as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var finalName = name
        if (name as NSString).pathExtension.isEmpty && !source.pathExtension.isEmpty { finalName += "." + source.pathExtension }
        var payload = staging
        if let destination {
            payload = staging.appendingPathComponent("payload")
            try manager.createDirectory(at: payload, withIntermediateDirectories: false)
            try JSONEncoder().encode(destination).write(to: staging.appendingPathComponent("destination.json"))
        }
        try manager.copyItem(at: source, to: payload.appendingPathComponent(finalName))
        try manager.moveItem(at: staging, to: root.appendingPathComponent(id))
        return id
    }

    static func file(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let directory = try root().appendingPathComponent(id)
        let payload = directory.appendingPathComponent("payload")
        var isDirectory: ObjCBool = false
        let nested = FileManager.default.fileExists(atPath: payload.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let contents = try FileManager.default.contentsOfDirectory(at: nested ? payload : directory, includingPropertiesForKeys: nil)
        guard contents.count == 1, let file = contents.first else { throw CocoaError(.fileNoSuchFile) }
        return file
    }

    static func destination(_ id: String) throws -> Destination? {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let directory = try root().appendingPathComponent(id)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("payload").path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return try JSONDecoder().decode(Destination.self, from: Data(contentsOf: directory.appendingPathComponent("destination.json")))
    }

    static func list(library: String?) throws -> [[String: Any]] {
        let folders = try FileManager.default.contentsOfDirectory(at: root(), includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)
        return try folders.compactMap { folder -> [String: Any]? in
            let id = folder.lastPathComponent
            guard let url = try? file(id) else { return nil }
            var row: [String: Any] = ["id": id, "name": url.lastPathComponent]
            if let target = try destination(id) {
                guard target.library == library else { return nil }
                row["folder"] = target.folder
                row["attempted"] = FileManager.default.fileExists(atPath: folder.appendingPathComponent("attempted").path)
            }
            row["created"] = try folder.resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970 ?? 0
            return row
        }.sorted { ($0["created"] as? Double ?? 0) < ($1["created"] as? Double ?? 0) }
    }

    static func discardUploads(for library: String) {
        guard let directory = try? root(),
              let folders = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return }
        for folder in folders where (try? destination(folder.lastPathComponent))?.library == library {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func stage(_ provider: NSItemProvider, destination: Destination? = nil) async throws {
        guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let suggestedName = provider.suggestedName
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileNoSuchFile) }
                    _ = try SharedInbox.stage(url, suggestedName: suggestedName, destination: destination)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
