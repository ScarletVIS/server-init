"""Per-site issuance and isolation. No public DNS, ACME or system services."""
import contextlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from lib import nginx_sites as sites

DOMAINS = ("scarlet-forge.com", "gifto.space", "jobassist.com")
NGINX = shutil.which("nginx")
EMAIL = "admin@example.org"


class Sites(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        for name in ("CONF", "LIVE", "WEBROOT", "PROJECTS"):
            stack.enter_context(patch.object(sites, name, self.root / name))
        sites.CONF.mkdir()
        self.log = io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(self.log))
        stack.enter_context(contextlib.redirect_stderr(self.log))
        stack.enter_context(patch.dict(os.environ, SERVER_INIT_STEP=""))
        self.commands = stack.enter_context(patch.object(sites, "run", return_value="LISTEN"))
        self.reload = stack.enter_context(patch.object(sites, "reload_nginx"))
        self.dns = stack.enter_context(patch.object(sites.socket, "getaddrinfo",
                                                     return_value=[(0, 0, 0, "", ("192.0.2.10", 80))]))

    def wizard(self, trial=False, confirm=True, promote=False, launch=False):
        answers = []
        for i, domain in enumerate(DOMAINS):
            answers.extend([domain.upper(), "y" if i == 0 else "n", "", "y", f"example/app{i}:1", "8080"])
        answers.extend(["", EMAIL, "192.0.2.10", "" if trial else "n", "y" if confirm else "n"])
        if trial:
            answers.append("y" if promote else "n")
        answers.append("y" if launch else "n")
        with patch("builtins.input", side_effect=answers):
            return sites.main()

    def certbot(self, action):
        return [call.args for call in self.commands.call_args_list if call.args[:2] == ("certbot", action)]

    def test_three_independent_sites(self):
        self.assertEqual(self.wizard(), 0)
        issues, renewals = self.certbot("certonly"), self.certbot("renew")
        self.assertEqual(len(issues), 3)
        self.assertEqual(len(renewals), 3)
        for i, domain in enumerate(DOMAINS):
            site = sites.Site(domain, 18081 + i, www=i == 0)
            args = issues[i]
            self.assertEqual(args[args.index("--cert-name") + 1], site.cert)
            self.assertEqual([args[j+1] for j, arg in enumerate(args) if arg == "-d"], site.names)
            self.assertNotIn("--expand", args)
            self.assertIn("--deploy-hook", args)
            self.assertIn("--keep-until-expiring", args)
            self.assertEqual(renewals[i][-2:], ("--cert-name", site.cert))
            conf = site.path.read_text()
            self.assertIn(f"server_name {' '.join(site.names)};", conf)
            self.assertIn(f"proxy_pass http://127.0.0.1:{site.backend};", conf)
            self.assertIn(f"{sites.LIVE / site.cert}/fullchain.pem", conf)
            self.assertIn("/.well-known/acme-challenge/", conf)
            self.assertIn(f"127.0.0.1:{site.backend}:8080", site.compose.read_text())
        self.assertEqual(len(list(sites.CONF.glob("*.conf"))), 3)
        self.assertEqual(len(list(sites.PROJECTS.glob("*/compose.yaml"))), 3)

    def test_trial_restores_http_and_never_replaces_https(self):
        old = sites.Site(DOMAINS[1], 18082)
        old.path.write_text(old.nginx(True))
        self.assertEqual(self.wizard(trial=True), 0)
        self.assertEqual(len(self.certbot("certonly")), 3)
        for args in self.certbot("certonly"):
            self.assertIn("--dry-run", args)
        self.assertEqual(self.certbot("renew"), [])
        self.assertEqual(list(sites.CONF.iterdir()), [old.path])
        self.assertEqual(old.path.read_text(), old.nginx(True))
        self.assertFalse(sites.PROJECTS.exists())

    def test_promote_and_launch_after_success(self):
        self.assertEqual(self.wizard(trial=True, promote=True, launch=True), 0)
        issues = self.certbot("certonly")
        self.assertEqual(["--dry-run" in args for args in issues], [True] * 3 + [False] * 3)
        commands = [c.args for c in self.commands.call_args_list if c.args[0] == "docker"]
        self.assertEqual(len({c[3] for c in commands}), 3)
        for args in commands:
            self.assertEqual(args[-3:], ("up", "-d", "--no-recreate"))

    def test_cancel_before_system_changes(self):
        self.assertEqual(self.wizard(confirm=False), 0)
        self.commands.assert_not_called()
        self.reload.assert_not_called()

    def test_second_cert_failure_does_not_block_third(self):
        def fail_middle(*args, **kwargs):
            if args[:2] == ("certbot", "certonly") and DOMAINS[1] in args:
                raise subprocess.CalledProcessError(1, args)
            return "LISTEN"
        self.commands.side_effect = fail_middle
        self.assertEqual(self.wizard(), 1)
        self.assertEqual(len(self.certbot("certonly")), 3)
        self.assertEqual(len(self.certbot("renew")), 2)
        self.assertFalse(sites.Site(DOMAINS[1], 18082).path.exists())
        self.assertIn("listen 443 ssl", sites.Site(DOMAINS[2], 18083).path.read_text())

    def test_bad_dns_blocks_issuance(self):
        self.dns.return_value = [(0, 0, 0, "", ("192.0.2.99", 80))]
        self.assertEqual(self.wizard(), 1)
        self.assertFalse(self.certbot("certonly"))
        self.assertFalse(list(sites.CONF.iterdir()))

    def test_reload_failure_restores_previous_route(self):
        old = sites.Site(DOMAINS[0], 18081)
        old.path.write_text(old.nginx(True))
        self.reload.side_effect = [ValueError("nginx -T failed"), None]
        with self.assertRaises(ValueError):
            sites.configure(sites.Site(old.domain, 18099), EMAIL, False)
        self.assertEqual(old.path.read_text(), old.nginx(True))
        self.assertEqual(self.reload.call_count, 2)

    def test_do_not_overwrite_other_sites_or_certificates(self):
        first = sites.Site(DOMAINS[0], 18081)
        first.path.write_text("custom config")
        with self.assertRaises(ValueError):
            first.check_existing()
        first.path.write_text(first.nginx(True))
        with self.assertRaises(ValueError):
            sites.Site(DOMAINS[1], first.backend).check_existing()
        (sites.LIVE / first.cert).mkdir(parents=True)
        self.commands.return_value = "DNS:other.example.org"
        with self.assertRaises(ValueError):
            first.check_existing()

    def test_repeat_one_site_uses_original_port_and_alias(self):
        site = sites.Site(DOMAINS[2], 18083, True)
        site.path.write_text(site.nginx(True))
        with patch("builtins.input", side_effect=[site.domain, "", "", "", ""]):
            self.assertEqual(sites.collect(), [site])

    def test_invalid_input_and_duplicates(self):
        answers = ["bad;name", "a.example", "y", "9000", "n", "www.a.example", "n", "9001",
                   "b.example", "n", "9000", "b.example", "n", "9001", "n", ""]
        with patch("builtins.input", side_effect=answers):
            self.assertEqual([s.backend for s in sites.collect()], [9000, 9001])

    def test_existing_compose_on_port_81(self):
        answers = [DOMAINS[0], "y", "81", "n", "", EMAIL, "192.0.2.10", "n", "y"]
        with patch("builtins.input", side_effect=answers):
            self.assertEqual(sites.main(), 0)
        site = sites.Site(DOMAINS[0], 81, www=True)
        config = site.path.read_text()
        self.assertIn("server_name scarlet-forge.com www.scarlet-forge.com;", config)
        self.assertIn("proxy_pass http://127.0.0.1:81;", config)
        self.assertFalse(site.compose.exists())

    def test_retry_invalid_and_reserved_host_ports_but_allow_container_80(self):
        answers = ["a.example", "n", "abc", "0", "65536", "80", "443", "81",
                   "y", "example/app:1", "80", ""]
        with patch("builtins.input", side_effect=answers):
            site, = sites.collect()
        self.assertIn("127.0.0.1:81:80", site.compose_text())

    @unittest.skipUnless(NGINX and shutil.which("openssl"), "requires nginx and openssl")
    def test_nginx_parses_three_tls_vhosts(self):
        conf = self.root / "nginx.conf"
        conf.write_text(f"""error_log stderr;
pid {self.root}/nginx.pid;
events {{}}
http {{
    access_log off;
    client_body_temp_path {self.root}/body;
    proxy_temp_path {self.root}/proxy;
    fastcgi_temp_path {self.root}/fastcgi;
    uwsgi_temp_path {self.root}/uwsgi;
    scgi_temp_path {self.root}/scgi;
    include {sites.CONF}/*.conf;
}}
""")
        for i, domain in enumerate(DOMAINS):
            site = sites.Site(domain, 18081 + i)
            live = sites.LIVE / site.cert
            live.mkdir(parents=True)
            subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "ec",
                            "-pkeyopt", "ec_paramgen_curve:prime256v1", "-subj", f"/CN={domain}",
                            "-addext", f"subjectAltName=DNS:{domain}", "-days", "1",
                            "-keyout", live / "privkey.pem", "-out", live / "fullchain.pem"],
                           check=True, capture_output=True)
            # nginx -T tries bind() even when only testing. Keep CI unprivileged.
            text = site.nginx(True)
            self.assertIn("listen 80;", text)
            self.assertIn("listen 443 ssl;", text)
            site.path.write_text(text.replace("listen 80;", "listen 127.0.0.1:38080;")
                                     .replace("listen 443 ssl;", "listen 127.0.0.1:38443 ssl;"))
        result = subprocess.run([NGINX, "-T", "-p", self.root, "-c", conf],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("conflicting server name", result.stderr)
        self.assertEqual(result.stdout.count("listen 127.0.0.1:38443 ssl;"), 3)
