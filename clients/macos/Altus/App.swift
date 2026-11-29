import SwiftUI
import AppKit
import CoreServices
import ServiceManagement

final class FolderWatch {
    private var stream: FSEventStreamRef?
    let action: () -> Void
    init(_ url: URL, action: @escaping () -> Void) {
        self.action = action
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, context, _, _, _, _ in
            if let context { Unmanaged<FolderWatch>.fromOpaque(context).takeUnretainedValue().action() }
        }, &context, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
        UInt32(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer))
        if let stream { FSEventStreamSetDispatchQueue(stream, .main); FSEventStreamStart(stream) }
    }
    deinit {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var status = "Connect to Altus"
    @Published var active = false
    @Published var signedIn = false
    @Published var challenge = false
    @Published var signInError: String?
    @Published var authenticating = false
    @Published var account = ""
    @Published var pair: Pair?
    @Published var paused = UserDefaults.standard.bool(forKey: "paused")
    @Published var downloads = UserDefaults.standard.integer(forKey: "downloads") {
        didSet { UserDefaults.standard.set(downloads, forKey: "downloads") }
    }
    @Published var mode = SyncMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .twoWay {
        didSet {
            if oldValue == .receive || mode == .receive { defaults.set(true, forKey: "finishReceivePass") }
            defaults.set(mode.rawValue, forKey: "mode")
            restart()
        }
    }
    @Published var login = SMAppService.mainApp.status == .enabled
    private var cloud: Cloud?
    private var owner = 0
    private var restoring = false
    private var disconnecting = false
    private var engine: SyncEngine?
    private var worker: Task<Void, Never>?
    private var debounce: Task<Void, Never>?
    private var dirty = false
    private var watcher: FolderWatch?
    private var timer: Timer?
    private let defaults = UserDefaults.standard

    init() {
        if let data = defaults.data(forKey: "pair") {
            do { pair = try JSONDecoder().decode(Pair.self, from: data) }
            catch { status = "Could not read the saved pairing." }
        }
        if downloads == 0 { downloads = 2; defaults.set(2, forKey: "downloads") }
        if let pair {
            let client = Cloud(pair.server)
            cloud = client
            restore(client)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.schedule(dirty: false) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func restore(_ client: Cloud) {
        guard !restoring, !disconnecting, !authenticating, !challenge else { return }
        restoring = true
        Task {
            defer { restoring = false }
            do {
                guard let pair else { return }
                try await client.renew(owner: pair.owner)
                try await complete(client)
            } catch is PairingRequired {
                status = PairingRequired().localizedDescription
                cloud = nil
            } catch { status = error.localizedDescription }
        }
    }

    @objc private func wake() { schedule() }
    func authenticate(server: String, username: String, password: String, code: String) async {
        guard !authenticating, !restoring, !disconnecting else { return }
        signInError = nil
        authenticating = true
        defer { authenticating = false }
        do {
            let client: Cloud
            if challenge, let cloud {
                client = cloud
                _ = try await client.signIn("auth/verify", credentials: ["code": code], owner: pair?.owner)
            } else {
                let input = server.trimmingCharacters(in: .whitespacesAndNewlines)
                let address = input.contains("://") ? input : "https://" + input
                guard let url = URL(string: address), url.scheme == "https", url.host?.isEmpty == false, url.user == nil,
                      url.password == nil, url.query == nil, url.fragment == nil else { throw SyncError("Enter an HTTPS Altus server address.") }
                if let pair, url != pair.server { throw SyncError("Sign in to the server paired with this folder.") }
                client = Cloud(url)
                cloud = client
                try await client.checkSignInServer()
                if try await !client.signIn("auth/login", credentials: ["username": username, "password": password], owner: pair?.owner) {
                    challenge = true
                    status = "Enter your authenticator code."
                    return
                }
            }
            try await complete(client)
        } catch {
            let message: String
            if let network = error as? URLError,
               [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .notConnectedToInternet].contains(network.code) {
                message = "Couldn’t reach the Altus server. Check the address and your network connection."
            } else {
                message = error.localizedDescription
            }
            signInError = message
            status = message
        }
    }

    private func complete(_ client: Cloud) async throws {
        let (fields, _) = try await client.json("auth/me")
        guard !disconnecting, cloud === client else { throw CancellationError() }
        guard let user = fields["user"] as? [String: Any], let id = user["id"] as? Int,
              pair == nil || pair?.owner == id else { throw SyncError("Sign in with the account paired with this folder.") }
        challenge = false
        owner = id
        account = user["username"] as? String ?? ""
        signedIn = true
        status = "Choose an empty sync folder."
        if pair != nil { try activate() }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Use Sync Folder"
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath(), let cloud else { return }
        do {
            guard try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty,
                  let stamp = try Stamp.read(url), stamp.folder,
                  !State.directory.path.hasPrefix(url.path + "/"), url != State.directory,
                  !url.path.hasPrefix(State.directory.path + "/") else { throw SyncError("Choose an empty folder outside Altus application data.") }
            let value = Pair(server: cloud.server, owner: owner, bookmark: try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
                             rootID: stamp.identity, database: UUID())
            defaults.set(try JSONEncoder().encode(value), forKey: "pair")
            pair = value
            try activate()
        } catch { status = error.localizedDescription }
    }

    private func activate() throws {
        guard let pair, let cloud else { return }
        engine = try SyncEngine(pair: pair, cloud: cloud) { [weak self] progress in
            await self?.progress(progress)
        }
        let folder = try pair.root()
        SyncFolderIcon.apply(to: folder, pairing: pair.database, defaults: defaults)
        watcher = FolderWatch(folder) { [weak self] in
            guard let self else { return }
            self.debounce?.cancel()
            self.debounce = Task {
                try? await Task.sleep(nanoseconds: 750_000_000)
                if !Task.isCancelled { self.schedule() }
            }
        }
        if paused { status = "Paused" } else { schedule() }
    }

    private func progress(_ info: ProgressInfo) { active = info.active; status = info.message }
    func restart() { dirty = true; worker?.cancel(); schedule() }
    func togglePause() {
        paused.toggle()
        defaults.set(paused, forKey: "paused")
        if paused { worker?.cancel(); status = "Paused" } else { schedule() }
    }

    func schedule(dirty force: Bool = true) {
        dirty = dirty || force
        guard signedIn else {
            if pair != nil, let cloud, !challenge { restore(cloud) }
            return
        }
        guard !paused, worker == nil else { return }
        guard let engine else {
            if pair != nil { do { try activate() } catch { status = error.localizedDescription } }
            return
        }
        worker = Task {
            var again = false
            let scan = dirty
            dirty = false
            do {
                let restoring = defaults.bool(forKey: "finishReceivePass")
                again = try await engine.sync(mode: restoring ? .receive : mode, dirty: scan || restoring)
                try Task.checkCancellation()
                if restoring && !again {
                    defaults.removeObject(forKey: "finishReceivePass")
                    again = mode == .twoWay
                }
                try Task.checkCancellation()
                status = "Up to date"
            } catch is CancellationError { }
            catch is PairingRequired {
                signedIn = false
                cloud = nil
                challenge = false
                status = PairingRequired().localizedDescription
            } catch {
                status = error.localizedDescription
            }
            active = false
            worker = nil
            if paused { status = "Paused" }
            else if dirty || again { schedule() }
        }
    }

    func disconnect() async {
        disconnecting = true
        defer { disconnecting = false }
        signedIn = false
        watcher = nil
        debounce?.cancel()
        worker?.cancel()
        await worker?.value
        if let pair { SyncFolderIcon.remove(from: pair, defaults: defaults) }
        let previous = cloud ?? pair.map { Cloud($0.server) }
        cloud = nil
        pair = nil
        engine = nil
        defaults.removeObject(forKey: "pair")
        defaults.removeObject(forKey: "finishReceivePass")
        paused = false
        defaults.removeObject(forKey: "paused")
        challenge = false
        account = ""
        signInError = nil
        status = "Connect to Altus"
        do { try await previous?.forget() }
        catch { status = error.localizedDescription }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { status = error.localizedDescription }
        login = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

struct Preferences: View {
    @ObservedObject var model: Model
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var disconnecting = false
    var body: some View {
        Form {
            Section("Account") {
                if model.signedIn {
                    LabeledContent("Signed in as", value: model.account)
                    if let host = model.pair?.server.host { LabeledContent("Server", value: host) }
                } else {
                    if model.challenge {
                        TextField("Authenticator code", text: $code)
                    } else {
                        TextField("Server", text: $server, prompt: Text(verbatim: "cloud.example.com")).disabled(model.pair != nil)
                        TextField("Username", text: $username)
                        SecureField("Password", text: $password)
                    }
                    if let message = model.signInError {
                        Label(message, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(model.challenge ? "Verify" : "Sign In") {
                        Task {
                            await model.authenticate(server: server, username: username, password: password, code: code)
                            if model.signedIn || model.challenge { password = "" }
                            if model.signedIn { code = "" }
                        }
                    }.keyboardShortcut(.defaultAction).disabled(model.authenticating || (model.challenge ? code.isEmpty : server.isEmpty || username.isEmpty || password.isEmpty))
                    if model.challenge {
                        Button("Back to Sign In") {
                            model.challenge = false
                            model.signInError = nil
                            code = ""
                        }.disabled(model.authenticating)
                    }
                }
                if model.pair != nil {
                    Button("Disconnect…") { disconnecting = true }
                        .confirmationDialog("Disconnect this sync folder?", isPresented: $disconnecting) {
                            Button("Disconnect", role: .destructive) { Task { await model.disconnect() } }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text("Sync will stop. Your local and cloud files will remain available.") }
                }
            }
            Section("Sync") {
                if let pair = model.pair {
                    LabeledContent("Folder", value: (try? pair.root().path) ?? "Unavailable")
                } else {
                    Button("Choose Empty Folder…") { model.choose() }.disabled(!model.signedIn)
                }
                Picker("Mode", selection: $model.mode) {
                    ForEach(SyncMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if model.mode == .receive {
                    Text("Local edits are saved in Recovered Files. Cloud files are restored automatically.").font(.callout).foregroundStyle(.secondary)
                }
                LabeledContent("Concurrent downloads") {
                    HStack {
                        Text(String(model.downloads)).monospacedDigit()
                        Stepper("Concurrent downloads", value: $model.downloads, in: 1...8)
                            .labelsHidden().accessibilityValue(String(model.downloads))
                    }
                }
            }
            Section {
                Toggle("Launch at login", isOn: Binding(get: { model.login }, set: model.setLogin))
                if model.signedIn || model.status != model.signInError {
                    LabeledContent("Status") { Text(model.status).textSelection(.enabled) }
                }
            }
        }.formStyle(.grouped).frame(width: 480).fixedSize(horizontal: false, vertical: true)
            .onAppear { if let pair = model.pair { server = pair.server.absoluteString }; model.login = SMAppService.mainApp.status == .enabled }
    }
}

private enum MenuGear {
    static let frames: [NSImage] = {
        guard let symbol = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) else { return [] }
        let count = 80
        return (0..<count).map { step in
            let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { bounds in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                context.saveGState()
                defer { context.restoreGState() }
                context.translateBy(x: bounds.midX, y: bounds.midY)
                context.rotate(by: -2 * .pi * CGFloat(step) / CGFloat(count))
                let scale = 18 / max(symbol.size.width, symbol.size.height)
                let width = symbol.size.width * scale, height = symbol.size.height * scale
                symbol.draw(in: NSRect(x: -width / 2, y: -height / 2, width: width, height: height))
                return true
            }
            image.isTemplate = true
            return image
        }
    }()
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = Model()
    var item: NSStatusItem!
    var window: NSWindow?
    var observation: Any?
    private var gearTimer: Timer?
    private var gearFrame = 0

    private func animateGear(_ active: Bool) {
        guard active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !MenuGear.frames.isEmpty else {
            gearTimer?.invalidate()
            gearTimer = nil
            gearFrame = 0
            item.button?.image = MenuGear.frames.first
            return
        }
        guard gearTimer == nil else { return }
        let timer = Timer(timeInterval: 4.0 / Double(MenuGear.frames.count), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gearFrame = (self.gearFrame + 1) % MenuGear.frames.count
                self.item.button?.image = MenuGear.frames[self.gearFrame]
            }
        }
        gearTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.imagePosition = .imageOnly
        item.button?.image = MenuGear.frames.first
        item.button?.setAccessibilityLabel("Altus")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        observation = model.$active.combineLatest(model.$status).sink { [weak self] active, status in
            self?.item.button?.toolTip = "Altus · " + status
            self?.animateGear(active)
        }
        if model.pair == nil { settings() }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: model.status, action: nil, keyEquivalent: "")
        func add(_ title: String, _ selector: Selector, _ key: String = "") {
            menu.addItem(withTitle: title, action: selector, keyEquivalent: key).target = self
        }
        if model.pair != nil {
            add("Open Sync Folder", #selector(openFolder))
            add("Sync Now", #selector(sync))
            add(model.paused ? "Resume" : "Pause", #selector(pause))
        }
        if FileManager.default.fileExists(atPath: SyncEngine.recovery.path) { add("Open Recovered Files", #selector(recovered)) }
        menu.addItem(.separator())
        add("Settings…", #selector(settings), ",")
        add("Quit Altus", #selector(quit), "q")
    }
    @objc func settings() {
        if window == nil {
            window = NSWindow(contentViewController: NSHostingController(rootView: Preferences(model: model)))
            window?.title = "Altus Settings"
            window?.styleMask = [.titled, .closable]
            window?.isReleasedWhenClosed = false
            window?.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func openFolder() { if let url = try? model.pair?.root() { NSWorkspace.shared.open(url) } }
    @objc func recovered() { NSWorkspace.shared.open(SyncEngine.recovery) }
    @objc func sync() { model.schedule() }
    @objc func pause() { model.togglePause() }
    @objc func quit() { NSApp.terminate(nil) }
}

@main struct AltusMac: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene { Settings { EmptyView() } }
}
