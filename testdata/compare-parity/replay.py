"""Run and record the portable C3 session, page, refusal and lifetime scripts."""

import argparse
import ctypes as c
import hashlib
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
DATA = Path(__file__).resolve().parent
MANIFEST = DATA / "c3-cases.json"
EXPECTED = DATA / "c3-expected.json"
SCENARIOS = json.loads(MANIFEST.read_bytes())["scenarios"]
BYREF = c.byref
PTR = c.c_void_p

PAGE_ENUMS = {
    "section": ("entity", "relationship", "property", "representation", "placement", "provenance", "unresolved"),
    "kind": ("added", "removed", "type_changed", "attribute_changed", "identity_changed", "membership_changed",
             "property_changed", "property_added", "property_removed", "source_changed", "representation_changed",
             "placement_changed", "header_changed", "owner_history_changed", "duplicate_guid", "invalid_guid",
             "unmatched_key", "unit_mismatch", "tolerance_unresolved", "topology_unresolved", "cycle_unresolved",
             "ambiguous", "over_budget", "unsupported"),
    "side": ("from", "to"),
    "status": ("added", "removed", "changed", "unresolved"),
    "category": ("attributes", "relationships", "properties", "representation", "placement", "provenance"),
}


class Refusal(Exception):
    pass


def page_options(step, cursors):
    options = {key: step[key] for key in (*PAGE_ENUMS, "rows", "id", "product") if key in step}
    if "id" in options:
        options["id"] = int(options["id"])
    cursor = step.get("cursor")
    if step.get("next"):
        cursor = cursors[step["report"]]
    elif "cursorFrom" in step:
        cursor = cursors[step["cursorFrom"]]
    return options, cursor


def project(step, status, value, rows):
    assert status == step.get("expect", "ok"), (step, status, value)
    result = {"status": status}
    observation = step.get("observe")
    if status != "ok" or observation is None:
        return result
    if observation == "summary":
        result.update(compare_status=value["status"], counts=value["counts"],
                      fast=value["execution"]["fast_path"],
                      fallback=value["execution"]["fast_path_fallback"])
    elif observation == "points":
        result["points"] = value["points"]
    elif observation == "stamp":
        result.update(revision=value["revision"], storage=value["storage"])
    elif observation == "value":
        result["hex"] = value.hex()
    elif observation == "page":
        if "label" in step:
            rows[step["label"]] = value["rows"]
        data = json.dumps(value["rows"], sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()
        result.update(sha256=hashlib.sha256(data).hexdigest(), total=value["total"],
                      continued=value["next"] is not None)
    else:
        raise ValueError(observation)
    return result


def check_rows(case, rows):
    for claim in case.get("equal_rows", ()):
        assert [row for part in claim["parts"] for row in rows[part]] == rows[claim["whole"]], claim


def replay(case, execute):
    rows = {}
    observed = []
    for step in case["steps"]:
        try:
            status, value = "ok", execute(step)
        except Refusal as exc:
            status, value = exc.args[0], None
        observed.append(project(step, status, value, rows))
    check_rows(case, rows)
    return observed


def point_name(fields, key="name"):
    if f"{key}_utf16" in fields:
        return chr(fields[f"{key}_utf16"])
    return fields.get(key)


def replay_cli(exe, case, temp):
    fields = {"on", "toOwner", "token", "observe", "label", "expect", "cli"}
    operations = []
    indices = []
    observed = {}
    for index, step in enumerate(case["steps"]):
        if step.get("cli") is False:
            continue
        op = {key: value for key, value in step.items() if key not in fields}
        op.update(step.get("cli", {}))
        name_fields = op.get("at", {}) if op["op"] == "acquire_view" else op
        key = "point" if op["op"] == "acquire_view" else "name"
        if f"{key}_utf16" in name_fields:
            # The CLI rejects malformed UTF-16 at the JSON boundary, before
            # it starts a session. Probe that separately from the valid script.
            name = point_name(name_fields, key)
            malformed = ({"op": "compare", "from": {"point": name}, "to": "current"}
                         if op["op"] == "acquire_view" else {"op": op["op"], "name": name})
            spec = temp / f"{case['id']}-{index}-malformed.json"
            spec.write_text(json.dumps({"version": 1, "operations": [malformed]}), encoding="utf-8")
            run = subprocess.run([str(exe), "session", str(DATA / case["before"]), "--spec", str(spec)],
                                 capture_output=True, timeout=30)
            assert run.returncode == 1 and not run.stdout and b"spec is not valid JSON" in run.stderr, run
            observed[index] = project(step, "invalid_argument", None, {})
            continue
        # A session opens one owner. Owner generation zero is always foreign.
        for key in ("from", "to", "stamp"):
            if isinstance(op.get(key), dict) and op[key].get("owner") == "other":
                op[key] = dict(op[key], owner="0")
        operations.append(op)
        indices.append(index)
    spec = temp / (case["id"] + ".json")
    spec.write_text(json.dumps({"version": 1, "operations": operations}), encoding="utf-8")
    run = subprocess.run([str(exe), "session", str(DATA / case["before"]), "--spec", str(spec),
                          "--keep-going"], capture_output=True, timeout=30)
    transcript = [json.loads(line) for line in run.stdout.splitlines()]
    assert len(transcript) == len(indices), (case["id"], run.returncode, run.stderr, transcript)
    assert run.returncode == (8 if any("error" in line for line in transcript) else 0), run
    rows = {}
    for index, line in zip(indices, transcript, strict=True):
        status = line["error"]["code"] if "error" in line else "ok"
        observed[index] = project(case["steps"][index], status, line.get("ok"), rows)
    check_rows(case, rows)
    return observed


class NativeReplay:
    """Invoke the DLL's C entry points directly, using the shared ctypes layouts."""

    def __init__(self, library, case):
        names = runpy.run_path(str(ROOT / "packages/python/src/slopifc/_edit_abi.py"))
        self.abi = SimpleNamespace(**names)
        self.lib = c.CDLL(os.fspath(library))
        assert self.abi.configure(self.lib) & (1 << 26)
        self.owners = {}
        self.views = {}
        self.reports = {}
        self.tokens = {}
        self.cursors = {}
        self.receipts = {}
        self.case = case

    def __enter__(self):
        try:
            for owner, fixture in (("main", self.case["before"]), ("other", self.case.get("other"))):
                if fixture:
                    path = os.fsencode(DATA / fixture)
                    self.owners[owner] = self.out("open_path", path, len(path), None)
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        for receipt in self.receipts.values():
            self.fn("release_save")(receipt)
        for report in self.reports.values():
            self.fn("result_release")(report)
        for view in self.views.values():
            self.fn("view_release")(view)
        for token in self.tokens.values():
            self.fn("cancel_release")(token)
        for owner in self.owners.values():
            self.fn("close")(owner)
            self.fn("release")(owner)

    def fn(self, name):
        return getattr(self.lib, "slopifc_native_edit_" + name)

    def check(self, name, *args):
        status = self.fn(name)(*args)
        if status:
            raise Refusal(self.abi.STATUS_NAMES[status])

    def out(self, name, *args):
        out = PTR()
        self.check(name, *args, BYREF(out), None)
        return out

    def read(self, result, *, release=True):
        dto = self.abi.ResultView()
        try:
            self.check("result_view", result, BYREF(dto), c.sizeof(dto))
            return c.string_at(dto.bytes.ptr, dto.bytes.len), bool(dto.final)
        finally:
            if release:
                self.fn("result_release")(result)

    def points(self, owner):
        return json.loads(self.read(self.out("point_list", owner))[0])

    def stamp(self, owner, value):
        stamp_owner = self.owners.get(value.get("owner"), owner)
        return self.abi.ViewStamp(int(self.points(stamp_owner)["owner"]), int(value["revision"]), int(value["storage"]))

    def selector(self, owner, value):
        selector = self.abi.init(self.abi.ViewSelectorV2())
        if isinstance(value, str):
            selector.kind = {"current": 0, "original": 2, "saved": 3}[value]
        elif "view" in value:
            selector.kind, selector.view = 1, self.views[value["view"]].value
        elif (text := point_name(value, "point")) is not None:
            # Pass invalid UTF-8 through to the C ABI so it validates the bytes.
            name = text.encode("utf-8", errors="surrogatepass")
            selector.kind = 5
            selector.point.ptr, selector.point.len = c.cast(c.c_char_p(name), PTR).value, len(name)
            selector._name = name
        elif "at" in value:
            selector = self.selector(owner, value["at"])
        else:
            selector.kind, selector.stamp = 4, self.stamp(owner, value)
        if isinstance(value, dict) and "expected" in value:
            selector.flags, selector.stamp = 1, self.stamp(owner, value["expected"])
        return selector

    def token(self, key):
        if key not in self.tokens:
            out = PTR()
            self.check("cancel_create", BYREF(out))
            self.tokens[key] = out
        return self.tokens[key]

    def compare(self, owner, step):
        first, second = PTR(), PTR()
        right_owner = self.owners[step["toOwner"]] if "toOwner" in step else owner
        left = self.selector(owner, step.get("from", "original"))
        right = self.selector(right_owner, step.get("to", "current"))
        try:
            self.check("view_acquire_pair", owner, BYREF(left), right_owner, BYREF(right), BYREF(first), BYREF(second), None)
        except Refusal:
            assert not first and not second, "acquire_pair leaked a view on refusal"
            raise
        try:
            request = self.abi.CompareRequest(contract_version=1, descriptor_size=c.sizeof(self.abi.CompareRequest),
                                              categories=2**32 - 1)
            options = step.get("request", {})
            request.flags = 2 if options.get("fastPathOff") else 0
            for key, value in options.get("limits", {}).items():
                setattr(request, key, value)
            token = self.token(step["token"]) if "token" in step else None
            report = self.out("compare_views", first, second, BYREF(request), token)
            self.reports[step["as"]] = report
            return json.loads(self.read(report, release=False)[0])
        finally:
            self.fn("view_release")(first)
            self.fn("view_release")(second)

    def page(self, step):
        options, cursor = page_options(step, self.cursors)
        request = self.abi.ComparePage(version=1, descriptor_size=c.sizeof(self.abi.ComparePage),
                                       kind=1 if step.get("page", "entries") == "entries" else 2,
                                       rows=options.get("rows", 0), product=options.get("product", -1),
                                       id=options.get("id", 0))
        for field, choices in PAGE_ENUMS.items():
            setattr(request, "entry_kind" if field == "kind" else field,
                    choices.index(options[field]) if field in options else -1)
        before = self.abi.CompareCursor.from_buffer_copy(bytes.fromhex(cursor)) if cursor else None
        after = self.abi.CompareCursor()
        result = self.out("compare_page", self.reports[step["report"]], BYREF(request),
                          BYREF(before) if before is not None else None, BYREF(after))
        data, final = self.read(result)
        page = json.loads(data)
        assert final == (page["next"] is None)
        assert bytes(after.bytes) == (bytes(64) if final else bytes.fromhex(page["next"]))
        self.cursors[step["report"]] = page["next"]
        return page

    def execute(self, step):
        owner = self.owners[step.get("on", "main")]
        match step["op"]:
            case "set_attribute":
                value = step["value"]["value"].encode()
                wire = struct.pack("<BI", 7, len(value)) + value
                self.fn("result_release")(self.out("set_attribute", owner, int(step["target"]), b"Name", 4,
                                                   1, wire, len(wire), None))
            case "save_buffered":
                result, receipt = PTR(), PTR()
                self.check("save_buffered", owner, None, BYREF(result), BYREF(receipt), None)
                try:
                    if step.get("markSaved"):
                        self.check("mark_saved", owner, receipt, None, None)
                    if "as" in step:
                        self.receipts[step["as"]] = receipt
                        receipt = None
                finally:
                    if receipt is not None:
                        self.fn("release_save")(receipt)
                    self.fn("result_release")(result)
            case "mark_saved":
                self.check("mark_saved", owner, self.receipts[step["receipt"]], None, None)
            case "release_save":
                self.fn("release_save")(self.receipts.pop(step["receipt"]))
            case "retain_point":
                text = point_name(step)
                name = None if text is None else text.encode("utf-8", errors="surrogatepass")
                stamp = self.abi.ViewStamp()
                self.check("point_retain", owner, name, len(name) if name else 0, None, BYREF(stamp), None)
                return {"revision": str(stamp.revision), "storage": str(stamp.storage_generation)}
            case "release_point":
                if "stamp" in step:
                    stamp = self.stamp(owner, step["stamp"])
                    self.check("point_release", owner, BYREF(stamp), None, 0, None)
                else:
                    name = point_name(step).encode("utf-8", errors="surrogatepass")
                    self.check("point_release", owner, None, name, len(name), None)
            case "points":
                return self.points(owner)
            case "undo" | "clear_history":
                self.fn("result_release")(self.out(step["op"], owner, None))
            case "acquire_view":
                spec = self.selector(owner, step.get("at", "current"))
                self.views[step["as"]] = self.out("view_acquire", owner, BYREF(spec))
            case "release_view":
                self.fn("view_release")(self.views.pop(step["view"]))
            case "compare":
                return self.compare(owner, step)
            case "compare_page":
                return self.page(step)
            case "compare_value":
                result = self.out("compare_value", self.reports[step["report"]], PAGE_ENUMS["side"].index(step["side"]),
                                  int(step["id"]), step["attribute"], step["offset"], step["length"])
                return self.read(result)[0]
            case "cancel":
                self.fn("cancel_request")(self.token(step["token"]))
            case "close":
                self.fn("close")(owner)
            case _:
                raise ValueError(step)


def native_recording(library):
    observed = {}
    for case in SCENARIOS:
        with NativeReplay(library, case) as runner:
            try:
                observed[case["id"]] = replay(case, runner.execute)
            except (Refusal, AssertionError) as exc:
                raise AssertionError(case["id"], str(exc)) from exc
    return observed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path)
    parser.add_argument("--record", action="store_true")
    args = parser.parse_args()
    expected = json.loads(EXPECTED.read_bytes())
    actual = native_recording(args.library.resolve())
    if args.record:
        expected["scenarios"] = actual
        EXPECTED.write_text(json.dumps(expected, indent=2) + "\n", encoding="utf-8")
    else:
        assert actual == expected["scenarios"]
        print(f"C3 native replay: {len(actual)} scenarios passed")
