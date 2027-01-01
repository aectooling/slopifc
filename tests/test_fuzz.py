"""Exercise the randomized checks against small, deterministic inputs."""
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock, patch


scripts = Path(__file__).resolve().parents[1] / "scripts"
with patch.object(sys, "path", [str(scripts), *sys.path]):
    fuzz = runpy.run_path(str(scripts / "fuzz"))


class FuzzChecks(unittest.TestCase):
    def test_read_error_needs_parse_failure_or_unsupported_schema(self):
        model = Mock()
        for phase, name, expected in [
            ("parse", "invalid_value", True),
            ("bind", "unsupported_schema", True),
            ("bind", "unrelated", False),
            ("validate", "unsupported_schema", False),
        ]:
            model.validate.return_value = {"phase": phase, "diagnostics": [{"name": name}]}
            self.assertEqual(fuzz["read_failure_reported"](model), expected)

    def test_property_must_be_assigned_to_the_requested_project(self):
        text = fuzz["Text"](b"""#1=IFCPROJECT('g',$,'P',$,$,$,$,$,$);
#4=IFCPROPERTYSINGLEVALUE('A',$,IFCLABEL('new 21'),$);
#5=IFCPROPERTYSET('x',$,'P',$,(#4));
#6=IFCRELDEFINESBYPROPERTIES('y',$,$,$,(#1),#5);
#7=IFCPROPERTYSINGLEVALUE('B',$,IFCLABEL('other'),$);
""")
        assigned = fuzz["assigned_properties"]
        self.assertEqual(assigned(text, 1), ["IFCLABEL('new 21')"])
        self.assertEqual(assigned(text, 2), [])
