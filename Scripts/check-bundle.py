#!/usr/bin/env python3
"""Check a signed Via bundle before installing it (no network changes)."""
import pathlib
import plistlib
import subprocess
import sys


def plist(path):
    with path.open("rb") as source:
        return plistlib.load(source)


def entitlements(path):
    result = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", str(path)],
        check=True, capture_output=True,
    )
    return plistlib.loads(result.stdout)


app = pathlib.Path(sys.argv[1]).resolve()
extension = app / "Contents/Library/SystemExtensions/com.quiddance.via.exclusions.systemextension"
info = plist(extension / "Contents/Info.plist")
assert info["CFBundleVersion"] == plist(app / "Contents/Info.plist")["CFBundleVersion"], "App and extension build versions must match"
app_rights, extension_rights = entitlements(app), entitlements(extension)
network_key = "com.apple.developer.networking.networkextension"
assert info["CFBundlePackageType"] == "SYSX", "Missing system-extension bundle marker"
assert info["NetworkExtension"]["NEProviderClasses"]["com.apple.networkextension.app-proxy"] == "ViaExclusions.ProxyProvider"
assert (extension / "Contents/MacOS" / info["CFBundleExecutable"]).is_file()
assert app_rights["com.apple.developer.system-extension.install"] is True
assert app_rights[network_key] == extension_rights[network_key]
assert set(extension_rights[network_key]) in [
    {"app-proxy-provider", "content-filter-provider"},
    {"app-proxy-provider-systemextension", "content-filter-provider-systemextension"},
]
assert info["NetworkExtension"]["NEProviderClasses"]["com.apple.networkextension.filter-data"] == "ViaExclusions.BlockProvider"
groups = extension_rights["com.apple.security.application-groups"]
assert any(info["NetworkExtension"]["NEMachServiceName"].startswith(group + ".") for group in groups)
assert set(groups).issubset(app_rights["com.apple.security.application-groups"])
services = plist(app / "Contents/Library/LaunchDaemons/com.quiddance.via.tunnel.plist")["MachServices"]
assert services["com.quiddance.via.tunnel"] and services["com.quiddance.via.tunnel.exclusions"]
assert (app / "Contents/MacOS/ViaTunnel").is_file()
print("Via bundle checks passed.")
