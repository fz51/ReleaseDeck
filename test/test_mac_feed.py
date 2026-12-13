import base64
from pathlib import Path
import plistlib
import unittest
from xml.etree import ElementTree as ET

from tools.mac_feed import NS, ROOT, ZIP, feed, validate

REPO = Path(__file__).resolve().parents[1]
TAG = "v0.1.0-preview-10"


class MacFeed(unittest.TestCase):
    def test_policy(self):
        info = plistlib.loads((REPO / "macos/Runner/Info.plist").read_bytes())
        self.assertNotIn("SUPublicEDKey", info)
        self.assertNotIn("SUFeedURL", info)
        info.update(CFBundleIdentifier="dev.releasedeck.app", CFBundleVersion="42",
                    CFBundleShortVersionString="0.1.0", RDReleaseTag=TAG,
                    SUPublicEDKey=base64.b64encode(bytes(range(32))).decode())
        self.assertEqual(validate(info, TAG, 41), "42")
        for patch in [{"CFBundleIdentifier": "dev.releasedeck.test"}, {"CFBundleVersion": "42.0"},
                      {"RDReleaseTag": "v0.1.0"}, {"SUPublicEDKey": ""}, {"SURequireSignedFeed": False},
                      {"SUVerifyUpdateBeforeExtraction": False}, {"SUEnableInstallerLauncherService": False},
                      {"SUEnableAutomaticChecks": True}]:
            with self.subTest(patch=patch), self.assertRaises(ValueError):
                validate({**info, **patch}, TAG, 41)
        with self.assertRaises(ValueError):
            validate(info, TAG, 42)

    def test_exact_coordinates(self):
        signature = base64.b64encode(bytes(range(64))).decode()
        xml = feed(ROOT, TAG, 42, 321, signature)
        item = ET.fromstring(xml).find("channel/item")
        self.assertEqual(item.findtext(f"{{{NS}}}version"), "42")
        self.assertEqual(item.findtext(f"{{{NS}}}shortVersionString"), TAG)
        self.assertEqual(item.find("enclosure").attrib, {
            "url": ROOT + TAG + "/" + ZIP, "length": "321",
            "type": "application/octet-stream", f"{{{NS}}}edSignature": signature})
        for args in [("../main", 42, 321, signature), (TAG, 0, 10, signature),
                     (TAG, 42, 10, ""), (TAG, 42, 512 * 1024 * 1024 + 1, signature)]:
            with self.assertRaises(ValueError):
                feed(ROOT, *args)

    def test_sandbox(self):
        for name in ("DebugProfile", "Release"):
            ent = plistlib.loads((REPO / f"macos/Runner/{name}.entitlements").read_bytes())
            self.assertTrue(ent["com.apple.security.app-sandbox"])
            self.assertTrue(ent["com.apple.security.files.user-selected.read-only"])
            self.assertNotIn("com.apple.security.files.user-selected.read-write", ent)
            self.assertEqual(ent["com.apple.security.temporary-exception.mach-lookup.global-name"],
                             ["$(PRODUCT_BUNDLE_IDENTIFIER)-spks", "$(PRODUCT_BUNDLE_IDENTIFIER)-spki"])
