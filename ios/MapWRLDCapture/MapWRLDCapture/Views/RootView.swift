import SwiftUI

struct RootView: View {
    @EnvironmentObject private var store: CaptureStore
    @EnvironmentObject private var queue: UploadQueue
    @State private var buildingId = "mcnutt-hall-261793901"
    @State private var downloading = false
    @State private var error: String?
    @State private var showSettings = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    HStack {
                        TextField("Building ID", text: $buildingId).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(downloading ? "…" : "Download") { Task { await download() } }.disabled(downloading || buildingId.isEmpty)
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                } header: { Text("Download for offline use") } footer: {
                    Text("Buildings with a surface registry (data/field-surfaces). Downloaded buildings work without a connection.")
                }
                Section("Offline buildings") {
                    if store.packages.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                    ForEach(store.packages.values.sorted { $0.displayName < $1.displayName }, id: \.buildingId) { pkg in
                        NavigationLink(value: pkg.buildingId) {
                            VStack(alignment: .leading) {
                                Text(pkg.displayName).font(.headline)
                                Text("\(pkg.surfaces.count) surfaces · \(store.captures.filter { $0.buildingId == pkg.buildingId }.count) captures")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Upload queue") {
                    let waiting = store.captures.filter { [.captured, .uploading].contains($0.state) }.count
                    Label(queue.online ? "Online" : "Offline: captures are saved and will upload later",
                          systemImage: queue.online ? "wifi" : "wifi.slash")
                    Text("\(waiting) waiting to upload").foregroundStyle(.secondary)
                    if let message = queue.lastMessage { Text(message).font(.footnote).foregroundStyle(.orange) }
                    Button("Retry now") { queue.kick() }
                }
            }
            .navigationTitle("MapWRLD Capture")
            .navigationDestination(for: String.self) { id in
                if let pkg = store.packages[id] { BuildingView(package: pkg) }
            }
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gear") } }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .task { await debugAutoOpen() }
        }
    }

    @State private var path: [String] = []

    /// DEBUG builds only: lets simulator runs be driven from the command line
    /// (SIMCTL_CHILD_MWRLD_SERVER / _TOKEN / _OPEN). Compiled out of release builds.
    private func debugAutoOpen() async {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let server = env["MWRLD_SERVER"] { UserDefaults.standard.set(server, forKey: "serverURL") }
        if let token = env["MWRLD_TOKEN"] { Keychain.set(token, for: "deviceToken") }
        if let open = env["MWRLD_OPEN"] {
            buildingId = open
            await download()
            if store.packages[open] != nil { path = [open] }
        }
        #endif
    }

    private func download() async {
        guard let api = APIClient.fromSettings() else { error = APIError.notPaired.localizedDescription; return }
        downloading = true
        defer { downloading = false }
        do {
            let (pkg, raw) = try await api.package(buildingId: buildingId.trimmingCharacters(in: .whitespaces))
            try store.savePackage(pkg, raw: raw)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("serverURL") private var serverURL = ""
    @State private var token = Keychain.get("deviceToken") ?? ""
    @State private var result: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://your-deployment.vercel.app", text: $serverURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Server") } footer: { Text("The MapWRLD deployment, or your Mac's LAN address for local testing.") }
                Section {
                    SecureField("mwrld_dev_…", text: $token).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Device token") } footer: {
                    Text("Issued once with `node scripts/field/issue-token.ts device \"My iPhone\"`. Stored in this phone's Keychain only.")
                }
                Button("Save and test") {
                    Keychain.set(token.trimmingCharacters(in: .whitespacesAndNewlines), for: "deviceToken")
                    Task { await test() }
                }
                if let result { Text(result).font(.footnote) }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func test() async {
        guard let api = APIClient.fromSettings() else { result = "Enter a server URL and token."; return }
        do {
            _ = try await api.status(buildingId: "-", surfaceId: "-")
            result = "Connected."
        } catch APIError.http(let code, _) where code == 400 || code == 404 {
            result = "Connected and authorised."   // the token was accepted; the dummy query was not
        } catch {
            result = error.localizedDescription
        }
    }
}
