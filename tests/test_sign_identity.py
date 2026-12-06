#!/usr/bin/env python3
"""scripts/sign-app.sh picks a certificate macOS still trusts.

When Xcode replaces an Apple Development certificate, `security find-identity -v`
keeps listing the old one, marked CSSMERR_TP_CERT_REVOKED, often first. An app
signed with it is treated as malware: macOS refuses to launch it and moves it to
the Trash. These cases run the picker on find-identity output.

find-identity does not always know yet: it listed two certificates Apple had revoked as
valid, with no CSSMERR_ mark, and a deploy signed with one got the patched app moved to the
Trash. So the script also asks Apple (OCSP) about each candidate in turn and skips one
reported revoked; SPLICEKIT_SIGN_IDENTITY overrides the choice ("-" = ad hoc).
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


def list_identities(find_identity_output):
    result = subprocess.run(
        ["bash", str(SIGN_APP), "--list-identities"],
        input=find_identity_output, capture_output=True, text=True, check=True,
    )
    return result.stdout.split()


class CandidateOrderTests(unittest.TestCase):
    def test_every_candidate_best_first_each_once(self):
        out = (
            '  1) 1111111111111111111111111111111111111111 "Developer ID Application: X (AB)"\n'
            '  2) 2222222222222222222222222222222222222222 "Apple Development: x (AB)"\n'
            '  3) 4444444444444444444444444444444444444444 "Other Signer"\n'
            '  4) 3333333333333333333333333333333333333333 "Apple Development: x (AB)"\n'
            '  5) 5555555555555555555555555555555555555555 "Apple Development: x (AB)" (CSSMERR_TP_CERT_REVOKED)\n'
            '  6) 2222222222222222222222222222222222222222 "Apple Development: x (AB)"\n'
        )
        self.assertEqual(list_identities(out), [
            "2222222222222222222222222222222222222222",
            "3333333333333333333333333333333333333333",
            "1111111111111111111111111111111111111111",
            "4444444444444444444444444444444444444444",
        ])


class RevocationCheckTests(unittest.TestCase):
    def test_unknown_certificate_is_not_reported_revoked(self):
        result = subprocess.run(["bash", str(SIGN_APP), "--is-revoked", "0" * 40],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 1)

    def test_each_candidate_is_checked_before_it_is_used(self):
        text = SIGN_APP.read_text()
        detect = text[text.index("detect_sign_identity() {"):]
        detect = detect[:detect.index("\n}\n")]
        self.assertIn("identity_is_revoked", detect)
        self.assertIn("list_sign_identities", detect)
        self.assertIn("-R ocsp", text)

    def test_the_question_to_apple_has_a_time_limit(self):
        # A slow OCSP responder must not hold `make deploy`: the helper cuts a command off,
        # passes a fast one's output and exit code through, and does not keep a $(...)
        # waiting on its watcher.
        text = SIGN_APP.read_text()
        helper = text[text.index("run_with_timeout() {"):]
        helper = helper[:helper.index("\n}\n") + 3]
        self.assertIn("run_with_timeout 10 /usr/bin/security verify-cert", text)
        script = helper + """
start=$SECONDS; out="$(run_with_timeout 1 sleep 20)"; echo "slow $? $((SECONDS-start))"
start=$SECONDS; out="$(run_with_timeout 5 sh -c 'echo hi; exit 3')"; echo "fast $? $out $((SECONDS-start))"
"""
        result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=30)
        slow, fast = result.stdout.split("\n")[:2]
        _, code, seconds = slow.split()
        self.assertNotEqual(code, "0")
        self.assertLessEqual(int(seconds), 3)
        self.assertEqual(fast.split()[:3], ["fast", "3", "hi"])
        self.assertLessEqual(int(fast.split()[3]), 1)

    def test_override_comes_first(self):
        text = SIGN_APP.read_text()
        self.assertLess(text.index('if [[ -n "${SPLICEKIT_SIGN_IDENTITY:-}" ]]'),
                        text.index('IDENTITY="$(detect_sign_identity || true)"'))


if __name__ == "__main__":
    unittest.main()
