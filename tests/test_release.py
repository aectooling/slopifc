"""Offline release safeguards. No registry credentials or build tools required."""

import io
import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


class CommitChecks(unittest.TestCase):
    def test_staged_paths_select_local_tests(self):
        script = Path(__file__).resolve().parents[1] / "scripts/check-commit"
        checks = runpy.run_path(str(script))["checks"]
        cases = (
            (["README.md", "packages/python/README.md"], []),
            (["src/cli/main.zig"], ["native"]),
            (["packages/python/pyproject.toml"], ["python"]),
            (["examples/ifc-viewer/src/main.tsx"], ["wasm"]),
            (["yak/manifest.yml", "examples/grasshopper/demo.ifc.txt"], ["dotnet"]),
            (["src/slopifc/root.zig"], ["native", "python", "wasm", "dotnet"]),
        )
        for paths, expected in cases:
            with self.subTest(paths=paths):
                self.assertEqual(list(checks(paths)), expected)


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        script = Path(__file__).resolve().parents[1] / "scripts/release"
        self.release = runpy.run_path(str(script))["publish"].__globals__
        self.release["print"] = Mock()
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.archive = self.root / "SlopIfc.nupkg"
        self.archive.write_bytes(b"verified contents")
        self.manifest = self.root / "nuget.json"
        self.release.update(ROOT=self.root, OUT=self.root, FILES={"nuget": [self.archive], "npm": []},
                            run=Mock(), credentials=Mock(),
                            getpass=Mock(side_effect=AssertionError("unexpected prompt")))
        self.vault = self.release["credentials"].return_value
        self.vault.read.return_value = None
        self.connection = Mock()
        transport = patch("http.client.HTTPSConnection", return_value=self.connection)
        self.transport = transport.start()
        self.addCleanup(transport.stop)

    def record(self):
        self.manifest.write_text(json.dumps(self.release["digest"]("nuget")))

    def assert_blocked(self):
        with self.assertRaisesRegex(SystemExit, "Run verify"):
            self.release["publish"]("nuget", False)
        self.transport.assert_not_called()
        self.release["run"].assert_not_called()
        self.release["credentials"].assert_not_called()

    def test_saved_nuget_key_works_without_a_terminal(self):
        self.record()
        self.vault.read.return_value = "example-only"
        self.connection.getresponse.return_value.status = 201
        with patch.object(sys, "stdin", io.StringIO()):
            self.release["publish"]("nuget", False)
        self.vault.read.assert_called_once_with(self.release["KEYS"]["nuget"])
        self.assertEqual(self.connection.request.call_args.args[3]["X-NuGet-ApiKey"], "example-only")

    def test_saved_python_key_only_passed_to_uv_environment(self):
        self.release["FILES"]["python"] = [self.archive]
        (self.root / "python.json").write_text(json.dumps(self.release["digest"]("python")))
        token = "pypi-" + "example-only"
        self.vault.read.return_value = token
        self.release["publish"]("python", False)
        self.vault.read.assert_called_once_with(self.release["KEYS"]["python"])
        upload = self.release["run"].call_args
        self.assertEqual(upload.kwargs["UV_PUBLISH_TOKEN"], token)
        self.assertNotIn(token, str(upload.args))

    def test_manage_key_replaces_without_printing_or_publishing(self):
        name = self.release["KEYS"]["nuget"]
        manage = self.release["manage_key"]
        self.vault.read.return_value = "example-only"
        with patch.object(sys, "stdin", io.StringIO("example-only\n")):
            manage("save-key", "nuget", True)
        self.vault.save.assert_called_once_with(name, "example-only")
        manage("key-status", "nuget", False)
        manage("forget-key", "nuget", False)
        self.vault.forget.assert_called_once_with(name)
        self.assertNotIn("example-only", str(self.release["print"].call_args_list))
        self.transport.assert_not_called()
        self.release["run"].assert_not_called()

    def test_wrong_registry_does_not_replace_a_key(self):
        with patch.object(sys, "stdin", io.StringIO("example-only\n")), self.assertRaises(SystemExit):
            self.release["manage_key"]("save-key", "python", True)
        self.vault.save.assert_not_called()

    def test_missing_key_does_not_read_from_an_unrequested_pipe(self):
        self.record()
        with patch.object(sys, "stdin", io.StringIO("example-only\n")) as pipe:
            with self.assertRaisesRegex(SystemExit, "No saved key"):
                self.release["publish"]("nuget", False)
            self.assertEqual(pipe.tell(), 0)
        self.transport.assert_not_called()

    def test_interactive_save_prompts_even_when_a_key_exists(self):
        self.vault.read.return_value = "old-key"
        self.vault.save.side_effect = lambda name, value: setattr(self.vault.read, "return_value", value)
        self.release["getpass"] = Mock(return_value="replacement")
        with patch.object(sys, "stdin", Mock(isatty=Mock(return_value=True))):
            self.release["manage_key"]("save-key", "nuget", False)
        self.vault.save.assert_called_once_with(self.release["KEYS"]["nuget"], "replacement")
        self.vault.read.assert_called_once()
        self.assertNotIn("replacement", str(self.release["print"].call_args_list))

    def test_missing_manifest_and_changed_or_missing_package(self):
        self.assert_blocked()
        self.record()
        self.archive.write_bytes(b"modified")
        self.assert_blocked()
        self.archive.unlink()
        self.assert_blocked()

    def test_nuget_credential_only_in_header(self):
        self.record()
        self.connection.getresponse.return_value.status = 201
        with patch.object(sys, "stdin", io.StringIO("example-only\n")):
            self.release["publish"]("nuget", True)
        self.release["credentials"].assert_not_called()
        self.transport.assert_called_once_with("www.nuget.org", timeout=300)
        method, url, body, headers = self.connection.request.call_args.args
        self.assertEqual((method, url), ("PUT", "/api/v2/package"))
        self.assertEqual(headers["X-NuGet-ApiKey"], "example-only")
        self.assertNotIn(b"example-only", body)
        self.assertIn(self.archive.read_bytes(), body)
        self.connection.close.assert_called_once()
        self.release["run"].assert_not_called()

    def test_conflict_is_not_success(self):
        self.record()
        self.connection.getresponse.return_value.status = 409
        self.connection.getresponse.return_value.read.return_value = b"Conflict example-only"
        with patch.object(sys, "stdin", io.StringIO("example-only\n")):
            with self.assertRaisesRegex(SystemExit, "409") as err:
                self.release["publish"]("nuget", True)
        self.assertNotIn("example-only", str(err.exception))
        self.connection.close.assert_called_once()

    def test_publication_requires_one_explicit_target(self):
        for targets in ([], ["nuget", "nuget"], ["nuget", "npm"], ["all"]):
            with patch.object(sys, "argv", ["release", "publish", *targets]), \
                 patch.object(sys, "stderr", io.StringIO()), self.assertRaises(SystemExit) as err:
                self.release["main"]()
            self.assertEqual(err.exception.code, 2)
        self.transport.assert_not_called()
        self.release["run"].assert_not_called()

    def test_npm_browser_login_is_temporary_and_rechecks_archive(self):
        archive = self.root / "package.tgz"
        archive.write_bytes(b"checked")
        self.release["FILES"]["npm"] = [archive]
        (self.root / "npm.json").write_text(json.dumps(self.release["digest"]("npm")))
        run = self.release["run"]
        self.release["public_status"] = Mock(return_value="not listed")
        self.release["publish"]("npm", False, web_login=True)
        self.release["credentials"].assert_not_called()
        login, upload = run.call_args_list
        self.assertEqual(login.args[1:3], ("login", "--auth-type=web"))
        self.assertEqual(upload.args[1:3], ("publish", archive))
        self.assertIn("--ignore-scripts", upload.args)
        self.assertNotIn("NODE_AUTH_TOKEN", upload.kwargs)
        config = login.args[login.args.index("--userconfig") + 1]
        self.assertIn(config, upload.args)
        self.assertFalse(config.exists())

        run.reset_mock()
        run.side_effect = lambda *args, **kwargs: archive.write_bytes(b"changed during login")
        with self.assertRaisesRegex(SystemExit, "archive changed"):
            self.release["publish"]("npm", False, web_login=True)
        run.assert_called_once()


if __name__ == "__main__":
    unittest.main()
