#!/usr/bin/env python3
"""Sign an app-only release archive and its GitHub-hosted Sparkle feed."""
import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import hashlib
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parents[2]
DIST = Path(os.environ.get("GLINK_DIST_DIR", ROOT / "dist"))
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def bundle_contents(bundle):
    """Compare patch output including file modes and link targets, not timestamps."""
    result = {}
    for path in sorted(bundle.rglob("*")):
        name = path.relative_to(bundle).as_posix()
        if path.is_symlink():
            if not path.resolve(strict=True).is_relative_to(bundle.resolve()):
                raise ValueError("Bundle contains a link outside the app")
            result[name] = ("link", os.readlink(path))
        elif path.is_file():
            result[name] = ("file", stat.S_IMODE(path.stat().st_mode), hashlib.sha256(path.read_bytes()).hexdigest())
        else:
            result[name] = ("directory", stat.S_IMODE(path.stat().st_mode))
    return result


def create_delta(previous, current, destination, tools):
    """Generate and round-trip a patch without changing either source app."""
    before = plistlib.loads((previous / "Contents/Info.plist").read_bytes())
    after = plistlib.loads((current / "Contents/Info.plist").read_bytes())
    if (before["CFBundleIdentifier"] != after["CFBundleIdentifier"]
            or before["SUPublicEDKey"] != after["SUPublicEDKey"]
            or not str(before["CFBundleVersion"]).isdigit()
            or int(before["CFBundleVersion"]) >= int(after["CFBundleVersion"])):
        raise ValueError("Delta source must be an older G-Link build with the same signing key")
    for app in (previous, current):
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)
    with tempfile.TemporaryDirectory(prefix=".glink-delta-", dir=destination.parent) as temp:
        root = Path(temp)
        old, new, patched = (root / name / "G-Link.app" for name in ("old", "new", "patched"))
        for source, target in ((previous, old), (current, new)):
            subprocess.run(["/usr/bin/ditto", str(source), str(target)], check=True)
            # Legacy builds inherited umask 077. Only this framework executable
            # needs a mode repair for Sparkle to accept a delta source. Signatures
            # and every file's contents remain unchanged; never edit source apps.
            (target / "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle").chmod(0o755)
        patch = root / "update.delta"
        patched.parent.mkdir()
        subprocess.run([str(tools / "BinaryDelta"), "create", "--version", "4", str(old), str(new), str(patch)],
                       check=True, capture_output=True)
        subprocess.run([str(tools / "BinaryDelta"), "apply", str(old), str(patched), str(patch)],
                       check=True, capture_output=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(patched)], check=True, capture_output=True)
        if bundle_contents(new) != bundle_contents(patched):
            raise ValueError("Delta output does not match the target app")
        os.chmod(patch, 0o600)
        os.replace(patch, destination)
    framework = previous / "Contents/Frameworks/Sparkle.framework/Versions/B"
    return {
        f"{{{SPARKLE}}}deltaFrom": str(before["CFBundleVersion"]),
        f"{{{SPARKLE}}}deltaFromSparkleExecutableSize": str((framework / "Sparkle").stat().st_size),
        f"{{{SPARKLE}}}deltaFromSparkleLocales": ",".join(sorted(p.stem for p in (framework / "Resources").glob("*.lproj"))),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--notes", required=True, type=Path, help="UTF-8 plain-text release notes")
    parser.add_argument("--repo", default="StevenGuo30/G-Link")
    parser.add_argument("--delta-from", type=Path, action="append", default=[], metavar="PREVIOUS_APP",
                        help="Add a signed, verified delta from a retained released app (repeatable)")
    args = parser.parse_args()
    info = plistlib.loads((DIST / "G-Link.app/Contents/Info.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    archive = DIST / f"G-Link-v{version}-update.zip"
    with zipfile.ZipFile(archive) as z:
        assert all(n.startswith("G-Link.app/") for n in z.namelist())
        assert not any(n.endswith(("config.json", ".qinglink", "维护手册.html")) for n in z.namelist())
        assert plistlib.loads(z.read("G-Link.app/Contents/Info.plist")) == info
    account = os.environ.get("GLINK_SIGNING_ACCOUNT", "G-Link")
    tools = ROOT / "gui/.build/sparkle/bin"
    public = subprocess.check_output([str(tools / "generate_keys"), "--account", account, "-p"], text=True).strip()
    if public != info["SUPublicEDKey"]:
        raise SystemExit("Signing key does not match the app's public key; refusing to publish")
    signer = [str(tools / "sign_update"), "--account", account]
    signature = subprocess.check_output(signer + ["-p", str(archive)], text=True).strip()
    url = f"https://github.com/{args.repo}/releases/download/v{version}/{archive.name}"
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "G-Link"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"G-Link {version}"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = build
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "description").text = args.notes.read_text().strip()
    ET.SubElement(item, "enclosure", {
        "url": url, "length": str(archive.stat().st_size), "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": signature,
    })
    deltas = []
    if args.delta_from:
        container = ET.SubElement(item, f"{{{SPARKLE}}}deltas")
        seen = set()
        for previous in args.delta_from:
            old_info = plistlib.loads((previous / "Contents/Info.plist").read_bytes())
            old_build = str(old_info["CFBundleVersion"])
            if not old_build.isdigit() or old_build in seen:
                raise ValueError("Delta source builds must be numeric and unique")
            seen.add(old_build)
            delta = DIST / f"G-Link-v{version}-from-{old_build}.delta"
            attributes = create_delta(previous, DIST / "G-Link.app", delta, tools)
            delta_signature = subprocess.check_output(signer + ["-p", str(delta)], text=True).strip()
            subprocess.run(signer + ["--verify", str(delta), delta_signature], check=True)
            ET.SubElement(container, "enclosure", {
                "url": f"https://github.com/{args.repo}/releases/download/v{version}/{delta.name}",
                "length": str(delta.stat().st_size), "type": "application/octet-stream",
                f"{{{SPARKLE}}}edSignature": delta_signature, **attributes,
            })
            deltas.append(delta)
    feed = DIST / "appcast.xml"
    ET.indent(rss)
    ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
    subprocess.run(signer + [str(feed)], check=True)
    subprocess.run(signer + ["--verify", str(archive), signature], check=True)
    subprocess.run(signer + ["--verify", str(feed)], check=True)
    names = [archive, *deltas, feed]
    public_zip = DIST / f"G-Link-v{version}-macOS.zip"
    if public_zip.exists():
        names.insert(0, public_zip)
    (DIST / f"SHA256SUMS-v{version}.txt").write_text("".join(
        f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in names))
    print(f"Signed update and feed ready: {feed}")


if __name__ == "__main__":
    main()
