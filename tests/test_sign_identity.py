#!/usr/bin/env python3
"""scripts/sign-app.sh picks a certificate macOS still trusts.

When Xcode replaces an Apple Development certificate, `security find-identity -v`
keeps listing the old one, marked CSSMERR_TP_CERT_REVOKED, often first. An app
signed with it is treated as malware: macOS refuses to launch it and moves it to
the Trash. These cases run the picker on find-identity output.
"""

import subprocess
import unittest
from pathlib import Path

SIGN_APP = Path(__file__).resolve().parents[1] / "scripts" / "sign-app.sh"


def pick(find_identity_output):
    result = subprocess.run(
        ["bash", str(SIGN_APP), "--pick-identity"],
        input=find_identity_output, capture_output=True, text=True, check=True,
    )
    return result.stdout.strip()


class PickSignIdentityTests(unittest.TestCase):
    def test_skips_revoked_certificate_listed_first(self):
        out = (
            '  1) E9CE820BB2F2CE8B88EA0184BFC054EAA3DD415E "Apple Development: a@b.c (T9W6QZ4757)" (CSSMERR_TP_CERT_REVOKED)\n'
            '  2) CC401BC09A21EB9BA2EE9B112E6E02CFF84A030C "Apple Development: a@b.c (T9W6QZ4757)"\n'
            '     2 valid identities found\n'
        )
        self.assertEqual(pick(out), "CC401BC09A21EB9BA2EE9B112E6E02CFF84A030C")

    def test_only_revoked_means_ad_hoc(self):
        out = (
            '  1) E9CE820BB2F2CE8B88EA0184BFC054EAA3DD415E "Apple Development: a@b.c (T9W6QZ4757)" (CSSMERR_TP_CERT_REVOKED)\n'
            '     1 valid identities found\n'
        )
        self.assertEqual(pick(out), "")

    def test_skips_expired_certificate(self):
        out = (
            '  1) 1111111111111111111111111111111111111111 "Developer ID Application: X (AB)" (CSSMERR_TP_CERT_EXPIRED)\n'
            '  2) 2222222222222222222222222222222222222222 "Some Other Signer"\n'
        )
        self.assertEqual(pick(out), "2222222222222222222222222222222222222222")

    def test_prefers_apple_development_over_developer_id(self):
        out = (
            '  1) 1111111111111111111111111111111111111111 "Developer ID Application: X (AB)"\n'
            '  2) 2222222222222222222222222222222222222222 "Apple Development: x (AB)"\n'
        )
        self.assertEqual(pick(out), "2222222222222222222222222222222222222222")

    def test_prints_one_identity_only(self):
        out = (
            '  1) 1111111111111111111111111111111111111111 "Developer ID Application: X (AB)"\n'
            '  2) 2222222222222222222222222222222222222222 "Apple Development: x (AB)"\n'
            '  3) 3333333333333333333333333333333333333333 "Apple Development: y (AB)"\n'
        )
        self.assertEqual(pick(out).splitlines(), ["2222222222222222222222222222222222222222"])

    def test_no_identities(self):
        self.assertEqual(pick("     0 valid identities found\n"), "")


if __name__ == "__main__":
    unittest.main()
