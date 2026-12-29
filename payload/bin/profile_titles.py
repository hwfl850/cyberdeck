"""Turn off every Terminal title component on the Cyberpunk profile so the bar reads just "CYBERDECK".

Terminal only reads profiles at launch, so the launcher runs this before starting Terminal.
"""

from __future__ import annotations

import plistlib
import subprocess
import tempfile
from pathlib import Path

KEYS = (
    "ShowWindowSettingsNameInTitle", "ShowActiveProcessInTitle", "ShowActiveProcessArgumentsInTitle",
    "ShowRepresentedURLInTitle", "ShowRepresentedURLPathInTitle", "ShowComponentsWhenTabHasCustomTitle",
    "ShowTTYNameInTitle", "ShowDimensionsInTitle", "ShowShellCommandInTitle", "ShowCommandKeyInTitle",
)


def main() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "terminal.plist"
        subprocess.run(["defaults", "export", "com.apple.Terminal", str(path)], check=True)
        prefs = plistlib.loads(path.read_bytes())
        profile = prefs.get("Window Settings", {}).get("Cyberpunk")
        if profile is None or all(profile.get(k) is False for k in KEYS):
            return
        profile.update({k: False for k in KEYS})
        path.write_bytes(plistlib.dumps(prefs, fmt=plistlib.FMT_BINARY))
        subprocess.run(["defaults", "import", "com.apple.Terminal", str(path)], check=True)


if __name__ == "__main__":
    main()
