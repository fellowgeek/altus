import AppKit
import CryptoKit
import UniformTypeIdentifiers

enum SyncFolderIcon {
    // Finder stores a custom folder icon in the resource fork of this invisible file.
    private static func signature(in folder: URL) -> Data? {
        let fork = folder.appendingPathComponent("Icon\r/..namedfork/rsrc")
        guard let data = try? Data(contentsOf: fork), !data.isEmpty else { return nil }
        return Data(SHA256.hash(data: data))
    }

    static func apply(to folder: URL, pairing: UUID, defaults: UserDefaults) {
        let key = "syncFolderIcon." + pairing.uuidString
        if let installed = defaults.data(forKey: key) {
            guard defaults.integer(forKey: key + ".version") < 2,
                  signature(in: folder) == installed else { return }
        } else {
            guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("Icon\r").path),
                  (try? folder.resourceValues(forKeys: [.customIconKey]).customIcon) == nil else { return }
        }

        let base = NSWorkspace.shared.icon(for: .folder)
        let finderBlue = NSColor(srgbRed: 78 / 255, green: 163 / 255, blue: 202 / 255, alpha: 1)
        guard let cloud = NSImage(systemSymbolName: "cloud.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [finderBlue])) else { return }
        let icon = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { bounds in
            base.draw(in: bounds)
            let width = bounds.width * 0.44
            let height = width * cloud.size.height / cloud.size.width
            let badge = NSRect(x: bounds.midX - width / 2, y: bounds.height * 0.44 - height / 2,
                               width: width, height: height)
            cloud.draw(in: badge)
            return true
        }
        if NSWorkspace.shared.setIcon(icon, forFile: folder.path, options: []), let digest = signature(in: folder) {
            defaults.set(digest, forKey: key)
            defaults.set(2, forKey: key + ".version")
        }
    }

    static func remove(from pair: Pair, defaults: UserDefaults) {
        let key = "syncFolderIcon." + pair.database.uuidString
        defer {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: key + ".version")
        }
        guard let digest = defaults.data(forKey: key), let folder = try? pair.root(),
              signature(in: folder) == digest else { return }
        NSWorkspace.shared.setIcon(nil, forFile: folder.path, options: [])
    }
}
