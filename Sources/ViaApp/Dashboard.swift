import AppKit
import SwiftUI
import ViaCore

struct Dashboard: View {
    @ObservedObject var model: ViaModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var deleting: Profile?
    private let palette = Palette()
    private var profile: Profile? { model.active ?? model.selected }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 238)
            Rectangle().fill(palette.line).frame(width: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    hero
                    details
                    if let issue = model.issue { issueBanner(issue) }
                }
                .frame(maxWidth: 800)
                .padding(.horizontal, 35)
                .padding(.top, 29)
                .padding(.bottom, 27)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(palette.paper)
        }
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(palette.ink)
        .tint(palette.controlTint)
        .preferredColorScheme(.dark)
        .onChange(of: model.phase) { _, phase in
            AccessibilityNotification.Announcement(phase.rawValue).post()
        }
        .sheet(item: $model.editing) { draft in
            ProfileEditor(draft: draft, isNew: !model.profiles.contains { $0.id == draft.id }) { profile, password in
                try model.save(profile, password: password)
            }
        }
        .sheet(item: $model.signingIn) { profile in
            PasswordSheet(profile: profile) { password, remember in
                model.begin(profile, password: password, remember: remember)
            }
        }
        .sheet(isPresented: $model.showSetup) { SetupSheet(model: model) }
        .sheet(isPresented: $model.showActivity) { ActivitySheet(model: model) }
        .confirmationDialog("Delete this VPN profile?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { profile in
            Button("Delete \(profile.name)", role: .destructive) { model.delete(profile) }
        } message: { _ in
            Text("This also removes its saved password from Keychain.")
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.phase)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarMasthead
                .padding(.top, 42)
                .padding(.bottom, 25)

            HStack {
                Text("VPN Profiles").font(.system(size: 12, weight: .semibold)).foregroundStyle(palette.muted)
                Spacer()
                Button { model.editing = Profile() } label: {
                    Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).frame(width: 25, height: 24)
                }
                .buttonStyle(.borderless)
                .help("New Profile")
                .accessibilityLabel("New Profile")
                .disabled(!model.canEdit)
            }
            .padding(.horizontal, 19)
            .padding(.bottom, 8)

            if model.profiles.isEmpty {
                Text("Your saved profiles will appear here.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 19)
                    .padding(.top, 7)
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(model.profiles) { profile in profileRow(profile) }
                }
                .padding(.horizontal, 10)
            }
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 10) {
                Divider().overlay(palette.line)
                Button { model.showSetup = true } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "gearshape").frame(width: 17)
                        Text("VPN Setup")
                        Spacer()
                        Circle().fill(model.setup == .ready ? palette.accent : palette.warning).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.muted)
                .accessibilityHint(model.setup == .ready ? "Ready" : "Setup required")
            }
            .padding(19)
        }
        .background(palette.rail)
    }

    @ViewBuilder
    private var sidebarMasthead: some View {
        let content = HStack(spacing: 10) {
            Image("BrandMark")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text("Via")
                .font(.system(size: 29, weight: .semibold, design: .rounded))
                .tracking(-1.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 19)
        .padding(.vertical, 5)
        .contentShape(Rectangle())

        if #available(macOS 15, *) {
            content.gesture(WindowDragGesture())
        } else {
            content
        }
    }

    private func profileRow(_ profile: Profile) -> some View {
        let selected = model.selectedID == profile.id
        return Button { model.selectedID = profile.id } label: {
            HStack(spacing: 9) {
                Image(systemName: "network")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.accent)
                    .frame(width: 29, height: 29)
                    .background(palette.surface.opacity(0.74), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(profile.host).font(.system(size: 11)).foregroundStyle(palette.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
                if model.active?.id == profile.id && model.phase == .connected {
                    Circle().fill(palette.accent).frame(width: 7, height: 7).accessibilityHidden(true)
                }
            }
            .padding(8)
            .background(selected ? palette.selected : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.phase != .idle)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { if model.canEdit { profileActions(profile) } }
    }

    private var header: some View {
        HStack(alignment: .center) {
            Text("Connection")
                .font(.system(size: 32, weight: .semibold))
                .tracking(-1.15)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { model.showActivity = true } label: {
                Label("Activity", systemImage: "waveform.path")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 11)
                    .frame(height: 30)
            }
            .buttonStyle(.plain)
            .foregroundStyle(palette.muted)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line))
            if let profile {
                Menu {
                    profileActions(profile)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Profile options")
                .disabled(!model.canEdit)
            }
        }
    }

    private var hero: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 19).fill(palette.surface)
            RouteArtwork(palette: palette, connected: model.phase == .connected)
                .frame(width: 270, height: 240)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 17)
                .clipped()
            VStack(alignment: .leading, spacing: 13) {
                status
                VStack(alignment: .leading, spacing: 5) {
                    Text(profile?.name ?? "Add a VPN profile")
                        .font(.system(size: 33, weight: .semibold))
                        .tracking(-1.1)
                        .lineLimit(2)
                    Text(profile?.host ?? "Start with the server address from your VPN administrator.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.muted)
                        .lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                mainAction.padding(.top, 7)
            }
            .frame(maxWidth: 345, alignment: .leading)
            .padding(25)
        }
        .frame(minHeight: 214)
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(palette.line).allowsHitTesting(false))
    }

    private var status: some View {
        HStack(spacing: 6) {
            if model.phase.transitioning {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
                Circle()
                    .fill(model.phase == .connected ? palette.accent : palette.muted)
                    .frame(width: 6, height: 6)
            }
            Text(model.phase.rawValue)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(model.phase == .connected ? palette.accent : palette.muted)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(model.phase == .connected ? palette.selected : palette.rail, in: Capsule())
    }

    private var mainAction: some View {
        Button {
            if model.phase == .unavailable { model.refreshSetup() }
            else if model.phase.canDisconnect { model.disconnect() }
            else if let profile { model.connect(profile) }
            else { model.editing = Profile() }
        } label: {
            switch model.phase {
            case .checking:
                Text("Checking…")
            case .unavailable:
                Label("Check Again", systemImage: "arrow.clockwise")
            case .idle:
                Label(profile == nil ? "New Profile" : "Connect", systemImage: profile == nil ? "plus" : "power")
            case .preparing, .signingIn, .connecting:
                Label("Cancel", systemImage: "xmark")
            case .connected, .reconnecting:
                Label("Disconnect", systemImage: "power")
            case .stopping:
                Text("Disconnecting…")
            }
        }
        .buttonStyle(PrimaryStyle(palette: palette))
        .disabled(model.phase == .checking || model.phase == .stopping)
    }

    @ViewBuilder
    private var details: some View {
        if let profile {
            VStack(alignment: .leading, spacing: 10) {
                Text("Details").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    detailRow("Protocol", icon: "point.3.connected.trianglepath.dotted", value: profile.vpnProtocol.title)
                    Divider().overlay(palette.line).padding(.leading, 43)
                    detailRow("Sign-in", icon: "person.badge.key", value: profile.login.title)
                    Divider().overlay(palette.line).padding(.leading, 43)
                    if let since = model.since {
                        HStack {
                            Label("Session", systemImage: "clock").foregroundStyle(palette.muted)
                            Spacer()
                            Text(since, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                        }
                        .padding(.horizontal, 13).frame(height: 36)
                    } else {
                        detailRow("Account", icon: "person.crop.circle", value: profile.username.isEmpty ? "—" : profile.username)
                    }
                    if !profile.excludedApplications.isEmpty {
                        Divider().overlay(palette.line).padding(.leading, 43)
                        detailRow("Excluded Apps", icon: "app.dashed", value: profile.excludedApplications.map(\.name).joined(separator: ", "))
                    }
                    if !profile.blockedApplications.isEmpty {
                        Divider().overlay(palette.line).padding(.leading, 43)
                        detailRow("Blocked Apps", icon: "hand.raised", value: profile.blockedApplications.map(\.name).joined(separator: ", "))
                    }
                }
                .font(.system(size: 12))
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line).allowsHitTesting(false))
            }
        } else if model.setup != .ready {
            Button { model.showSetup = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "gearshape.2")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(palette.accent)
                        .frame(width: 35)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Enable the tunnel service").font(.system(size: 14, weight: .semibold))
                        Text("Allow Via to create VPN tunnels in System Settings.")
                            .font(.system(size: 12)).foregroundStyle(palette.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(palette.muted)
                }
                .padding(13)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.line))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func detailRow(_ label: String, icon: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(palette.muted).frame(width: 19)
            Text(label).foregroundStyle(palette.muted)
            Spacer()
            Text(value).lineLimit(1).textSelection(.enabled)
        }
        .padding(.horizontal, 13)
        .frame(height: 36)
        .accessibilityElement(children: .combine)
    }

    private func issueBanner(_ issue: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
            Text(issue).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { model.issue = nil } label: { Image(systemName: "xmark").padding(3) }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss message")
        }
        .font(.system(size: 12))
        .foregroundStyle(palette.warning)
        .padding(12)
        .background(palette.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func profileActions(_ profile: Profile) -> some View {
        Button("Edit Profile…") { model.editing = profile }
        if profile.login == .password {
            Button("Connect with a Different Password…") { model.connect(profile, prompt: true) }
            Button("Forget Saved Password") { model.forget(profile) }
        }
        Divider()
        Button("Delete Profile…", role: .destructive) { deleting = profile }
    }
}
