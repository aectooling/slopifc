"""Shared benchmark helpers: timing, stats, result envelope, writers."""
from __future__ import annotations

import json
import math
import os
import platform
import statistics
import subprocess
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

SCHEMA_VERSION = 1

# bench/python/lib/common.py → parents: lib, python, bench, repo
REPO_ROOT = Path(__file__).resolve().parents[3]
BENCH_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "samples"
DEFAULT_RESULTS = BENCH_ROOT / "results"
PYTHON_SRC = REPO_ROOT / "packages" / "python" / "src"


@dataclass
class Row:
    path: str
    size_bytes: int
    ok: bool
    samples_ms: list[float] = field(default_factory=list)
    median_ms: float | None = None
    entity_count: int | None = None
    schema: str | None = None
    error: str | None = None
    extra: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {
            "path": self.path,
            "size_bytes": self.size_bytes,
            "ok": self.ok,
            "samples_ms": list(self.samples_ms),
            "median_ms": self.median_ms,
            "entity_count": self.entity_count,
            "schema": self.schema,
            "error": self.error,
        }
        out.update(self.extra)
        return out


def ensure_slopifc_on_path() -> None:
    """Prefer the repository package over any unrelated installed slopifc."""
    src = str(PYTHON_SRC)
    if src not in sys.path:
        sys.path.insert(0, src)


def now_utc_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def median(values: Sequence[float]) -> float:
    if not values:
        return 0.0
    return float(statistics.median(values))


def percentile(values: Sequence[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    k = (len(ordered) - 1) * (p / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return float(ordered[int(k)])
    return float(ordered[f] + (ordered[c] - ordered[f]) * (k - f))


def geomean(values: Iterable[float]) -> float:
    logs = [math.log(v) for v in values if v > 0]
    if not logs:
        return 0.0
    return float(math.exp(sum(logs) / len(logs)))


def fmt_ms(ms: float) -> str:
    if ms < 1.0:
        return f"{ms * 1000:.0f} µs"
    if ms < 1000:
        return f"{ms:.1f} ms"
    return f"{ms / 1000:.2f} s"


def fmt_bytes(n: int) -> str:
    return f"{n / (1024 * 1024):.2f} MiB"


def bound_error(message: str, limit: int = 240) -> str:
    text = " ".join(str(message).split())
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "…"


def git_info(repo_root: Path = REPO_ROOT) -> tuple[str | None, bool]:
    try:
        commit = subprocess.check_output(
            ["git", "rev-parse", "HEAD"],
            cwd=repo_root,
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return None, False
    try:
        dirty = bool(
            subprocess.check_output(
                ["git", "status", "--porcelain"],
                cwd=repo_root,
                text=True,
                stderr=subprocess.DEVNULL,
            ).strip()
        )
    except (OSError, subprocess.CalledProcessError):
        dirty = False
    return commit, dirty


def runtime_versions(*, need_uv: bool = True, need_bun: bool = False, need_rust: bool = False) -> dict[str, str]:
    versions: dict[str, str] = {
        "python": platform.python_version(),
        "platform": f"{platform.system()}-{platform.machine()}",
    }
    for tool, flag in (("uv", need_uv), ("bun", need_bun), ("rustc", need_rust), ("zig", True)):
        if not flag and tool != "zig":
            continue
        try:
            out = subprocess.check_output([tool, "--version"], text=True, stderr=subprocess.STDOUT)
            versions[tool if tool != "rustc" else "rust"] = out.strip().splitlines()[0]
        except (OSError, subprocess.CalledProcessError):
            continue
    return versions


def aggregate_rows(rows: Sequence[Row]) -> dict[str, Any]:
    succeeded = [r for r in rows if r.ok and r.median_ms is not None]
    medians = [float(r.median_ms) for r in succeeded if r.median_ms is not None]
    bytes_succeeded = sum(r.size_bytes for r in succeeded)
    total_median_ms = sum(medians)
    throughput = 0.0
    if total_median_ms > 0:
        throughput = (bytes_succeeded / (total_median_ms / 1000.0)) / (1024 * 1024)
    return {
        "attempted": len(rows),
        "succeeded": len(succeeded),
        "failed": len(rows) - len(succeeded),
        "bytes_succeeded": bytes_succeeded,
        "geomean_ms": geomean(medians),
        "p50_ms": percentile(medians, 50),
        "p95_ms": percentile(medians, 95),
        "total_median_ms": total_median_ms,
        "throughput_mib_s": throughput,
    }


def build_result(
    *,
    benchmark: str,
    config: Mapping[str, Any],
    rows: Sequence[Row],
    environment_extra: Mapping[str, Any] | None = None,
    aggregate_extra: Mapping[str, Any] | None = None,
    need_bun: bool = False,
    need_rust: bool = False,
) -> dict[str, Any]:
    commit, dirty = git_info()
    env: dict[str, Any] = {
        "git_commit": commit,
        "git_dirty": dirty,
        "platform": f"{platform.system()}-{platform.machine()}",
        "runtimes": runtime_versions(need_bun=need_bun, need_rust=need_rust),
    }
    if environment_extra:
        env.update(dict(environment_extra))
    aggregate = aggregate_rows(rows)
    if aggregate_extra:
        aggregate.update(dict(aggregate_extra))
    return {
        "schema_version": SCHEMA_VERSION,
        "benchmark": benchmark,
        "generated_at": now_utc_iso(),
        "environment": env,
        "config": dict(config),
        "aggregate": aggregate,
        "rows": [r.to_dict() for r in rows],
    }


def write_json(path: Path, payload: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
        fh.write("\n")


def resolve_slopifc(explicit: str | None = None) -> Path:
    if explicit:
        path = Path(explicit).expanduser().resolve()
    else:
        path = (REPO_ROOT / "zig-out" / "bin" / ("slopifc.exe" if os.name == "nt" else "slopifc")).resolve()
    if not path.is_file():
        raise FileNotFoundError(
            f"slopifc not found: {path}\n"
            "  build with: zig build -Doptimize=ReleaseFast"
        )
    return path


def resolve_results_dir(explicit: str | None = None) -> Path:
    if explicit:
        return Path(explicit).expanduser().resolve()
    return DEFAULT_RESULTS.resolve()


def resolve_corpus(explicit: str | None = None) -> Path:
    if explicit:
        return Path(explicit).expanduser().resolve()
    return DEFAULT_CORPUS.resolve()


def parse_positive_int(value: int, name: str) -> int:
    if value < 1:
        raise SystemExit(f"error: {name} must be >= 1")
    return value


def print_run_banner(
    *,
    title: str,
    corpus_root: Path,
    files: Sequence[Path],
    surfaces: Sequence[str],
    repeat: int,
    warmup: bool,
    results_dir: Path,
    warn_full: bool = False,
) -> None:
    total_bytes = sum(f.stat().st_size for f in files)
    print(f"== {title} ==")
    print(f"corpus:    {corpus_root}  ({len(files)} files, {fmt_bytes(total_bytes)})")
    print(f"surfaces:  {', '.join(surfaces)}")
    print(f"repeat:    {repeat}   warmup: {warmup}")
    print(f"results:   {results_dir}")
    if warn_full and len(files) > 10:
        print(
            "warning: large selection — full export/geometry runs may take hours "
            "and consume substantial disk",
            flush=True,
        )
    print("", flush=True)


def exit_code_for_rows(rows: Sequence[Row]) -> int:
    return 0 if all(r.ok for r in rows) else 1


def timed_ms(fn) -> tuple[Any, float]:
    t0 = time.perf_counter_ns()
    result = fn()
    dt_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
    return result, dt_ms


def which(cmd: str) -> str | None:
    from shutil import which as _which

    return _which(cmd)


def require_command(cmd: str, hint: str) -> str:
    path = which(cmd)
    if not path:
        raise SystemExit(f"error: `{cmd}` not found on PATH\n  {hint}")
    return path


def env_with_path(*extra: Path) -> dict[str, str]:
    env = os.environ.copy()
    parts = [str(p) for p in extra if p]
    existing = env.get("PYTHONPATH", "")
    if existing:
        parts.append(existing)
    env["PYTHONPATH"] = os.pathsep.join(parts)
    return env
