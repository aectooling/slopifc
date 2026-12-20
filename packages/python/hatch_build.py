"""Build the native ctypes library and assign the wheel's platform tag."""

from __future__ import annotations

import os
import platform
import shutil
import subprocess
from pathlib import Path

from hatchling.builders.hooks.plugin.interface import BuildHookInterface


TARGETS = {
    "win_amd64": ("x86_64-windows-gnu", "_slopifc_core.dll"),
    "manylinux_2_17_x86_64": ("x86_64-linux-gnu.2.17", "_slopifc_core.so"),
    "manylinux_2_17_aarch64": ("aarch64-linux-gnu.2.17", "_slopifc_core.so"),
    "macosx_11_0_arm64": ("aarch64-macos.11.0", "_slopifc_core.dylib"),
    "macosx_11_0_x86_64": ("x86_64-macos.11.0", "_slopifc_core.dylib"),
}


def _host_tag() -> str:
    system = platform.system()
    machine = platform.machine().lower()
    if machine in {"amd64", "x86_64"}:
        arch = "x86_64"
    elif machine in {"arm64", "aarch64"}:
        arch = "aarch64"
    else:
        raise RuntimeError(f"unsupported wheel architecture: {machine}")

    if system == "Linux":
        return f"manylinux_2_17_{arch}"
    if system == "Darwin":
        mac_arch = "arm64" if arch == "aarch64" else "x86_64"
        return f"macosx_11_0_{mac_arch}"
    if system == "Windows" and arch == "x86_64":
        return "win_amd64"
    raise RuntimeError(f"unsupported wheel platform: {system} {machine}")


class CustomBuildHook(BuildHookInterface):
    def initialize(self, version: str, build_data: dict) -> None:
        wheel_platform = os.environ.get("SLOPIFC_WHEEL_PLATFORM") or _host_tag()
        if wheel_platform not in TARGETS:
            raise RuntimeError(f"unsupported wheel platform: {wheel_platform}")
        zig_target, library_name = TARGETS[wheel_platform]
        repo_root = Path(self.root).resolve().parents[1]
        output = Path(self.root) / ".hatch-native" / wheel_platform
        self.native_output = output
        shutil.rmtree(output, ignore_errors=True)

        subprocess.run(
            [
                "zig",
                "build",
                "python-release",
                f"-Dtarget={zig_target}",
                "--prefix",
                str(output),
            ],
            cwd=repo_root,
            check=True,
        )
        library = output / "lib" / library_name
        if not library.is_file():
            raise RuntimeError(f"Zig did not produce {library}")

        force_include = build_data.setdefault("force_include", {})
        force_include[str(library)] = f"slopifc/{library_name}"
        force_include[str(repo_root / "include/slopifc_geometry.h")] = "slopifc/include/slopifc_geometry.h"
        force_include[str(repo_root / "include/slopifc_native.h")] = "slopifc/include/slopifc_native.h"
        force_include[str(repo_root / "LICENSE")] = "slopifc/LICENSE"
        force_include[str(repo_root / "THIRD_PARTY_NOTICES.md")] = (
            "slopifc/THIRD_PARTY_NOTICES.md"
        )
        build_data["pure_python"] = False
        build_data["infer_tag"] = False
        build_data["tag"] = f"py3-none-{wheel_platform}"

    def finalize(self, version: str, build_data: dict, artifact_path: str) -> None:
        if os.environ.get("SLOPIFC_KEEP_NATIVE_BUILD") != "1":
            shutil.rmtree(self.native_output, ignore_errors=True)
