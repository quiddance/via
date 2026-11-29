#!/usr/bin/env python3
"""Stage the build host's OpenConnect SDK and its relocatable runtime."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

architecture = sys.argv[2]
prefix = Path(os.environ.get("VIA_HOMEBREW_PREFIX") or
              ("/opt/homebrew" if architecture == "arm64" else "/usr/local"))
output = Path(sys.argv[1])
sdk = prefix / "opt/openconnect"
script = prefix / "etc/vpnc/vpnc-script"

def run(*args):
    return subprocess.check_output(args, text=True).strip()

def install(path, contents):
    if not path.exists() or path.read_bytes() != contents:
        path.write_bytes(contents)

if not (sdk / "include/openconnect.h").is_file() or not script.is_file():
    sys.exit(f"error: Install OpenConnect on the build Mac with {prefix}/bin/brew install openconnect.")

# Use the reviewed upstream script, independent of custom scripts on the build Mac.
script_data = script.read_bytes()
if hashlib.sha256(script_data).hexdigest() != "f0c4d936a382f07711263242699b5e2d85d1ace37136bb78785d352997c17742":
    sys.exit("error: This build requires the vpnc-script shipped with OpenConnect 9.21.")
script_data = script_data.replace(b"HOOKS_DIR=/etc/vpnc\n", b"HOOKS_DIR=/var/empty\n")
library = (sdk / "lib/libopenconnect.dylib").resolve()
if library.name != "libopenconnect.5.dylib":
    sys.exit(f"error: Unsupported OpenConnect library ABI: {library.name}")

def install_name(path):
    return run("/usr/bin/otool", "-arch", architecture, "-D", str(path)).splitlines()[-1].strip()

def visit(path):
    path = path.resolve(strict=True)
    name = path.name
    if name in libraries:
        if libraries[name][0] != path:
            sys.exit(f"error: Conflicting dynamic libraries named {name}.")
        return
    source_id = install_name(path)
    targets = {}
    libraries[name] = (path, source_id, targets)
    for line in run("/usr/bin/otool", "-arch", architecture, "-L", str(path)).splitlines()[1:]:
        load = line.strip().split(" (", 1)[0]
        if load == source_id or load.startswith(("/usr/lib/", "/System/Library/")):
            continue
        if not load.startswith(str(prefix) + "/"):
            sys.exit(f"error: Unsupported dynamic dependency {load} in {path}.")
        dependency = Path(load).resolve(strict=True)
        targets[load] = f"@loader_path/{dependency.name}"
        visit(dependency)

libraries = {}
visit(library)
for directory in ["include", "lib", "licenses"]:
    (output / directory).mkdir(parents=True, exist_ok=True)

install(output / "include/openconnect.h", (sdk / "include/openconnect.h").read_bytes())
script_literal = ",\n".join(",".join(str(byte) for byte in script_data[i:i + 24]) for i in range(0, len(script_data), 24))
install(output / "include/via_vpnc_script.inc", script_literal.encode())
manifest = {}
minimums = []
for name, (path, source_id, targets) in sorted(libraries.items()):
    minimum = re.search(r"\bminos\s+(\S+)", run("/usr/bin/vtool", "-arch", architecture, "-show-build", str(path)))
    if not minimum:
        sys.exit(f"error: Can’t establish the deployment target of {path}.")
    minimums.append(minimum[1])
    manifest[name] = [hashlib.sha256(path.read_bytes()).hexdigest(), targets]

stamp = output / "manifest.json"
manifest_bytes = json.dumps(manifest, sort_keys=True).encode()
if not stamp.exists() or stamp.read_bytes() != manifest_bytes or any(not (output / "lib" / name).is_file() for name in libraries):
    for staged in (output / "lib").glob("*.dylib"):
        staged.unlink()
    for name, (path, source_id, targets) in sorted(libraries.items()):
        staged = output / "lib" / name
        if len(run("/usr/bin/lipo", "-archs", str(path)).split()) > 1:
            run("/usr/bin/lipo", "-thin", architecture, str(path), "-output", str(staged))
        else:
            shutil.copyfile(path, staged)
        flags = [item for old, new in targets.items() for item in ("-change", old, new)]
        run("/usr/bin/install_name_tool", "-id", f"@rpath/{name}", *flags, str(staged))
        run("/usr/bin/codesign", "--force", "--sign", "-", str(staged))
    (output / "lib/libopenconnect.dylib").symlink_to(library.name)
    install(stamp, manifest_bytes)

install(output / "minimum-macos", max(minimums, key=lambda value: tuple(map(int, value.split(".")))).encode())
for path, _, _ in libraries.values():
    package = path.parent.parent
    for notice in package.iterdir():
        if notice.is_file() and notice.name.startswith(("COPYING", "LICENSE", "NOTICE", "Copyright")):
            install(output / "licenses" / f"{package.parent.name}-{notice.name}", notice.read_bytes())
install(output / "licenses/vpnc-script", script.read_bytes())
