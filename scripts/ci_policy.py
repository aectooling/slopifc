"""Shared event policy for routine and full CI validation."""

LINUX_RUNNER = "ubuntu-24.04"
NATIVE_RUNNERS = [LINUX_RUNNER, "macos-15", "windows-2025"]
EVENTS = {"pull_request", "push", "workflow_dispatch", "release"}


def full_validation(event: str, tag: str = "") -> bool:
    if event not in EVENTS:
        raise ValueError("Unsupported event: " + event)
    return event == "workflow_dispatch" or (event == "release" and tag.startswith("v"))
