#!/usr/bin/env python3
"""Puts libmpv, ffmpeg, ffprobe, and every Homebrew library they use inside the app, so the
people who download it don't need Homebrew.

    scripts/bundle-libraries.py "Media Player.app" "Developer ID Application"

They're Homebrew's own builds for the oldest macOS the app supports, downloaded and
checked against its published checksums. The copies installed on this Mac are built for the macOS it's running, and
might not load on an older one.

Libraries go in Contents/Frameworks and the two tools in Contents/Helpers. Each one's
references to Homebrew's folders are rewritten to point inside the app, and it's signed again,
since rewriting breaks its signature. The app itself has to be signed after this.

Also writes Contents/Resources/Third-Party: a license for everything included, and where to
get its source, which the GPL asks of anyone passing on copies.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile

BREW = "/opt/homebrew"
STAGE = os.path.abspath("build/bottles")  # laid out like /opt/homebrew
DOWNLOADS = os.path.abspath("build/downloads")  # kept between releases
ROOTS = ["opt/mpv/lib/libmpv.2.dylib", "opt/ffmpeg/bin/ffmpeg", "opt/ffmpeg/bin/ffprobe"]
BOTTLES = {"26": "arm64_tahoe"}  # Homebrew's name for its builds for each macOS
RPATH = "@executable_path/../Frameworks"  # right for the app and for Contents/Helpers

bottle_tag = ""
packages = {}  # everything unpacked so far: name -> version and folder


def run(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def unpack(name):
    """Downloads Homebrew's build of one package, checks it, and unpacks it into STAGE.

    From Homebrew's public API rather than with `brew fetch`, which only knows about builds
    for the macOS it's running on.
    """
    if name in packages:
        return
    info = json.loads(run("curl", "-fsSL", "--retry", "3", f"https://formulae.brew.sh/api/formula/{name}.json"))
    files = info["bottle"]["stable"]["files"]
    build = files.get(bottle_tag) or files.get("all") or sys.exit(f"error: Homebrew has no {bottle_tag} build of {name}")
    archive = f"{DOWNLOADS}/{build['sha256']}.tar.gz"
    if not os.path.exists(archive):
        print(f"downloading {name} {info['versions']['stable']}", flush=True)
        # The header is what Homebrew itself sends: anyone may download, but not without one.
        run("curl", "-fsSL", "--retry", "3", "-H", "Authorization: Bearer QQ==", "-o", f"{archive}.part", build["url"])
        with open(f"{archive}.part", "rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != build["sha256"]:
                sys.exit(f"error: the download of {name} doesn't match Homebrew's checksum")
        os.rename(f"{archive}.part", archive)
    with tarfile.open(archive) as contents:
        contents.extractall(f"{STAGE}/Cellar", filter="tar")
    cellar = f"{STAGE}/Cellar/{name}/{os.listdir(f'{STAGE}/Cellar/{name}')[0]}"
    os.symlink(cellar, f"{STAGE}/opt/{name}")
    packages[name] = {"version": info["versions"]["stable"], "cellar": cellar}


def load_commands(path, kind, field):
    """The values of `field` in every load command of one kind."""
    found, inside = [], False
    for line in run("otool", "-l", path).splitlines():
        words = line.split()
        if words[:1] == ["cmd"]:
            inside = words[1] == kind
        elif inside and words[:1] == [field]:
            found.append(line.split(f"{field} ", 1)[1].split(" (offset")[0])
    return found


def references(path):
    lines = run("otool", "-L", path).splitlines()[1:]
    names = [line.strip().split(" (compatibility")[0] for line in lines]
    own = load_commands(path, "LC_ID_DYLIB", "name")
    return [name for name in names if name not in own and not name.startswith(("/usr/lib/", "/System/"))]


def resolve(name, source):
    """The unpacked file that `source` means by `name`, fetching its package if it's new."""
    folder = os.path.dirname(source)
    candidates = [name]
    if name.startswith("@rpath/"):
        candidates = [name.replace("@rpath", rpath, 1) for rpath in load_commands(source, "LC_RPATH", "path")]
    for candidate in candidates:
        # Downloaded builds say where they'll be installed with placeholders.
        path = candidate.replace("@@HOMEBREW_PREFIX@@", STAGE).replace("@@HOMEBREW_CELLAR@@", f"{STAGE}/Cellar")
        path = os.path.normpath(path.replace(BREW, STAGE).replace("@loader_path", folder))
        if path.startswith(f"{STAGE}/opt/"):
            unpack(path.removeprefix(f"{STAGE}/opt/").split("/")[0])
        if os.path.exists(path):
            return os.path.realpath(path)
    sys.exit(f"error: can't find {name}, needed by {source}")


def main(app, identity):
    frameworks, helpers = f"{app}/Contents/Frameworks", f"{app}/Contents/Helpers"
    executable = f"{app}/Contents/MacOS/{run('plutil', '-extract', 'CFBundleExecutable', 'raw', f'{app}/Contents/Info.plist').strip()}"
    minimum = run("plutil", "-extract", "LSMinimumSystemVersion", "raw", f"{app}/Contents/Info.plist").strip()

    tag = BOTTLES.get(minimum.split(".")[0])
    if not tag:
        sys.exit(f"error: add Homebrew's name for macOS {minimum} builds to BOTTLES")
    global bottle_tag
    bottle_tag = tag
    shutil.rmtree(STAGE, ignore_errors=True)
    for folder in (f"{STAGE}/Cellar", f"{STAGE}/opt", DOWNLOADS):
        os.makedirs(folder, exist_ok=True)
    unpack("mpv")
    unpack("ffmpeg")

    # Everything needed, by its real path, and the name each copy gets.
    names, uses, queue = {}, {}, [os.path.realpath(f"{STAGE}/{root}") for root in ROOTS]
    while queue:
        path = queue.pop()
        if path in names:
            continue
        name = os.path.basename(path)
        if name in names.values():
            sys.exit(f"error: two different libraries are called {name}")
        names[path] = name
        uses[path] = {ref: resolve(ref, path) for ref in references(path)}
        queue += uses[path].values()

    # Frameworks already has Sparkle in it, from Xcode.
    for folder in (frameworks, helpers):
        os.makedirs(folder, exist_ok=True)
    copies = []
    for path, name in names.items():
        is_tool = not load_commands(path, "LC_ID_DYLIB", "name")
        copy = f"{helpers if is_tool else frameworks}/{name}"
        shutil.copy(path, copy)
        os.chmod(copy, 0o755)
        newer = [v for v in load_commands(path, "LC_BUILD_VERSION", "minos") if tuple(map(int, v.split("."))) > tuple(map(int, minimum.split(".")))]
        if newer:
            sys.exit(f"error: {name} needs macOS {newer[0]}, but the app promises {minimum}")
        edits = []
        if not is_tool:
            edits += ["-id", f"@rpath/{name}"]
        for ref, target in uses[path].items():
            edits += ["-change", ref, f"@rpath/{names[target]}"]
        for rpath in dict.fromkeys(load_commands(path, "LC_RPATH", "path")):
            edits += ["-delete_rpath", rpath]
        if is_tool:
            edits += ["-add_rpath", RPATH]
        run("install_name_tool", *edits, copy)
        copies.append(copy)

    edits = []
    for ref in references(executable):
        if ref.startswith(BREW):
            edits += ["-change", ref, f"@rpath/{names[resolve(ref, executable)]}"]
    if RPATH not in load_commands(executable, "LC_RPATH", "path"):
        edits += ["-add_rpath", RPATH]
    if edits:
        run("install_name_tool", *edits, executable)

    leftovers = [f"{file} -> {ref}" for file in [*copies, executable] for ref in references(file) if not ref.startswith("@rpath/")]
    if leftovers:
        sys.exit("error: still pointing outside the app:\n" + "\n".join(leftovers))

    write_notices(f"{app}/Contents/Resources/Third-Party")
    for copy in copies:
        run("codesign", "--force", "--timestamp", "--options", "runtime", "--sign", identity, copy)
    size = sum(os.path.getsize(copy) for copy in copies) / 1e6
    print(f"included {len(copies)} files, {size:.0f} MB")


def write_notices(folder):
    shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(folder)
    lines = [
        "Media Player's own source code is under the MIT license:",
        "https://github.com/MasonKimball05/Custom-Mac-Media-Player",
        "",
        "This copy of the app also includes the software below, unmodified except for where",
        "each file looks for the others. Because some of it, including mpv and FFmpeg, is under",
        "the GNU General Public License, this copy as a whole is distributed under the GNU GPL,",
        "version 3. The full licenses are in this folder.",
        "",
        "The files came from Homebrew (https://brew.sh). Each entry links to the exact source",
        "it was built from; its build steps are at https://github.com/Homebrew/homebrew-core.",
        "",
    ]
    for name, package in sorted(packages.items()):
        cellar = package["cellar"]
        # The recipe it was built from comes with it, so the source matches this version.
        recipe = f"{cellar}/.brew/{name}.rb"
        with open(recipe) as file:
            text = file.read()
        head = text.split("bottle do")[0].split("head do")[0]
        source = next((line.split('"')[1] for line in head.splitlines() if line.strip().startswith("url ")), "")
        license_line = next((line.strip() for line in text.splitlines() if line.strip().startswith("license ")), "license: see its files")
        if not source:
            sys.exit(f"error: no source address for {name} in {recipe}")
        lines += [f"{name} {package['version']}", f"  {license_line}", f"  {source}", ""]
        shutil.copy(recipe, f"{folder}/{name} (build recipe).rb")
        for entry in sorted(os.listdir(cellar)):
            if entry.upper().startswith(("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE")) and os.path.isfile(f"{cellar}/{entry}"):
                shutil.copy(f"{cellar}/{entry}", f"{folder}/{name} - {entry}")
    with open(f"{folder}/README.txt", "w") as file:
        file.write("\n".join(lines))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
