"""scripts/fetch-sysroot.sh 的回归测试。

用本地伪造的 release 目录（``file://`` URL）验证消费者契约：资产命名、
sha256 校验、幂等跳过、env 文件内容与 GITHUB_* 集成。真实资产下载不在
单测里做——``action-test.yml`` 的矩阵在已发布的 Release 上覆盖端到端。

这些断言只对 POSIX 宿主成立（脚本内部按 Windows/Git-Bash 分支处理路径），
Windows 上由 action-test 的 windows job 覆盖。
"""

from __future__ import annotations

import hashlib
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "fetch-sysroot.sh"


def _host_arch() -> str:
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("aarch64", "arm64"):
        return "aarch64"
    raise unittest.SkipTest(f"未覆盖的宿主架构 {machine}")


@unittest.skipIf(os.name == "nt", "脚本的 POSIX 断言在 Windows Python 上不适用")
class FetchSysrootScriptTest(unittest.TestCase):
    def setUp(self):
        if shutil.which("zstd") is None:
            self.skipTest("需要 zstd 生成伪造归档")
        self.tmp = Path(tempfile.mkdtemp(prefix="gtkcross-fetch-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.arch = _host_arch()
        self.tag = "v9.9.9-1"
        self.root = f"gtk-cross-linux-native-{self.arch}"
        self.asset = f"{self.root}-{self.tag}.tar.zst"
        self.release = self.tmp / "release"
        self.sha = self._make_release(self.tag, self.asset, self.root)

    def _make_release(self, tag: str, asset: str, root: str) -> str:
        tree = self.tmp / "trees" / f"{root}-{tag.replace('/', '-')}"
        (tree / "lib" / "pkgconfig").mkdir(parents=True)
        (tree / "share" / "pkgconfig").mkdir(parents=True)
        (tree / "include").mkdir()
        (tree / "lib" / "libglib-2.0.so").write_bytes(b"\x7fELF fake")
        (tree / "lib" / "pkgconfig" / "gtk4.pc").write_text(
            "prefix=${pcfiledir}/../..\nName: gtk4\nVersion: 9.9.9\n"
        )
        tar_path = self.tmp / f"{root}-{tag.replace('/', '-')}.tar"
        with tarfile.open(tar_path, "w") as tf:
            tf.add(tree, arcname=root)
        tag_dir = self.release / tag.replace("/", "-")
        tag_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["zstd", "-q", "-f", str(tar_path), "-o", str(tag_dir / asset)],
            check=True,
        )
        sha = hashlib.sha256((tag_dir / asset).read_bytes()).hexdigest()
        (tag_dir / "SHA256SUMS").write_text(f"{sha}  {asset}\n")
        return sha

    def run_script(self, *args: str, env_extra: dict | None = None):
        env = os.environ.copy()
        env["GTK_CROSS_DOWNLOAD_URL"] = self.release.as_uri()
        env.pop("GITHUB_TOKEN", None)
        env.pop("GTK_CROSS_TOKEN", None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            capture_output=True,
            text=True,
            env=env,
        )

    def test_pinned_download_env_and_github_integration(self):
        out = self.tmp / "sysroot"
        env_file = self.tmp / "gtk-env.sh"
        gh_env = self.tmp / "github-env"
        gh_path = self.tmp / "github-path"
        gh_out = self.tmp / "github-output"
        r = self.run_script(
            "--target", f"linux-native-{self.arch}",
            "--version", self.tag,
            "--out", str(out),
            "--env-file", str(env_file),
            "--github-env", str(gh_env),
            "--github-path", str(gh_path),
            "--github-output", str(gh_out),
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((out / "lib" / "pkgconfig" / "gtk4.pc").is_file())
        self.assertTrue((out / ".gtk-cross-sha256").is_file())

        env_text = env_file.read_text()
        self.assertIn(
            f"PKG_CONFIG_LIBDIR='{out}/lib/pkgconfig:{out}/share/pkgconfig'",
            env_text,
        )
        self.assertIn("LD_LIBRARY_PATH=", env_text)
        self.assertNotIn("PKG_CONFIG_ALLOW_CROSS", env_text)
        self.assertIn(f"GTK_CROSS_ASSET='{self.asset}'", env_text)
        self.assertIn(f"GTK_CROSS_SHA256='{self.sha}'", env_text)
        self.assertIn("GTK_CROSS_TARGET_OS='linux'", env_text)

        gh_env_text = gh_env.read_text()
        self.assertIn(
            f"PKG_CONFIG_LIBDIR={out}/lib/pkgconfig:{out}/share/pkgconfig",
            gh_env_text,
        )
        self.assertIn(f"GTK_CROSS_VERSION={self.tag}", gh_env_text)
        self.assertIn("PKG_CONFIG_PATH=", gh_env_text)
        self.assertEqual(gh_path.read_text().strip(), "")

        out_text = gh_out.read_text()
        self.assertIn(f"sysroot={out}", out_text)
        self.assertIn(f"version={self.tag}", out_text)
        self.assertIn(f"asset={self.asset}", out_text)
        self.assertIn(f"sha256={self.sha}", out_text)
        self.assertIn(f"archive_root={self.root}", out_text)

    def test_second_run_skips_download(self):
        out = self.tmp / "sysroot"
        args = (
            "--target", f"linux-native-{self.arch}",
            "--version", self.tag,
            "--out", str(out),
        )
        first = self.run_script(*args)
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_script(*args)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertIn("已存在匹配的 sysroot", second.stderr)
        # 第二次不得再打印下载日志（"跳过下载"里不含单独一行 "下载 <asset>"）。
        self.assertNotIn(f"下载 {self.asset}", second.stderr)

    def test_checksum_mismatch_fails(self):
        (self.release / self.tag / "SHA256SUMS").write_text(
            "0" * 64 + f"  {self.asset}\n"
        )
        r = self.run_script(
            "--target", f"linux-native-{self.arch}",
            "--version", self.tag,
            "--out", str(self.tmp / "sysroot"),
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("sha256 校验失败", r.stderr)

    def test_invalid_combinations_fail_before_network(self):
        cases = (
            ("--target", "linux-native", "--arch", "aarch64",
             "--variant", "x86-64-v3"),
            ("--target", "msys2-mingw64", "--variant", "x86-64-v4"),
            ("--target", "linux-aarch64", "--arch", "x86_64"),
        )
        for args in cases:
            with self.subTest(args=args):
                r = self.run_script(
                    *args, "--version", "never", "--out", str(self.tmp / "never"),
                    env_extra={"GTK_CROSS_DOWNLOAD_URL": "http://127.0.0.1:9/never"},
                )
                self.assertNotEqual(r.returncode, 0)
                self.assertTrue(
                    "只支持" in r.stderr or "只对 linux-native" in r.stderr,
                    r.stderr,
                )

    def test_latest_resolution_via_api(self):
        api = self.tmp / "api"
        latest = api / "repos" / "Hammerklavier-cn" / "gtk-cross" / "releases" / "latest"
        latest.parent.mkdir(parents=True)
        latest.write_text('{"tag_name": "%s"}' % self.tag)
        out = self.tmp / "sysroot-latest"
        env_file = self.tmp / "gtk-env-latest.sh"
        r = self.run_script(
            "--target", f"linux-native-{self.arch}",
            "--version", "latest",
            "--out", str(out),
            "--env-file", str(env_file),
            env_extra={"GTK_CROSS_API_URL": api.as_uri()},
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"GTK_CROSS_VERSION='{self.tag}'", env_file.read_text())

    def test_resolve_only_prints_contract(self):
        r = self.run_script(
            "--target", f"linux-native-{self.arch}",
            "--version", self.tag,
            "--resolve-only",
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = dict(
            line.split("=", 1) for line in r.stdout.strip().splitlines() if "=" in line
        )
        self.assertEqual(lines["TAG"], self.tag)
        self.assertEqual(lines["ASSET"], self.asset)
        self.assertEqual(lines["SHA256"], self.sha)
        self.assertEqual(lines["ARCHIVE_ROOT"], self.root)

    def test_tag_with_slash_is_sanitized_in_asset_name(self):
        tag = "v9.9.9/rc1"
        asset = f"{self.root}-v9.9.9-rc1.tar.zst"
        sha = self._make_release(tag, asset, self.root)
        r = self.run_script(
            "--target", f"linux-native-{self.arch}",
            "--version", tag,
            "--resolve-only",
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = dict(
            line.split("=", 1) for line in r.stdout.strip().splitlines() if "=" in line
        )
        self.assertEqual(lines["TAG"], tag)
        self.assertEqual(lines["ASSET"], asset)
        self.assertEqual(lines["SHA256"], sha)

    def test_windows_host_uses_semicolon_and_github_path(self):
        # Windows 宿主的 pkgconf 是原生程序：目录列表必须用分号，且 bin/ 要进
        # GITHUB_PATH。这里用 GTK_CROSS_HOST_OS 覆盖宿主检测，在 Linux 上验证
        # 分支逻辑（真实 Windows runner 由 action-test 覆盖）。
        root = "gtk-cross-msys2-ucrt64"
        asset = f"{root}-{self.tag}.tar.zst"
        sha = self._make_release(self.tag, asset, root)
        out = self.tmp / "sysroot-win"
        env_file = self.tmp / "gtk-env-win.sh"
        gh_env = self.tmp / "github-env-win"
        gh_path = self.tmp / "github-path-win"
        r = self.run_script(
            "--target", "msys2-ucrt64",
            "--version", self.tag,
            "--out", str(out),
            "--env-file", str(env_file),
            "--github-env", str(gh_env),
            "--github-path", str(gh_path),
            env_extra={
                "GTK_CROSS_HOST_OS": "windows",
                "GTK_CROSS_HOST_ARCH": "x86_64",
            },
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        env_text = env_file.read_text()
        self.assertIn(
            f"PKG_CONFIG_LIBDIR='{out}/lib/pkgconfig;{out}/share/pkgconfig'",
            env_text,
        )
        self.assertNotIn("PKG_CONFIG_ALLOW_CROSS", env_text)
        self.assertIn(f"GTK_CROSS_SHA256='{sha}'", env_text)
        self.assertIn("GTK_CROSS_TARGET_OS='windows'", env_text)
        self.assertIn(f"PATH='{out}/bin'", env_text)

        self.assertIn(
            f"PKG_CONFIG_LIBDIR={out}/lib/pkgconfig;{out}/share/pkgconfig",
            gh_env.read_text(),
        )
        self.assertEqual(gh_path.read_text().strip(), f"{out}/bin")

    def test_cross_target_sets_allow_cross(self):
        # 伪造一个 linux-aarch64 资产：Linux 宿主上它一定是 cross。
        root = "gtk-cross-linux-aarch64"
        asset = f"{root}-{self.tag}.tar.zst"
        sha = self._make_release(self.tag, asset, root)
        out = self.tmp / "sysroot-cross"
        env_file = self.tmp / "gtk-env-cross.sh"
        r = self.run_script(
            "--target", "linux-aarch64",
            "--version", self.tag,
            "--out", str(out),
            "--env-file", str(env_file),
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"GTK_CROSS_SHA256='{sha}'", env_file.read_text())
        self.assertIn("PKG_CONFIG_ALLOW_CROSS='1'", env_file.read_text())
        # cross 产物不能在构建机执行：不应把异架构 lib/ 放进 LD_LIBRARY_PATH。
        self.assertNotIn("LD_LIBRARY_PATH", env_file.read_text())


if __name__ == "__main__":
    unittest.main()
