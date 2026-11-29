import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ViaCore
import ViaOpenConnect

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var serverFocused: Bool
    @State var draft: Profile
    let isNew: Bool
    let save: (Profile, String?) throws -> Void
    @State private var advanced = false
    @State private var password = ""
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "New VPN Profile" : "Edit VPN Profile").font(.title2.weight(.semibold))
            Form {
                Section("Connection") {
                    TextField("Server address", text: $draft.server, prompt: Text("vpn.example.com"))
                        .focused($serverFocused)
                    TextField("Name", text: $draft.name, prompt: Text("Optional"))
                }
                Section("Sign-in") {
                    Picker("Method", selection: $draft.login) {
                        ForEach(LoginMethod.allCases) { Text($0.title).tag($0) }
                    }
                    if draft.login == .password {
                        TextField("Username", text: $draft.username, prompt: Text("Your VPN account"))
                        SecureField("Password", text: $password, prompt: Text("Optional"))
                            .textContentType(.password)
                        Text("If entered, the password is saved in Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    Picker("Protocol", selection: $draft.vpnProtocol) {
                        ForEach(VPNProtocol.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("Login group", text: $draft.group, prompt: Text("Optional"))
                    Toggle("Use HTTPS transport only", isOn: $draft.disableUDP)
                        .help("Disable the UDP transport if your network blocks it.")
                }
                applicationSection(blocked: false)
                applicationSection(blocked: true)
            }
            .formStyle(.grouped)
            .frame(height: 470)
            if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Profile" : "Save") {
                    do {
                        try save(draft, draft.login == .password && !password.isEmpty ? password : nil)
                        password = ""
                        dismiss()
                    } catch {
                        issue = error.localizedDescription
                        if (error as? ViaError) == .invalidServer { serverFocused = true }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draft.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          (draft.login == .password && draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .onChange(of: draft.login) { _, method in
            if method != .password { password = "" }
        }
        .padding(23)
        .frame(width: 465)
        .onAppear {
            serverFocused = isNew
            advanced = draft.vpnProtocol != .ssl || !draft.group.isEmpty || draft.disableUDP
        }
    }

    private func applicationSection(blocked: Bool) -> some View {
        let keyPath: WritableKeyPath<Profile, [ExcludedApplication]> = blocked ? \.blockedApplications : \.excludedApplications
        return Section(blocked ? "Blocked Apps" : "Excluded Apps") {
            Text(blocked
                 ? "These apps cannot use the network while this profile is connected. Access returns after disconnecting."
                 : "These apps use your regular internet connection while this profile is connected. Other apps follow the VPN routes.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(draft[keyPath: keyPath]) { app in
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                        .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                        Text(app.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button {
                        draft[keyPath: keyPath].removeAll { $0.id == app.id }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(app.name) from \(blocked ? "blocked apps" : "exclusions")")
                }
            }
            Button("Add Apps…", systemImage: "plus") { chooseApplications(blocked: blocked) }
                .accessibilityLabel(blocked ? "Add blocked apps" : "Add excluded apps")
            Text(blocked
                 ? "Adding an app here removes its exclusion. Apps may need to reconnect after the VPN disconnects."
                 : "Reopen excluded apps after connecting. System DNS lookups still use the VPN’s DNS settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseApplications(blocked: Bool) {
        let keyPath: WritableKeyPath<Profile, [ExcludedApplication]> = blocked ? \.blockedApplications : \.excludedApplications
        let other: WritableKeyPath<Profile, [ExcludedApplication]> = blocked ? \.excludedApplications : \.blockedApplications
        let panel = NSOpenPanel()
        panel.title = blocked ? "Block Apps with This Profile" : "Exclude Apps from This Profile"
        panel.prompt = "Add Apps"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.begin { response in
            guard response == .OK else { return }
            do {
                var updated = draft[keyPath: keyPath]
                for selected in panel.urls {
                    let url = selected.resolvingSymlinksInPath().standardizedFileURL
                    guard let bundle = Bundle(url: url), bundle.executableURL != nil else { throw ViaError.invalidApplication }
                    let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                        ?? url.deletingPathExtension().lastPathComponent
                    let app = try ExcludedApplication(path: url.path, name: name)
                    if !updated.contains(where: { $0.id == app.id }) { updated.append(app) }
                }
                guard updated.count <= 128 else { throw ViaError.invalidApplication }
                draft[keyPath: keyPath] = updated
                draft[keyPath: other].removeAll { app in updated.contains { $0.id == app.id } }
                issue = nil
            } catch { issue = error.localizedDescription }
        }
    }
}

struct PasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    let profile: Profile
    let connect: (String, Bool) -> Void
    @State private var password = ""
    @State private var remember = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Sign in to \(profile.name)", systemImage: "lock")
                .font(.title2.weight(.semibold))
                .lineLimit(2)
            Text(profile.username).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            SecureField("VPN password", text: $password).focused($focused)
            Toggle("Save password in Keychain", isOn: $remember)
            if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    do {
                        try GatewayCredentials.validatePassword(password)
                        connect(password, remember)
                        password = ""
                        dismiss()
                    } catch { issue = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty)
            }
        }
        .padding(23)
        .frame(width: 395)
        .onAppear { focused = true }
    }
}

struct SetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ViaModel

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text("VPN Setup").font(.title2.weight(.semibold))
            setupRow("OpenConnect", complete: true) {
                Text("Version \(OpenConnectSession.version) is included with Via.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            setupRow("Tunnel Service", complete: model.setup == .ready) {
                switch model.setup {
                case .needsSigning:
                    Text("Build Via and its tunnel service with the same Apple Development team in Xcode.")
                        .font(.callout).foregroundStyle(.secondary)
                case .disabled:
                    Text("Enable Via’s background service to create VPN tunnels.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Enable Tunnel Service") { model.enableService() }
                case .approval:
                    Text("Allow Via in System Settings under Login Items & Extensions.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Open System Settings") { model.openApproval() }
                case .ready:
                    Text("Via can create VPN tunnels.").font(.callout).foregroundStyle(.secondary)
                    Button("Restart Tunnel Service") { model.restartService() }
                        .disabled(!model.canEdit)
                        .help("Reload the background service after updating Via. Disconnect first.")
                }
            }
            if model.profiles.contains(where: { $0.hasAppRules }) {
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    Text("App Rules").font(.headline)
                    Text("App rules require Via’s network extension. Excluded apps use its proxy; blocked apps use its network filter. Allow the requested configuration on first use.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Open System Settings") { model.openApproval() }
                }
            }
            if let issue = model.issue { Text(issue).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Check Again") { model.refreshSetup() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(23)
        .frame(width: 485)
        .onAppear { model.refreshSetup() }
    }

    private func setupRow<Content: View>(_ title: String, complete: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: complete ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 16))
                .foregroundStyle(complete ? Palette().accent : .secondary)
                .accessibilityLabel(complete ? "Complete" : "Required")
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.headline)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ActivitySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ViaModel

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Connection Activity").font(.title2.weight(.semibold))
            if model.activity.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "waveform.path",
                                       description: Text("Connection events will appear here."))
                    .frame(height: 185)
            } else {
                List(model.activity) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: event.issue ? "exclamationmark.circle" : "circle.fill")
                            .font(.system(size: event.issue ? 12 : 6))
                            .foregroundStyle(event.issue ? Color.orange : .secondary)
                            .frame(width: 15)
                        Text(event.title).textSelection(.enabled)
                        Spacer(minLength: 10)
                        Text(event.time, style: .time).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.callout)
                    .padding(.vertical, 4)
                }
                .frame(height: 230)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(23)
        .frame(width: 520)
    }
}
