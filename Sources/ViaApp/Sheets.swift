import AppKit
import SwiftUI
import ViaCore

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var serverFocused: Bool
    @State var draft: Profile
    let isNew: Bool
    let save: (Profile) throws -> Void
    @State private var advanced = false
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
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            if let issue { Text(issue).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Profile" : "Save") {
                    do {
                        try save(draft)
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
        .padding(23)
        .frame(width: 465)
        .onAppear {
            serverFocused = isNew
            advanced = draft.vpnProtocol != .ssl || !draft.group.isEmpty || draft.disableUDP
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
                        _ = try OpenConnect.passwordInput(password)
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
    @State private var copied = false
    private let install = "sudo /opt/local/bin/port install openconnect"

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text("VPN Setup").font(.title2.weight(.semibold))
            setupRow("OpenConnect", complete: model.setup != .missingEngine) {
                if model.setup == .missingEngine {
                    Text("Install MacPorts, then run this command in Terminal.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Text(install).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button(copied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(install, forType: .string)
                            copied = true
                        }
                    }
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    Link("Download MacPorts", destination: URL(string: "https://www.macports.org/install.php")!)
                        .font(.callout)
                }
            }
            Divider()
            setupRow("Tunnel Service", complete: model.setup == .ready) {
                switch model.setup {
                case .missingEngine:
                    Text("OpenConnect must be installed first.").font(.callout).foregroundStyle(.secondary)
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
                .foregroundStyle(complete ? Color.green : .secondary)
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
