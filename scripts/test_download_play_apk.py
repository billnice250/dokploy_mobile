import base64
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from download_play_apk import fingerprint, select_universal, verify_apk, NotReady, PACKAGE

CERT = "ab" * 32
OTHER = "cd" * 32


def group(cert=CERT, download_id="test-id", **kwargs):
    return {"certificateSha256Hash": cert, "generatedUniversalApk": {"downloadId": download_id}, **kwargs}


class SelectionTests(unittest.TestCase):
    def test_hash_formats(self):
        self.assertEqual(fingerprint(":".join(["AB"] * 32)), CERT)
        self.assertEqual(fingerprint(base64.b64encode(bytes.fromhex(CERT)).decode()), CERT)
        with self.assertRaises(ValueError):
            fingerprint("bad")

    def test_single_universal(self):
        self.assertEqual(select_universal({"generatedApks": [group()]}), (CERT, "test-id"))

    def test_no_split_fallback(self):
        with self.assertRaises(NotReady):
            select_universal({"generatedApks": [{"certificateSha256Hash": CERT, "generatedSplitApks": [{"downloadId": "split"}]}]})

    def test_multiple_signers_require_pin(self):
        payload = {"generatedApks": [group(), group(OTHER, "other")]}
        with self.assertRaises(ValueError):
            select_universal(payload)
        self.assertEqual(select_universal(payload, OTHER), (OTHER, "other"))

    def test_protection_ambiguity_fails_closed(self):
        payload = {"generatedApks": [group(unprotectedGeneratedSplitApks=[{"downloadId": "split"}])]}
        with self.assertRaises(ValueError):
            select_universal(payload)

    def test_explicit_external_artifact(self):
        payload = {"generatedApks": [group(unprotectedGeneratedStandaloneApks=[{"downloadId": "test-id"}])]}
        self.assertEqual(select_universal(payload), (CERT, "test-id"))

    def test_signature_package_version_and_release_validation(self):
        signing = f"Signer #1 certificate SHA-256 digest: {CERT}\n"
        badging = f"package: name='{PACKAGE}' versionCode='55' versionName='1.4.0'\n"
        with tempfile.TemporaryDirectory() as folder:
            apk = Path(folder) / "test.apk"
            tools = Path(folder)
            with patch("download_play_apk.subprocess.check_output", side_effect=[signing, badging]):
                verify_apk(apk, 55, "1.4.0", CERT, tools)
            for sig, info in [
                (signing.replace(CERT, OTHER), badging),
                (signing, badging.replace("55", "56")),
                (signing, badging.replace(PACKAGE, PACKAGE + ".preview")),
                (signing, badging + "application-debuggable\n"),
                (signing, badging.strip() + " split='base.config.arm64_v8a'\n"),
            ]:
                with self.subTest(sig=sig, info=info):
                    with patch("download_play_apk.subprocess.check_output", side_effect=[sig, info]):
                        with self.assertRaises(ValueError):
                            verify_apk(apk, 55, "1.4.0", CERT, tools)


if __name__ == "__main__":
    unittest.main()
