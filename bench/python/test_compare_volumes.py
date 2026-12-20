import unittest

import numpy as np

from compare_volumes import aggregate, measure


class VolumeTests(unittest.TestCase):
    vertices = np.array([[0., 0., 0.], [1., 0., 0.], [0., 1., 0.], [0., 0., 1.]])
    faces = np.array([[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]])

    def test_reversed_face(self):
        faces = self.faces.copy()
        faces[3] = faces[3, ::-1]
        original = faces.copy()
        anchor = np.full(3, 1e6)
        result = measure(self.vertices + anchor, faces, anchor)
        self.assertAlmostEqual(result["signed_m3"], -1 / 6)
        self.assertEqual(result["winding_conflicts"], 3)
        self.assertAlmostEqual(result["gross_m3"], 1 / 6)
        np.testing.assert_array_equal(faces, original)

    def test_disconnected_and_touching(self):
        triangles = np.vstack((self.faces, self.faces[:, ::-1] + 4))
        result = measure(np.vstack((self.vertices, self.vertices + 5)), triangles, np.zeros(3))
        self.assertEqual(result["components"], 2)
        self.assertAlmostEqual(result["signed_m3"], 0)
        self.assertAlmostEqual(result["gross_m3"], 1 / 3)
        parts = [(self.vertices, self.faces), (-self.vertices, self.faces)]
        self.assertAlmostEqual(aggregate(parts, np.zeros(3))["gross_m3"], 1 / 3)

    def test_incomplete_part_prevents_total(self):
        part = self.vertices, self.faces
        for invalid in [self.faces[:-1], np.vstack((self.faces, self.faces[0]))]:
            result = aggregate([part, (self.vertices, invalid)], np.zeros(3))
            self.assertIsNone(result["gross_m3"])
            self.assertEqual(result["unmeasurable_parts"], 1)


if __name__ == "__main__":
    unittest.main()
