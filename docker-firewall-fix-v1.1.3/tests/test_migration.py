import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent / "Docker-Firewall-Fix"))
import install as setup


class DockerSetupTests(unittest.TestCase):
    def test_native_config_preserves_settings(self):
        original = {"data-root": "/opt/docker/", "ipv6": False, "log-level": "warn"}
        result = setup.nftables_config(original)
        self.assertEqual(result["data-root"], original["data-root"])
        self.assertFalse(result["ipv6"])
        self.assertEqual(result["log-level"], "warn")
        self.assertEqual(result["firewall-backend"], "nftables")
        self.assertTrue(result["iptables"])
        self.assertNotIn("firewall-backend", original)

    def test_backend_does_not_confuse_iptables_with_nftables(self):
        for response, expected in (
            ("{iptables [[EnableUserlandProxy true]]}", False),
            ("{nftables [[EnableUserlandProxy true]]}", True),
            ("nftables", True),
        ):
            with patch.object(setup, "docker", return_value=response):
                self.assertEqual(setup.backend_is_nftables(), expected)

    def test_failed_daemon_restart_restores_openwrt_config(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            config = path / "uci-config"
            config.write_text("original settings")
            calls = []

            def run(*args, capture=False):
                calls.append(args)
                if args == (setup.SERVICE, "restart") and calls.count(args) == 1:
                    config.write_text("new settings")
                    raise subprocess.CalledProcessError(1, args)
                return "" if capture else None

            def write_json(path, data):
                path.write_text(json.dumps(data))

            with patch.multiple(setup, UCI_CONFIG=config,
                                running_config=Mock(return_value={"data-root": "/opt/docker"}),
                                docker=Mock(side_effect=["", "/opt/docker/"])):
                with self.assertRaisesRegex(setup.DockerSetupError, "已恢复迁移前配置"):
                    setup.migrate(path, path, run, write_json)
            self.assertEqual(config.read_text(), "original settings")
            self.assertFalse((path / "docker-daemon-nftables.json").exists())
            self.assertEqual(calls.count((setup.SERVICE, "restart")), 2)

    def test_patch_runs_after_backend_is_configured(self):
        run = Mock(return_value="")
        run.side_effect = lambda *args, **kwargs: "docker" if args[:2] == ("uci", "get") else ""
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            events = []
            with patch.multiple(setup, PATCH_INSTALLED=path/"installed", PATCH_BACKUP=path/"backup",
                                wait_for_docker=Mock(), docker=Mock(return_value=""),
                                backend_is_nftables=Mock(return_value=False),
                                migrate=Mock(side_effect=lambda *_: events.append("migrate")),
                                local_patch=Mock(side_effect=lambda _, *args: events.append(args))):
                setup.complete(path, path, path, run, Mock())
            self.assertEqual(events,
                             [("repair.sh", "status"), "migrate", ("repair.sh", "install"),
                              ("repair.sh", "install", "--apply"), ("verify.sh",)])
