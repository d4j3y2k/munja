"""Check a packaged Munja.app without launching it.

    python3 scripts/validate-package.py /path/to/Munja.app 0.1.0

Fails on: an unexpected file in the bundle, the wrong identity or version, a
broken signature, a binary that isn't arm64 only, a path of the build machine
left in a binary, or any of the dev build's control code (-DMUNJA_CONTROL).
The app itself is never started: only its `munja` command is asked its version.
"""
import os
import pathlib
import plistlib
import subprocess
import sys

app = pathlib.Path(sys.argv[1]).resolve()
version = sys.argv[2]

expected = {
    "Contents/Info.plist",
    "Contents/MacOS/Munja",
    "Contents/Helpers/munja",
    "Contents/_CodeSignature/CodeResources",
    "Contents/CodeResources",  # Apple's stapled notarization ticket, when present.
}
for path in app.rglob("*"):
    relative = path.relative_to(app).as_posix()
    if path.is_symlink() or (path.is_file() and relative not in expected):
        raise SystemExit(f"Unexpected package file: {relative}")
for relative in sorted(expected - {"Contents/CodeResources"}):
    if not (app / relative).is_file():
        raise SystemExit(f"Missing package file: {relative}")

with (app / "Contents/Info.plist").open("rb") as file:
    info = plistlib.load(file)
if info["CFBundleIdentifier"] != "com.davidkim.munja" or info["CFBundleExecutable"] != "Munja":
    raise SystemExit("Unexpected application identity")
if info["CFBundleShortVersionString"] != version or info["CFBundleVersion"] != version:
    raise SystemExit(f"Info.plist says {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}), not {version}")

binaries = [app / "Contents/MacOS/Munja", app / "Contents/Helpers/munja"]


def run(*command):
    done = subprocess.run(command, capture_output=True, text=True)
    if done.returncode != 0:
        raise SystemExit(f"{' '.join(map(str, command))} failed:\n{done.stdout}{done.stderr}")
    return done.stdout.strip()


run("codesign", "--verify", "--strict", "--deep", app)
run("codesign", "--verify", "--strict", binaries[1])
for binary in binaries:
    if run("/usr/bin/lipo", "-archs", binary) != "arm64":
        raise SystemExit(f"{binary.name} must contain exactly arm64")

said = run(binaries[1], "version")
if said != f"munja {version}":
    raise SystemExit(f"The munja command says {said!r}, not 'munja {version}'")

# Paths of the machine that built it: the home folder, this checkout, the build
# folder (package.sh passes it), and any user's folder at all.
local = [pathlib.Path.home(), pathlib.Path(__file__).resolve().parent.parent]
if os.environ.get("MUNJA_BUILD_ROOT"):
    local.append(pathlib.Path(os.environ["MUNJA_BUILD_ROOT"]).resolve())
private = {"/Users/", "/home/runner/"}
for path in local:
    private.add(str(path))
    private.add(str(path).removeprefix("/private"))  # /private/tmp is also /tmp
for binary in binaries:
    data = binary.read_bytes()
    for path in sorted(private):
        if len(path) > 4 and path.encode() in data:
            raise SystemExit(f"{binary.name} retains a local path ({path}); refusing to package")

# The dev build's control socket and test hooks: each of these strings is in a
# binary built with -DMUNJA_CONTROL and in no other.
app_binary = binaries[0].read_bytes()
for needle in (b"control.sock", b"ControlServer", b"submitprobe", b"testSocketPath"):
    if needle in app_binary:
        raise SystemExit(f"The app was built with MUNJA_CONTROL ({needle.decode()} is in it); refusing to package")

print(f"{app.name} {version}: files, identity, signature, arm64, no local paths, no control code.")
