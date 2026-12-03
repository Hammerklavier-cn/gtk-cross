"""action.yml 与 Tangled 示例的静态契约。

这些检查不执行 action（那由 .github/workflows/action-test.yml 在真实 runner
上覆盖），只防止清单本身漂移：输入/outputs 改名、步骤 shell 写错、引用了
不存在的脚本、或 Tangled 示例与真实 workflow schema 脱节。
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ACTION = ROOT / "action.yml"
SCRIPT = ROOT / "scripts" / "fetch-sysroot.sh"
TANGLED = ROOT / "examples" / "tangled" / "gtk.yml"
ACTION_TEST = ROOT / ".github" / "workflows" / "action-test.yml"


class ActionManifestTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.action = yaml.safe_load(ACTION.read_text(encoding="utf-8"))

    def test_composite_action_calls_the_shared_script(self):
        self.assertEqual(self.action["runs"]["using"], "composite")
        self.assertTrue(SCRIPT.is_file(), "核心脚本必须存在")
        runs = [
            step.get("run", "")
            for step in self.action["runs"]["steps"]
            if "run" in step
        ]
        self.assertTrue(
            any("scripts/fetch-sysroot.sh" in run for run in runs),
            "composite action 必须调用共享脚本",
        )
        for step in self.action["runs"]["steps"]:
            if "run" in step:
                self.assertEqual(step.get("shell"), "bash", step.get("name"))

    def test_documented_inputs_exist(self):
        for name in (
            "target",
            "arch",
            "variant",
            "version",
            "cache",
            "path",
            "setup-env",
            "repository",
            "github-token",
        ):
            self.assertIn(name, self.action["inputs"])

    def test_documented_outputs_map_to_fetch_step(self):
        for name in (
            "sysroot",
            "version",
            "asset",
            "sha256",
            "archive_root",
            "env_file",
            "pkg_config_libdir",
        ):
            self.assertIn(name, self.action["outputs"])
            value = self.action["outputs"][name]["value"]
            self.assertTrue(value.startswith("${{ steps.fetch.outputs."), value)

    def test_hyphenated_inputs_use_bracket_syntax(self):
        # GitHub 表达式中 inputs.foo-bar 有被解析成减法/属性访问的风险，
        # 统一使用 inputs['foo-bar']。
        text = ACTION.read_text(encoding="utf-8")
        for name in (
            "target",
            "arch",
            "variant",
            "version",
            "cache",
            "path",
            "setup-env",
            "repository",
            "github-token",
        ):
            self.assertNotIn(f"inputs.{name}", text)
            self.assertIn(f"inputs['{name}']", text)

    def test_tangled_example_matches_spindle_schema(self):
        example = yaml.safe_load(TANGLED.read_text(encoding="utf-8"))
        self.assertEqual(example["engine"], "nixery")
        deps = example["dependencies"]["nixpkgs"]
        for tool in ("curl", "zstd", "gnutar", "pkg-config", "meson", "gcc"):
            self.assertIn(tool, deps)
        commands = [step["command"] for step in example["steps"]]
        self.assertTrue(any("fetch-sysroot.sh" in c for c in commands))
        self.assertTrue(any(". ./gtk-env.sh" in c for c in commands))
        # cache 条目：key/paths 必填，hash 可选（与 Tangled 文档一致）。
        for entry in example["cache"]:
            self.assertIn("key", entry)
            self.assertIn("paths", entry)

    def test_action_test_workflow_parses_and_covers_matrix(self):
        workflow = yaml.safe_load(ACTION_TEST.read_text(encoding="utf-8"))
        jobs = workflow["jobs"]
        self.assertIn("script-linux", jobs)
        self.assertIn("action-windows", jobs)
        self.assertIn("action-cross-mingw", jobs)
        self.assertIn("negative", jobs)
        for job in jobs.values():
            self.assertIn("runs-on", job)


if __name__ == "__main__":
    unittest.main()
