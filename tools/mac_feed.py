"""Prepare a signed Mac release locally. Does not upload or create a signing key."""

import argparse
import base64
import hashlib
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
from xml.etree import ElementTree as ET

ROOT = "https://github.com/fz51/ReleaseDeck/releases/download/"
ZIP = "ReleaseDeck-macos.zip"
XML = "ReleaseDeck-macos.xml"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
PART = r"(?:0|[1-9][0-9]{0,8})"
TAG = re.compile(rf"v({PART}\.{PART}\.{PART})(?:-preview[.-][1-9][0-9]{{0,8}})?")


def feed(root, tag, build, size, signature):
    if (not TAG.fullmatch(tag) or not re.fullmatch(r"[1-9][0-9]{0,8}", str(build))
            or not 0 < size <= 512 * 1024 * 1024
            or len(base64.b64decode(signature, validate=True)) != 64):
        raise ValueError("Invalid release metadata")
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "ReleaseDeck"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"ReleaseDeck {tag}"
    ET.SubElement(item, f"{{{NS}}}version").text = str(build)
    ET.SubElement(item, f"{{{NS}}}shortVersionString").text = tag
    ET.SubElement(item, f"{{{NS}}}minimumSystemVersion").text = "13.0"
    ET.SubElement(item, "enclosure", {
        "url": root + tag + "/" + ZIP, "length": str(size), "type": "application/octet-stream",
        f"{{{NS}}}edSignature": signature,
    })
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True) + b"\n"


def validate(info, tag, previous):
    match = TAG.fullmatch(tag)
    build = info.get("CFBundleVersion", "")
    if (not match or info.get("CFBundleIdentifier") != "dev.releasedeck.app"
            or info.get("RDReleaseTag") != tag or info.get("CFBundleShortVersionString") != match[1]
            or not re.fullmatch(r"[1-9][0-9]{0,8}", build) or not 0 <= previous < int(build)
            or len(base64.b64decode(info.get("SUPublicEDKey", ""), validate=True)) != 32
            or info.get("SUEnableAutomaticChecks") is not False
            or any(info.get(key) is not True for key in
                   ("SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction", "SUEnableInstallerLauncherService"))):
        raise ValueError("Ineligible Mac distribution or non-increasing build")
    return build


def prepare(args):
    app = args.app.resolve(strict=True)
    if app.name != "ReleaseDeck.app" or args.out.exists():
        raise ValueError("Expected ReleaseDeck.app and a new output folder")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    build = validate(info, args.tag, args.previous_build)
    rule = ('identifier "dev.releasedeck.app" and anchor apple generic and '
            'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized')
    subprocess.check_call(["codesign", "--verify", "--deep", "--strict", "-R=" + rule, app])
    subprocess.check_call(["xcrun", "stapler", "validate", app])
    subprocess.check_call(["spctl", "--assess", "--type", "execute", app])
    # sign_update uses an existing Keychain item only. Never accept a private key here.
    signer = [args.sign_update.resolve(strict=True), "--account", args.account]
    with tempfile.TemporaryDirectory(dir=args.out.parent) as folder:
        stage = Path(folder) / "signed"
        stage.mkdir()
        archive = stage / ZIP
        xml = stage / XML
        subprocess.check_call(["ditto", "-c", "-k", "--keepParent", app, archive])
        signature = subprocess.check_output([*signer, "-p", archive], text=True).strip()
        # Reject a different Keychain identity even when that key can sign and self-verify.
        subprocess.check_call(["xcrun", "swift", "-e", """
import Foundation
import CryptoKit
let a = CommandLine.arguments
let p = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded:a[a.count-3])!)
let data = try Data(contentsOf:URL(fileURLWithPath:a.last!),options:.mappedIfSafe)
guard p.isValidSignature(Data(base64Encoded:a[a.count-2])!, for:data) else { exit(1) }
""", info["SUPublicEDKey"], signature, archive])
        xml.write_bytes(feed(ROOT, args.tag, build, archive.stat().st_size, signature))
        subprocess.check_call([*signer, xml])
        subprocess.check_call([*signer, "--verify", xml])
        sums = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in [archive, xml])
        (stage / "SHA256SUMS").write_text(sums)
        stage.rename(args.out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("tag")
    parser.add_argument("out", type=Path)
    parser.add_argument("--sign-update", type=Path, required=True)
    parser.add_argument("--account", required=True)
    parser.add_argument("--previous-build", type=int, required=True)
    prepare(parser.parse_args())
