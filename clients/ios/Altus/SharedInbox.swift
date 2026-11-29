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

    static func stage(_ source: URL, suggestedName: String?) throws -> String {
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
        try manager.copyItem(at: source, to: staging.appendingPathComponent(finalName))
        try manager.moveItem(at: staging, to: root.appendingPathComponent(id))
        return id
    }

    static func file(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let contents = try FileManager.default.contentsOfDirectory(at: root().appendingPathComponent(id), includingPropertiesForKeys: nil)
        guard contents.count == 1, let file = contents.first else { throw CocoaError(.fileNoSuchFile) }
        return file
    }

    static func list() throws -> [[String: String]] {
        try FileManager.default.contentsOfDirectory(at: root(), includingPropertiesForKeys: nil, options: .skipsHiddenFiles).compactMap { folder in
            let id = folder.lastPathComponent
            guard let url = try? file(id) else { return nil }
            return ["id": id, "name": url.lastPathComponent]
        }.sorted { ($0["name"] ?? "") < ($1["name"] ?? "") }
    }
    static func stage(_ provider: NSItemProvider) async throws {
        guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let suggestedName = provider.suggestedName
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileNoSuchFile) }
                    _ = try SharedInbox.stage(url, suggestedName: suggestedName)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
