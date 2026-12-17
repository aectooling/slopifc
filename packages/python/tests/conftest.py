"""Check which Python package and native library CI actually exercises."""

from importlib import metadata
import os
from pathlib import Path
import platform
import zipfile


ROOT = Path(__file__).resolve().parents[3]


def check_test_import(mode: str, root: Path, wheel: Path | None = None) -> None:
    if mode not in {"source", "wheel"}:
        raise RuntimeError(f"unknown SLOPIFC_TEST_MODE: {mode!r}")

    import slopifc

    package = Path(slopifc.__file__).resolve()
    library = Path(slopifc._lib._name).resolve()
    suffix = {"Linux": ".so", "Darwin": ".dylib", "Windows": ".dll"}[platform.system()]
    expected_library = package.parent / f"_slopifc_core{suffix}"
    source_package = root / "packages/python/src/slopifc/__init__.py"
    if library != expected_library or not library.is_file():
        raise RuntimeError(f"loaded native library {library} is not the package library {expected_library}")

    if mode == "source":
        if package != source_package.resolve():
            raise RuntimeError(f"expected the source package {source_package}, loaded {package}")
    else:
        if package == source_package.resolve():
            raise RuntimeError(f"expected an installed wheel, loaded source package {package}")
        try:
            distribution = metadata.distribution("slopifc")
        except metadata.PackageNotFoundError as error:
            raise RuntimeError("expected an installed slopifc wheel distribution") from error
        files = distribution.files or ()
        installed_files = {Path(distribution.locate_file(file)).resolve() for file in files}
        if package not in installed_files or library not in installed_files:
            raise RuntimeError(f"package {package} and library {library} must both belong to the installed wheel")
        if wheel is None:
            raise RuntimeError("SLOPIFC_TEST_WHEEL must identify the wheel under test")
        with zipfile.ZipFile(wheel) as archive:
            for file in (package, library):
                if archive.read(f"slopifc/{file.name}") != file.read_bytes():
                    raise RuntimeError(f"installed file {file} differs from wheel {wheel}")

    print(f"Python {mode} package: {package}\nPython {mode} native library: {library}")


def pytest_sessionstart(session) -> None:
    mode = os.environ.get("SLOPIFC_TEST_MODE")
    if mode:
        wheel = os.environ.get("SLOPIFC_TEST_WHEEL")
        check_test_import(mode, ROOT, Path(wheel) if wheel else None)
