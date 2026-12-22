"""Offline regression tests. Only copies under a temporary directory are run."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LINK = "vless://00000000-0000-4000-8000-000000000001@example.org:443?security=tls"


class Modules(unittest.TestCase):
    def setUp(self):
        if not os.getuid():
            self.fail("Run tests as an unprivileged user")
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.box = box = Path(temp.name)
        for path in ("bin", "home/.ssh", "etc/ssh/sshd_config.d", "etc/fail2ban/jail.d",
                     "etc/apt/sources.list.d", "run", "var/backups", "modules", "lib"):
            (box / path).mkdir(parents=True, exist_ok=True)
        for path in [ROOT / "setup-server.sh", *ROOT.glob("modules/*.sh"), *ROOT.glob("lib/*.sh")]:
            source = path.read_text()
            for prefix in ["/etc/", "/run/", "/var/backups/"]:
                if prefix == "/etc/":
                    source = source.replace("/usr/local/etc/xray", "/etc/xray")
                source = source.replace(prefix, str(box) + prefix)
            (box / path.relative_to(ROOT)).write_text(source)
        shutil.copy(ROOT / "lib/xray_config.py", box / "lib")
        shutil.copy(ROOT / "lib/nginx_sites.py", box / "lib")
        (box / "lib/install-xray.sh").write_text("exit 0")
        proxy = box / "modules/08-proxy.sh"
        proxy.write_text(proxy.read_text().replace("/usr/local/lib/server-init-xray/v26.11.9/xray",
                                                   str(box / "bin/xray"))
                         .replace("-o root -g server-init-xray ", ""))
        with (box / "lib/common.sh").open("a") as file:
            file.write("\nrequire_root() { :; }\n")
        (box / "etc/os-release").write_text("ID=ubuntu\nVERSION_ID=24.04\nVERSION_CODENAME=noble\n")
        (box / "calls").touch()
        self.config = box / "etc/ssh/sshd_config.d/00-server-init.conf"
        for cmd in ("id getent runuser adduser usermod chpasswd passwd sshd ss systemd-run "
                    "apt-get apt-cache systemctl fail2ban-client git certbot sleep dpkg-query curl docker xray chown").split():
            (box / "bin" / cmd).symlink_to(ROOT / "tests/mock.sh")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", box / "id"], check=True)
        self.key = (box / "id.pub").read_text().strip()
        (box / "home/.ssh/authorized_keys").write_text(self.key + "\n")

    def invoke(self, step, data="", success=True, *args, **extra):
        script = next(self.box.glob(f"modules/{step:02}-*.sh")) if step else "setup-server.sh"
        env = {"PATH": f"{self.box}/bin:/usr/bin:/bin:/usr/sbin", "BOX": str(self.box),
               "NEWUSER": "demo", "ACCESS": "2", **extra}
        result = subprocess.run(["bash", script, *args], input=data, text=True, env=env,
                                capture_output=True, cwd=self.box, timeout=10)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, success, output)
        self.assertNotIn("command not found", output)
        self.assertNotIn("unbound variable", output)
        return output

    def calls(self):
        return (self.box / "calls").read_text()

    def test_unsupported_os(self):
        (self.box / "etc/os-release").write_text("ID=debian\nVERSION_ID=12\n")
        self.invoke(5, "git\n", False)
        self.assertNotIn("apt-get", self.calls())

    def test_eof_is_not_consent(self):
        self.invoke(0, "", False)
        self.invoke(1, "y\nn\n", False)
        self.assertNotIn("usermod", self.calls())

    def test_skips(self):
        self.assertIn("пропущено: 8", self.invoke(0, "n\n" * 7 + "y\nn\n"))

    def test_failed_user_stops_setup(self):
        output = self.invoke(0, f"y\nn\n{self.key}\n\ny\ny\n", False, MISSING="yes")
        self.assertIn("adduser", self.calls())
        self.assertNotIn("sshd", self.calls())
        self.assertIn("остановлены", output)

    def test_key_validation_and_repeat(self):
        self.invoke(1, "y\nn\nssh-ed25519 broken\n\n", False)
        self.invoke(1, f"y\nn\n{self.key}\n\n")
        self.assertEqual((self.box / "home/.ssh/authorized_keys").read_text(), self.key + "\n")

    def test_ssh_prerequisites(self):
        self.invoke(2, "", False, MISSING="yes")
        self.invoke(2, "", False, SSH_PORT="65536")
        self.assertNotIn("systemd-run", self.calls())

    def test_ssh_effective_policy(self):
        for access, methods in [("1", "password"), ("2", "publickey"), ("3", "publickey,password")]:
            self.invoke(2, "\ny\ny\ndemo@22\ndemo@22\n", ACCESS=access)
            self.assertIn("Match User demo", self.config.read_text())
            self.assertIn("AuthenticationMethods " + methods + "\n", self.config.read_text())
        self.assertIn("--on-active=10min", self.calls())

    def test_orchestrator_confirms_port(self):
        choices = "n\ny\n\nn\ny\ndemo@22\ndemo@22\ny\ny\ny\n\n\n\n" + "n\n" * 5
        output = self.invoke(0, choices)
        self.assertIn("Выполнено: 2, пропущено: 6", output)
        self.assertIn("fail2ban-client status sshd", self.calls())

    def test_ssh_rollback(self):
        other = self.config.with_name("50-cloud.conf")
        other.write_text("PasswordAuthentication yes\n")
        self.invoke(2, "\nn\ny\ndemo@22\n", False, INVALID="yes")
        self.assertFalse(self.config.exists())
        self.assertEqual(other.read_text(), "PasswordAuthentication yes\n")
        old = "# server-init\nPort 22\n"
        self.config.write_text(old)
        self.invoke(2, "\nn\ny\ndemo@22\n\n", False)
        self.assertEqual(self.config.read_text(), old)

    def test_noble_requires_fixed_fail2ban(self):
        output = self.invoke(3, "y\nn\n", False, F2B_VERSION="1.0.2-3")
        self.assertIn("noble-updates", output)
        self.assertNotIn("apt-get install", self.calls())

    def test_jail_preservation_and_rollback(self):
        original = self.box / "etc/fail2ban/jail.local"
        original.write_text("custom")
        managed = original.parent / "jail.d/99-server-init.local"
        self.invoke(3, "y\ny\n\n\n\n\n")
        self.assertIn("port = 22", managed.read_text())
        saved = managed.read_text()
        self.invoke(3, "y\ny\n2h\n\n\n\n", False, JAIL_RC="1")
        self.assertEqual(managed.read_text(), saved)
        self.assertEqual(original.read_text(), "custom")

    def test_real_sshd_match(self):
        daemon = Path("/usr/sbin/sshd")
        if not daemon.exists():
            self.skipTest("requires OpenSSH Server")
        self.invoke(2, "\nn\ny\ndemo@22\ndemo@22\n")
        self.invoke(2, "\nn\ny\nsecond@22\nsecond@22\n", NEWUSER="second", ACCESS="3")
        main = self.box / "sshd_config"
        main.write_text(f"HostKey {self.box}/id\nInclude {self.config}\n")
        for user, mode in (("demo", "publickey"), ("second", "publickey,password"), ("third", "any")):
            output = subprocess.check_output([daemon, "-T", "-f", main, "-C",
                                              f"user={user},host=localhost,addr=127.0.0.1"], text=True)
            self.assertIn(f"authenticationmethods {mode}\n", output)
            self.assertEqual([x for x in output.splitlines() if x.startswith("port ")], ["port 22"])

    def test_xray_replacement(self):
        data = f"y\n{LINK}\n\n\nn\n1\n"
        self.invoke(8, data)
        path = self.box / "etc/xray/config.json"
        self.assertEqual(path.stat().st_mode & 0o777, 0o640)
        before = path.read_bytes()
        for fail in ({"BAD_XRAY": "1"}, {"BAD_RESTART": "1"}):
            self.invoke(8, data.replace("example.org", "new.example.org"), False, **fail)
            self.assertEqual(path.read_bytes(), before)
        self.assertNotIn(LINK, self.calls())

    def test_packages(self):
        self.invoke(5, "git\n", False, APT_RC="100")
        self.invoke(5, "--option\n", False)
        self.invoke(5, "", True, "git", "make")
        self.assertIn("--no-remove git make", self.calls())

    def test_docker_consent(self):
        self.invoke(4, "y\ny\nn\n", PKG="installed")
        self.assertNotIn("remove -y", self.calls())
        self.invoke(4, "y\ny\nn\n")
        self.assertNotIn("usermod", self.calls())

    def test_git_rejects_bad_url(self):
        for url in ["http://example.org/x", "https://user:pw@example.org/x", "--help"]:
            self.invoke(6, f"y\n{url}\n", False)
        self.assertNotIn("git clone", self.calls())

    def test_local_clone_with_real_git(self):
        (self.box / "bin/git").unlink()
        repo = self.box / "origin.git"
        subprocess.run(["git", "init", "--quiet", "--bare", repo], check=True)
        # Local-only mirror keeps this integration test independent of GitHub.
        data = "y\nhttps://example.org/origin.git\n\n1\n"
        env = {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": f"url.{repo.as_uri()}.insteadOf",
               "GIT_CONFIG_VALUE_0": "https://example.org/origin.git", "GIT_ALLOW_PROTOCOL": "file"}
        self.invoke(6, data, **env)
        self.assertTrue((self.box / "home/origin/.git").is_dir())
        self.assertIn("Путь уже существует", self.invoke(6, data, **env))

    def test_git_token_cleanup_on_error(self):
        self.invoke(6, "y\nhttps://example.org/x.git\n\n3\nfake-secret\n", False, GIT_RC="1")
        self.assertFalse(Path((self.box / "askpass").read_text().strip()).parent.exists())
        self.assertNotIn("fake-secret", self.calls())

    def test_sites_wizard_cancel(self):
        data = "y\n1\nexample.org\nn\n\nn\n\nadmin@example.org\n192.0.2.1\ny\nn\n"
        output = self.invoke(7, data)
        self.assertIn("server-init-example.org", output)
        self.assertNotIn("apt-get", self.calls())

    def test_certbot(self):
        self.invoke(7, "y\n2\nexample.org\n\n\n3\ny\n")
        self.assertIn("certbot certonly --standalone", self.calls())
        self.assertIn("--dry-run", self.calls())
        self.assertNotIn("renew", self.calls())
        self.invoke(7, "y\n2\nexample.org\n\n\n3\nn\n")
        self.assertIn("certbot renew --dry-run --no-random-sleep-on-renew --cert-name example.org", self.calls())


class Xray(unittest.TestCase):
    def render(self, link=LINK, address="127.0.0.1", password="", mode="1",
               presets="", custom="", success=True):
        data = "\n".join([link, address, password, "10808", "10809", mode, presets, custom])
        result = subprocess.run(["python3", "-I", ROOT / "lib/xray_config.py"], input=data,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn(link, result.stderr)
        if success:
            return json.loads(result.stdout)

    def test_escape(self):
        result = self.render(LINK + "&type=ws&path=%2Fa%22b")
        stream = result["outbounds"][0]["streamSettings"]
        self.assertEqual(stream["wsSettings"]["path"], '/a"b')

    def test_split_rules(self):
        result = self.render(mode="2", presets="1 2", custom="example.net")
        self.assertEqual(result["outbounds"][0]["tag"], "direct")
        domain, ip = result["routing"]["rules"]
        self.assertIn("geosite:youtube", domain["domain"])
        self.assertIn("domain:example.net", domain["domain"])
        self.assertNotIn("ip", domain)
        self.assertEqual(ip["ip"], ["geoip:telegram"])
        self.assertNotIn("domain", ip)

    def test_private_only(self):
        self.render(address="0.0.0.0", password="not-a-real-secret", success=False)
        self.render(address="192.168.0.5", success=False)
        result = self.render(address="192.168.0.5", password="not-a-real-secret")
        for inbound in result["inbounds"]:
            self.assertEqual(inbound["settings"]["users"][0]["user"], "proxy")

    @unittest.skipUnless(os.environ.get("XRAY_BIN"), "set XRAY_BIN to test with Xray-core")
    def test_xray_core(self):
        links = [LINK + "&type=ws&path=%2Fa%22b", LINK + "&type=grpc", LINK + "&type=tcp",
                 LINK.replace("tls", "reality") + "&sni=example.org&pbk=" + "A" * 43]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "candidate.json"
            for link in links:
                result = self.render(link, mode="2", presets="1 2 3 4 5 6 7 8")
                path.write_text(json.dumps(result))
                process = subprocess.run([os.environ["XRAY_BIN"], "run", "-test", "-config", path],
                                         capture_output=True, text=True, timeout=15)
                self.assertEqual(process.returncode, 0, process.stdout + process.stderr)

    def test_bad_input(self):
        self.render(mode="2", success=False)
        self.render(link="vless://broken@example.org:443", success=False)
        self.render(link=LINK + "&type=unknown", success=False)
