import Foundation

@main struct Integration {
    static func main() async {
        do { try await exercise(); print("Mac sync integration checks passed.") }
        catch { FileHandle.standardError.write(Data("Integration failure: \(error)\n".utf8)); exit(1) }
    }
    static func exercise() async throws {
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let server = URL(string: "http://127.0.0.1:" + CommandLine.arguments[2])!
        let cloud = Cloud(server)
        try await cloud.checkSignInServer()
        do {
            _ = try await cloud.signIn("auth/login", credentials: ["username":"user", "password":"wrong-fixture-password"], owner: nil)
            throw SyncError("Expected the server to reject incorrect credentials")
        } catch let error as SyncError where error.message.hasPrefix("Invalid username or password") {}
        guard try await cloud.signIn("auth/login", credentials: ["username":"user", "password":"user"], owner: nil) else {
            throw SyncError("Expected password-only pairing")
        }
        try await cloud.removeSavedToken()
        let local = fixture.appendingPathComponent("local")
        let storage = fixture.appendingPathComponent("storage")
        let pair = Pair(server: server, owner: 2, bookmark: try local.bookmarkData(), rootID: try Stamp.read(local)!.identity, database: UUID())
        let fm = FileManager.default
        let history = fixture.appendingPathComponent("history")
        var engine = try SyncEngine(pair: pair, cloud: cloud, directory: history) { _ in }
        func settle(_ mode: SyncMode = .twoWay) async throws {
            for _ in 0..<20 {
                if try await !engine.pass(mode: mode, dirty: true) { return }
            }
            throw SyncError("Sync failed to converge")
        }
        func write(_ dir: URL, _ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        func check(_ dir: URL, _ name: String, _ expected: String) throws {
            guard try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) == expected else { throw SyncError("Mismatch at \(name)") }
        }
        // Bootstrap a library with a visible child beneath another owner's folders.
        let leaf = "Test/Gloop/Booop"
        try fm.createDirectory(at: storage.appendingPathComponent(leaf), withIntermediateDirectories: true)
        try write(storage, leaf + "/nested.txt", "nested cloud")
        _ = try await cloud.json("folders/")
        _ = try await cloud.json("files/")
        _ = try await cloud.json("sync/", method: "POST")
        func fixtureSQL(_ statement: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [fixture.appendingPathComponent("database.sqlite3").path, statement]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw SyncError("Could not prepare shared-library fixture") }
        }
        try fixtureSQL("UPDATE Folders SET USER_ID=1 WHERE PATH IN ('Test','Test/Gloop'); UPDATE CloudFiles SET USER_ID=1 WHERE NAME='nested.txt'")
        let visible = try await cloud.page(after: 0, until: nil)
        guard visible.items.contains(where: { $0.path == leaf }),
              visible.items.contains(where: { $0.path == "Test" }) else { throw SyncError("Incorrect fixture inventory") }
        try await settle()
        try check(local, leaf + "/nested.txt", "nested cloud")
        try await settle(.receive)
        try check(local, leaf + "/nested.txt", "nested cloud")
        guard try await cloud.page(after: 0, until: nil).until == visible.until else {
            throw SyncError("Initial sync changed the mixed-ownership inventory")
        }
        let other = Cloud(server)
        _ = try await other.json("auth/csrfToken")
        _ = try await other.json("auth/login", method: "POST", body: ["username":"admin", "password":"admin"])
        let otherView = try await other.page(after: 0, until: nil)
        guard otherView.owner != visible.owner, otherView.items == visible.items, otherView.until == visible.until else {
            throw SyncError("Accounts received different libraries")
        }
        // A paired Mac with a legacy account cursor must receive every active path on upgrade.
        try fixtureSQL("DROP INDEX desktop_shared_item")
        let upgrade = try await cloud.page(after: visible.until, until: nil)
        guard Set(upgrade.items.map(\.path)) == Set(visible.items.map(\.path)),
              try await cloud.page(after: upgrade.until, until: nil).items.isEmpty else {
            throw SyncError("Existing Mac did not receive a one-time shared inventory")
        }
        _ = try await cloud.page(after: 0, until: nil)
        try write(storage, "first.txt", "cloud")
        _ = try await cloud.json("sync/", method: "POST")
        try await settle()
        try check(local, "first.txt", "cloud")
        let initial = try await cloud.page(after: 0, until: nil)
        try write(local, "first.txt", "new edit")
        try write(local, "added.txt", "local")
        try await settle()
        try check(storage, "first.txt", "new edit")
        do {
            _ = try await cloud.json("folders/", method: "POST", body: ["name":"stale"], cursor: initial.until, epoch: initial.epoch)
            throw SyncError("Accepted a stale mutation")
        } catch let error as HTTPError where error.status == 412 {}
        try fm.createDirectory(at: local.appendingPathComponent("My folder"), withIntermediateDirectories: false)
        try fm.moveItem(at: local.appendingPathComponent("added.txt"), to: local.appendingPathComponent("My folder/renamed.txt"))
        try await settle()
        try check(storage, "My folder/renamed.txt", "local")
        let changed = try FileHandle(forWritingTo: local.appendingPathComponent("My folder/renamed.txt"))
        try changed.truncate(atOffset: 0)
        try changed.write(contentsOf: Data("renamed and edited".utf8))
        try changed.close()
        try fm.moveItem(at: local.appendingPathComponent("My folder"), to: local.appendingPathComponent("Moved"))
        try await settle()
        try check(storage, "Moved/renamed.txt", "renamed and edited")
        let before = try await cloud.page(after: 0, until: nil)
        try fm.removeItem(at: local.appendingPathComponent("Moved"))
        try await settle(.receive)
        try check(local, "Moved/renamed.txt", "renamed and edited")
        let after = try await cloud.page(after: 0, until: nil)
        guard before.until == after.until else { throw SyncError("Receive-only wrote to the cloud") }
        try write(local, "first.txt", "receive edit")
        try write(local, "extra.txt", "receive addition")
        try await settle(.receive)
        try check(local, "first.txt", "new edit")
        let recovered = try fm.contentsOfDirectory(at: history.appendingPathComponent("Recovered Files"), includingPropertiesForKeys: nil)
        let saved = try recovered.map { try String(contentsOf: $0, encoding: .utf8) }
        guard Set(saved) == ["receive edit", "receive addition"],
              try await cloud.page(after: 0, until: nil).until == after.until else { throw SyncError("Receive-only recovery failed") }
        engine = try SyncEngine(pair: pair, cloud: cloud, directory: history) { _ in }
        try fm.removeItem(at: local.appendingPathComponent("Moved"))
        try await settle()
        guard !fm.fileExists(atPath: storage.appendingPathComponent("Moved").path) else { throw SyncError("Folder deletion failed") }
        try write(storage, "first.txt", "another cloud edit")
        try write(local, "first.txt", "concurrent local edit")
        _ = try await cloud.json("sync/", method: "POST")
        try await settle()
        try check(local, "first.txt", "another cloud edit")
        guard let conflict = try fm.contentsOfDirectory(atPath: storage.path).first(where: { $0.contains("conflict") }) else {
            throw SyncError("Missing conflict copy")
        }
        try check(storage, conflict, "concurrent local edit")
        try fm.moveItem(at: local.appendingPathComponent("first.txt"), to: local.appendingPathComponent("FIRST.txt"))
        try await settle()
        guard try fm.contentsOfDirectory(atPath: storage.path).contains("FIRST.txt") else { throw SyncError("Case-only rename failed") }

        let from = local.appendingPathComponent("FIRST.txt"), to = local.appendingPathComponent("first.txt")
        guard rename(from.path, to.path) == 0 else { throw SyncError("Could not prepare receive-only case rename") }
        try await settle(.receive)
        guard try fm.contentsOfDirectory(atPath: local.path).contains("FIRST.txt") else { throw SyncError("Receive-only casing was not restored") }
        let item = try await cloud.page(after: 0, until: nil).items.last { $0.path == "FIRST.txt" }!
        _ = try await cloud.json("files/\(item.id)", method: "PUT", body: ["name":"REMOTE.txt"])
        try await settle()
        try check(local, "REMOTE.txt", "another cloud edit")
        do {
            _ = try await cloud.download(item, epoch: initial.epoch)
            throw SyncError("Server accepted an obsolete download revision")
        } catch let error as HTTPError where error.status == 412 {}
        _ = try await cloud.json("files/\(item.id)", method: "DELETE")
        try await settle()
        guard !fm.fileExists(atPath: local.appendingPathComponent("REMOTE.txt").path) else { throw SyncError("Cloud deletion failed") }

        for index in 0..<515 {
            try fm.createDirectory(at: storage.appendingPathComponent("dir-\(index)"), withIntermediateDirectories: false)
        }
        _ = try await cloud.json("sync/", method: "POST")
        let page = try await cloud.page(after: 0, until: nil)
        guard page.items.count == 512 else { throw SyncError("Expected a bounded first page") }
        _ = try await cloud.json("folders/", method: "POST", body: ["name":"during-inventory"])
        let tail = try await cloud.page(after: page.items.last!.revision, until: page.until)
        guard tail.items.last?.revision == page.until, !tail.items.contains(where: { $0.path == "during-inventory" }) else { throw SyncError("Snapshot cursor moved") }
        try await settle()
        guard fm.fileExists(atPath: local.appendingPathComponent("during-inventory").path) else { throw SyncError("Lost change during inventory") }

        for i in 0..<12 { try write(storage, "batch-\(i)", "download \(i)") }
        _ = try await cloud.json("sync/", method: "POST")
        let interrupted = Task { try await engine.pass(mode: .twoWay, dirty: true) }
        try await Task.sleep(nanoseconds: 450_000_000)
        interrupted.cancel()
        _ = await interrupted.result
        engine = try SyncEngine(pair: pair, cloud: cloud, directory: history) { _ in }
        try await settle()
        for i in 0..<12 { try check(local, "batch-\(i)", "download \(i)") }

        let tree = local.appendingPathComponent("race")
        try fm.createDirectory(at: tree, withIntermediateDirectories: false)
        try write(tree, "one", "original")
        try write(tree, "two", "keep sibling")
        try await settle()
        try fm.removeItem(at: tree)
        try write(storage.appendingPathComponent("race"), "one", "newer server version")
        _ = try await cloud.json("sync/", method: "POST")
        try await settle()
        try check(tree, "one", "newer server version")
        try check(tree, "two", "keep sibling")
        try check(storage, "race/two", "keep sibling")

        let wrongPair = Pair(server: server, owner: pair.owner, bookmark: pair.bookmark,
                             rootID: "replacement-volume", database: pair.database)
        do {
            _ = try SyncEngine(pair: wrongPair, cloud: cloud, directory: history) { _ in }
            throw SyncError("Accepted a replacement folder")
        } catch let error as SyncError where error.message.contains("original sync folder") {}
        let setup = try await cloud.json("user/totp/setup", method: "POST").0
        guard let secret = setup["secret"] as? String else { throw SyncError("Missing fixture TOTP secret") }
        let otp = Process()
        otp.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        otp.arguments = ["php", "-r", #"$GLOBALS['OHCRUD']=true; require $argv[1].'/public/vendor/autoload.php'; echo OTPHP\TOTP::createFromSecret($argv[2])->now();"#, fixture.path, secret]
        let output = Pipe()
        otp.standardOutput = output
        try otp.run()
        otp.waitUntilExit()
        let code = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        _ = try await cloud.json("user/totp/verify", method: "POST", body: ["code":code])
        let fresh = Cloud(server)
        _ = try await fresh.json("auth/csrfToken")
        let challenge = try await fresh.json("auth/login", method: "POST", body: ["username":"user", "password":"user", "request_api_token":true]).0
        guard challenge["totp_required"] as? Bool == true, challenge["api_token"] == nil else { throw SyncError("Invalid TOTP challenge") }
        guard try await fresh.signIn("auth/verify", credentials: ["code":code], owner: pair.owner) else {
            throw SyncError("Missing complete TOTP pairing")
        }
        let reopened = Cloud(server)
        try await reopened.renew(owner: pair.owner)
        _ = try await reopened.page(after: 0, until: nil)
        _ = try await reopened.json("auth/logout", method: "POST")
        do {
            _ = try await reopened.page(after: 0, until: nil)
            throw SyncError("Expired cookie still authenticated")
        } catch let error as HTTPError where error.status == 401 {}
        try write(local, "while-expired.txt", "queued")
        engine = try SyncEngine(pair: pair, cloud: reopened, directory: history) { _ in }
        _ = try await engine.sync(mode: .twoWay, dirty: true)
        try await settle()
        try check(storage, "while-expired.txt", "queued")

        let rotate = Process()
        rotate.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        rotate.arguments = ["php", "-r", #"$GLOBALS['OHCRUD']=true; require $argv[1].'/public/vendor/autoload.php'; (new ohCRUD\Users())->enableTOKEN(2);"#, fixture.path]
        try rotate.run()
        rotate.waitUntilExit()
        do {
            try await reopened.renew(owner: pair.owner)
            throw SyncError("Rotated token still authenticated")
        } catch is PairingRequired {}
        try await reopened.forget()
        do {
            try await Cloud(server).renew(owner: pair.owner)
            throw SyncError("Disconnected token restored")
        } catch is PairingRequired {}
    }
}
