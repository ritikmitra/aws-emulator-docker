"""Static checks on docker/Dockerfile and the test scripts.

Run from the project root:
    python3 -m unittest discover -s tests -v

No Docker or network needed: these tests read the files as text. They guard the
promises the README makes (signature verified, key pinned, non-root user, both
architectures), so a careless edit fails here in seconds rather than in a
10-minute image build, or worse, not at all.
"""

import re
import shutil
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DOCKERFILE = REPO_ROOT / "docker" / "Dockerfile"
SMOKE_TEST = REPO_ROOT / "tests" / "smoke-test.sh"


def instructions(text: str) -> list[tuple[str, str]]:
    """Split a Dockerfile into (INSTRUCTION, arguments), joining continued lines."""
    joined = re.sub(r"\\\r?\n", " ", text)
    result = []
    for line in joined.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        keyword, _, args = line.partition(" ")
        result.append((keyword.upper(), args.strip()))
    return result


class DockerfileTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = DOCKERFILE.read_text(encoding="utf-8")
        cls.instructions = instructions(cls.text)
        cls.run_script = " ".join(a for k, a in cls.instructions if k == "RUN")

    def args_of(self, keyword: str) -> list[str]:
        return [a for k, a in self.instructions if k == keyword]

    def arg_default(self, name: str) -> str:
        for args in self.args_of("ARG"):
            key, _, value = args.partition("=")
            if key == name:
                return value
        self.fail(f"ARG {name} isn't declared")


class TestBuildArguments(DockerfileTestCase):
    def test_version_has_three_numeric_parts(self):
        # check_version.py and build.yml both rely on this exact shape.
        self.assertRegex(self.arg_default("VERSION"), r"^\d+\.\d+\.\d+$")

    def test_release_is_numeric(self):
        self.assertRegex(self.arg_default("RELEASE"), r"^\d+$")

    def test_signer_fingerprint_is_a_full_fingerprint(self):
        # 40 uppercase hex characters: a short key ID would be easy to forge.
        self.assertRegex(self.arg_default("SIGNER_FINGERPRINT"), r"^[0-9A-F]{40}$")

    def test_version_lines_match_what_ci_reads(self):
        # build.yml and check-release.yml read the version with
        # sed -n 's/^ARG VERSION=//p', which needs the line to start with "ARG".
        for name in ("VERSION", "RELEASE"):
            matches = re.findall(rf"^ARG {name}=\S+$", self.text, re.MULTILINE)
            self.assertEqual(len(matches), 1, f"expected one 'ARG {name}=...' line")


class TestSupplyChain(DockerfileTestCase):
    def test_base_image_is_from_a_trusted_registry(self):
        (base,) = self.args_of("FROM")
        self.assertTrue(base.startswith("public.ecr.aws/amazonlinux/"), base)
        self.assertNotIn(":latest", base)

    def test_downloads_use_https_and_fail_on_http_errors(self):
        urls = re.findall(r"https?://\S+", self.run_script)
        self.assertTrue(urls)
        for url in urls:
            self.assertTrue(url.startswith("https://"), url)
        for call in re.findall(r"curl\s+(-\S+)", self.run_script):
            self.assertIn(
                "f", call, "curl without -f saves error pages as if they were files"
            )

    def test_fingerprint_is_checked_before_the_package_is_downloaded(self):
        check = self.run_script.find('"$SIGNER_FINGERPRINT"')
        download = self.run_script.find('"${BASE_URL}/${PACKAGE}"')
        self.assertNotEqual(check, -1, "the fingerprint is never compared")
        self.assertNotEqual(download, -1, "the package is never downloaded")
        self.assertLess(check, download)

    def test_signature_is_verified_before_install(self):
        verify = self.run_script.find("gpg --no-default-keyring")
        install = self.run_script.find("rpm -i")
        self.assertNotEqual(verify, -1, "the signature is never verified")
        self.assertNotEqual(install, -1, "the package is never installed")
        self.assertLess(verify, install)
        self.assertIn("--verify", self.run_script)

    def test_verification_trusts_only_the_pinned_keyring(self):
        self.assertRegex(
            self.run_script,
            r"--no-default-keyring\s+--keyring\s+\./aws-publishing\.gpg",
        )

    def test_steps_are_chained_so_any_failure_stops_the_build(self):
        # A ";" between steps would let the build carry on after a failed check.
        main_run = next(a for a in self.args_of("RUN") if "rpm -i" in a)
        without_case = re.sub(r"\bcase\b.*?\besac\b", "", main_run)
        without_if = re.sub(r"\bif\b.*?\bfi\b", "", without_case)
        self.assertNotIn(";", without_if)

    def test_downloads_and_keys_are_removed(self):
        self.assertRegex(self.run_script, r"rm -rf .*aws-emulator-\*\.rpm\*")
        self.assertIn("/root/.gnupg", self.run_script)


class TestArchitectures(DockerfileTestCase):
    def test_maps_both_architectures(self):
        self.assertIn('amd64) ARCH="x86_64"', self.run_script)
        self.assertIn('arm64) ARCH="aarch64"', self.run_script)

    def test_unknown_architecture_fails(self):
        self.assertRegex(
            self.run_script, r"\*\) echo \"ERROR: unsupported architecture.*exit 1"
        )


class TestRuntime(DockerfileTestCase):
    def test_runs_as_non_root(self):
        users = self.args_of("USER")
        self.assertTrue(users, "no USER instruction: the container would run as root")
        self.assertNotIn(users[-1], ("0", "root"))

    def test_entrypoint_binds_all_interfaces_inside_the_container(self):
        # Without -b 0.0.0.0, Docker's port forwarding can't reach the emulator.
        (entrypoint,) = self.args_of("ENTRYPOINT")
        self.assertEqual(entrypoint, '["aws-emulator", "-b", "0.0.0.0"]')

    def test_exposes_the_default_port(self):
        self.assertIn("9297", self.args_of("EXPOSE"))


class TestSmokeTestScript(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = SMOKE_TEST.read_text(encoding="utf-8")

    def test_uses_strict_mode(self):
        self.assertIn("set -euo pipefail", self.text)

    def test_always_cleans_up(self):
        self.assertIn("trap cleanup EXIT", self.text)

    def test_checks_the_account_before_any_service(self):
        safety = self.text.find("000000000000")
        first_service = self.text.find('"check_$service"')
        self.assertNotEqual(safety, -1)
        self.assertLess(safety, first_service)

    def test_only_publishes_the_port_on_localhost(self):
        # Only docker run's own -p lines, not "mkdir -p".
        mappings = re.findall(r'^\s*-p "([^"]+)"', self.text, re.MULTILINE)
        self.assertTrue(mappings, "no port is published")
        for mapping in mappings:
            self.assertTrue(mapping.startswith("127.0.0.1:"), mapping)

    def test_every_default_service_has_a_check(self):
        default = re.search(r'SERVICES="\$\{SERVICES:-([^}]+)\}"', self.text)
        self.assertIsNotNone(default)
        for service in default.group(1).split():
            self.assertIn(f"check_{service}() {{", self.text)

    def test_line_endings_are_unix(self):
        # A script saved with Windows line endings fails with "bad interpreter".
        self.assertNotIn(b"\r\n", SMOKE_TEST.read_bytes())

    @unittest.skipUnless(shutil.which("bash"), "bash isn't installed")
    def test_bash_syntax(self):
        result = subprocess.run(
            ["bash", "-n", SMOKE_TEST.as_posix()],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
