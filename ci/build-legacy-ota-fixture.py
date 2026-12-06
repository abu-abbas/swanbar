"""Change only fixture trust, launch trigger and the admin prompt in legacy CI sources."""
from pathlib import Path
import shutil
import sys

root = Path(sys.argv[1])
pin = sys.argv[2]


def replace_once(file, original, replacement):
    path = root / "SwanBar" / file
    source = path.read_text()
    if source.count(original) != 1:
        raise RuntimeError(f"Legacy fixture patch did not match uniquely in {file}")
    path.write_text(source.replace(original, replacement, 1))


trust = root / "SwanBar/OTAReleaseTrust.swift"
key = next(line for line in trust.read_text().splitlines() if "private static let productionKeyBase64 =" in line)
replace_once(trust.name, key, f'    private static let productionKeyBase64 = "{pin}"')
shutil.copyfile("ci/LegacyOTAProbe.swift", root / "SwanBar/LegacyOTAProbe.swift")
replace_once("SwanBarApp.swift", "        CommandLineMode.runIfRequested()",
             "        CommandLineMode.runIfRequested()\n        LegacyOTAProbe.start()")
source = '        let result = try ProcessRunner.run("/usr/bin/osascript", ["-e", script], timeout: 900)'
guard = '\n        guard result.exitCode == 0 else {'
replace_once("EngineSetup.swift", source + guard,
             '        let result = try ProcessRunner.run("/usr/bin/sudo", ["-n", PrivilegedPaths.helperExecutable, "--ota-install", request.path], timeout: 900)' + guard)
