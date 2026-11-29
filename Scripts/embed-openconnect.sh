#!/bin/bash
set -euo pipefail

bundle="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
runtime="$VIA_OPENCONNECT_RUNTIME"
frameworks="$bundle/Frameworks"
notices="$bundle/Resources/OpenConnect Licenses"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"

if [[ "$CONFIGURATION" == Preview ]]; then
    if [[ "$identity" != "-" ]]; then
        echo "error: Via Preview uses ad hoc signing. Choose the Via scheme for an Apple-signed build." >&2
        exit 1
    fi
elif [[ "$identity" == "-" ]]; then
    echo "error: Select an Apple Development team for Via and ViaTunnel, or run the Via Preview scheme for UI testing." >&2
    exit 1
fi

team_id() {
    /usr/bin/codesign -dv --verbose=4 "$1" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p'
}

tunnel_team="$(team_id "$BUILT_PRODUCTS_DIR/ViaTunnel")"
mkdir -p "$frameworks" "$notices"
for library in "$runtime/lib/"*.dylib; do
    if [ -L "$library" ]; then continue; fi
    destination="$frameworks/${library##*/}"
    /bin/cp "$library" "$destination"
    /usr/bin/codesign --force --sign "$identity" "$destination"
    if [[ "$CONFIGURATION" != Preview ]]; then
        library_team="$(team_id "$destination")"
        if [[ ! "$library_team" =~ ^[A-Z0-9]{10}$ || "$tunnel_team" != "$library_team" ]]; then
            echo "error: Via, ViaTunnel, and the bundled libraries must use the same Apple Development team." >&2
            exit 1
        fi
    fi
done
/bin/cp "$runtime/licenses/"* "$notices/"
/usr/bin/python3 - "$bundle/Info.plist" "$runtime/minimum-macos" <<'PY'
import plistlib
from pathlib import Path
import sys

info = Path(sys.argv[1])
minimum = Path(sys.argv[2]).read_text()
with info.open("rb") as handle:
    contents = plistlib.load(handle)
if tuple(map(int, minimum.split("."))) > tuple(map(int, contents["LSMinimumSystemVersion"].split("."))):
    contents["LSMinimumSystemVersion"] = minimum
    with info.open("wb") as handle:
        plistlib.dump(contents, handle, fmt=plistlib.FMT_BINARY)
PY
