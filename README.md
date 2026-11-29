# Via

Via is a native SwiftUI VPN client for macOS. Save gateway profiles, connect from the main window or menu bar, and follow connection activity.

## Run

1. On the build Mac, install the OpenConnect 9.21 development files with `brew install openconnect`.
2. Open `Via.xcodeproj` in Xcode and build the **Via** scheme. Select the same Apple Development team for **Via**, **ViaTunnel**, and **ViaExclusions**. Enable the Network Extensions capability for the app and extension IDs, and System Extension installation for the app ID. Xcode needs matching provisioning profiles; Developer ID distribution also needs signing and notarization.
3. Put the built `Via.app` in Applications and launch that copy. In **VPN Setup**, enable the tunnel service and allow Via in **System Settings → General → Login Items & Extensions** if prompted.
4. Add a VPN profile with the HTTPS address and sign-in method supplied by your administrator. **Advanced** contains the protocol, login group, and HTTPS-only transport setting. For username-and-password profiles, enter the password in the editor to save it in Keychain, or leave it blank and enter it when connecting.
5. In the profile’s **Excluded Apps** section, choose **Add Apps…** to select apps that should use the regular internet connection. Each profile has its own list. On the first connection with exclusions, approve Via’s network extension in **System Settings → General → Login Items & Extensions** and allow its proxy configuration. Connect again after approving if prompted.
6. Use **Blocked Apps → Add Apps…** to deny selected apps network access while that profile is active. Allow the **Via Blocked Apps** network filter when macOS asks. Adding an app to either list removes it from the other; blocking wins if an imported profile contains both. Disconnecting restores access, and apps can retry their closed connections.

After updating an existing installation, disconnect and choose **VPN Setup → Restart Tunnel Service** to reload the helper and its new XPC service registration.

The built app bundles libopenconnect, its dynamic dependencies, and the network configuration script. Users only need the app and macOS approval for its tunnel service. Builds use the build Mac’s architecture and the packaged libraries’ macOS minimum. The source code targets macOS 14 and newer.

For UI testing without an Apple Development team, run the **Via Preview** scheme. It builds `ViaPreview.app` with its own bundle identifier and profile storage. The preview uses ad hoc signatures and a library-validation exception for the unprivileged app. The **Via** scheme uses the same signing team for the app, bundled libraries, and privileged helper.

With [XcodeGen](https://github.com/yonaskolb/XcodeGen) installed, run `xcodegen generate` after changing project settings or adding source files. The generated Xcode project can be opened directly.

Development signing uses the `app-proxy-provider` and `content-filter-provider` entitlements. For Developer ID distribution, set `VIA_NETWORK_EXTENSION_ENTITLEMENT=app-proxy-provider-systemextension` and `VIA_CONTENT_FILTER_ENTITLEMENT=content-filter-provider-systemextension`, with matching Developer ID provisioning profiles for both the app and extension.

Both targets declare the team-prefixed `com.quiddance.via` app group, which prefixes the extension’s required Mach service name. Before installing a signed build, run `python3 Scripts/check-bundle.py /path/to/Via.app` to check the extension metadata, entitlements, and helper registration.

Increment the shared `CURRENT_PROJECT_VERSION` when updating the extension. macOS can retain the running extension when its bundle version is unchanged.

## Architecture

Via calls libopenconnect directly during sign-in as the signed-in user. It verifies the gateway against macOS trust settings and sends the resulting in-memory session over XPC to a launchd service. The service accepts the active console user and verifies the app’s signing team. It pins the tunnel to the certificate and endpoint that completed authentication. The signed helper uses libopenconnect and an embedded copy of vpnc-script to manage the system tunnel, routes, and DNS. Disconnect uses the library’s cancellation mechanism to restore network settings.

Profiles are stored in user defaults. Saved passwords stay in the user’s Keychain. Via keeps a short, in-memory activity history. Browser sign-in depends on the gateway and protocol’s support for an external browser. Via supports one active tunnel per Mac.

An active VPN stays connected when you quit Via. Reopening the app restores the active profile, status, and session timer from the tunnel service. Use **Disconnect** to end the VPN session. Via also disconnects when the active macOS user changes.

App exclusions use a transparent-proxy system extension. The tunnel service supplies the active profile’s policy over a separate, signature-checked XPC connection and waits for acknowledgement before starting OpenConnect. If the extension disappears, the service stops a tunnel that needs exclusions. The policy stays active when the app quits and is cleared after the tunnel restores the routes.

Blocked apps use a socket content filter in the same system extension. The service waits for both providers when a profile needs both rules. The filter identifies apps and bundled helpers using their audit tokens, drops new blocked flows, and updates tracked open socket flows when a profile activates. It remains enabled between sessions to track connections, while allowing traffic when no VPN profile is active. It does not inspect or store payloads. Disabling a required provider stops the VPN. Rules apply to the signed-in tunnel owner; services outside the selected app bundle have their own identities.

The extension matches the tunnel owner’s app executable and helpers inside the selected `.app` bundle, using the OS-provided process audit token. It forwards their new TCP and UDP connections over a physical Ethernet, Wi-Fi, or cellular interface, including IPv4 and IPv6, without decrypting TLS. Other traffic follows the existing VPN routes. Reopen excluded apps after connecting so existing connections are replaced. Moving an app requires removing and adding its exclusion again. Shared system services outside the app bundle, including system DNS, continue to follow system routing and DNS settings. An excluded app cannot use the VPN to access private resources. If its physical interface disappears, its connections close rather than falling back to the VPN; apps must reconnect after a network change. This is not a system-wide VPN kill switch.

Upstream sources are available from [OpenConnect](https://www.infradead.org/openconnect/download.html) and the [vpnc-scripts project](https://gitlab.com/openconnect/vpnc-scripts). The app bundles the dependency notices provided by the build packages.

## Verify

```sh
swift test
VIA_TEST_KEYCHAIN=1 swift test
xcodebuild -project Via.xcodeproj -scheme 'Via Preview' -configuration Preview -destination 'platform=macOS' build
```

The opt-in Keychain test exercises save, read, replacement, isolation, and deletion using a disposable item in an unlocked login Keychain. For end-to-end verification, sign in to your VPN gateway, confirm traffic and DNS over the tunnel, disconnect, and confirm the prior routes and DNS are restored. Repeat with the saved password and browser sign-in if your gateway supports them.

For exclusions, use two profiles with different lists. Reopen an excluded browser after connecting and compare its public IP with a non-excluded app; verify TCP, UDP/QUIC, IPv4, and IPv6 where available. Check bundled browser helpers, quitting/reopening Via, disconnecting, switching profiles, switching physical networks, and disabling the extension during a connection. Confirm that ordinary profiles still connect without activating the extension. The Preview scheme compiles the extension but cannot activate it with its ad hoc signature.

For blocking, run `Scripts/block-probe.cjs` with a Node executable inside a disposable `.app` selected in Blocked Apps. It tests persistent TCP and UDP connections against public Cloudflare and Google STUN endpoints for up to 15 minutes. Verify replies before connecting, no replies while connected (including from a second probe started after connection), and recovery after disconnecting. Also check an unlisted process and an excluded app during the blocked session.
