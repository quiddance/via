# Via

Via is a native SwiftUI VPN client for macOS 14 or later. Save gateway profiles, connect from the main window or menu bar, and follow connection activity without opening a terminal after setup.

## Run

1. Install [MacPorts](https://www.macports.org/install.php) for your macOS version, then run `sudo /opt/local/bin/port install openconnect`. The MacPorts package includes the network configuration script as a dependency.
2. Open `Via.xcodeproj` in Xcode and build the **Via** scheme. Use an Apple Development identity and the same team for the app and helper when testing service registration.
3. Put the built `Via.app` in Applications and launch that copy. In **VPN Setup**, enable the tunnel service and allow Via in **System Settings → General → Login Items & Extensions** if prompted.
4. Add a VPN profile with the HTTPS gateway address and sign-in method supplied by your administrator. The protocol, login group, and HTTPS-only transport are under **Advanced**. The first password connection offers to save the password in Keychain after successful authentication.

With [XcodeGen](https://github.com/yonaskolb/XcodeGen) installed, run `xcodegen generate` after changing project settings or adding source files. The generated Xcode project is checked in so Xcode can open the repo directly.

Browser sign-in depends on the gateway and the protocol’s OpenConnect support for an external browser. Server-managed routes and DNS are applied by the MacPorts network script. The app is designed for one active Via tunnel per Mac.

## Architecture

The app performs gateway authentication as the signed-in user. It uses stdin for passwords and sends the resulting in-memory session over XPC to a launchd service. The service accepts the active console user and checks the app’s signing team against the tunnel service’s signing team. It launches only a fixed, root-owned OpenConnect installation with a bounded argument set. Via checks the gateway certificate during login and passes its fingerprint to the tunnel process. The service sends the session cookie through stdin and terminates OpenConnect on disconnect so it can restore routes and DNS.

Profiles are stored in user defaults. Saved passwords are stored per profile in the login Keychain. Via retains a short, in-memory activity history with fixed diagnostic messages.

## Verify

```sh
swift test
VIA_TEST_KEYCHAIN=1 swift test
xcodebuild -project Via.xcodeproj -scheme Via -destination 'platform=macOS' build
```

The opt-in test exercises save, read, replacement, isolation, and deletion in an unlocked login Keychain using a disposable item. For end-to-end verification, use a gateway you administer. Check sign-in, confirm traffic and DNS over the tunnel, disconnect, and confirm the prior routes and DNS are restored. Repeat with the password saved and with browser sign-in if the gateway supports it.
