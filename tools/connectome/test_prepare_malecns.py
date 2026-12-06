import hashlib
import unittest
from prepare_malecns import digest, shuffled_control, signature

class ImporterTests(unittest.TestCase):
    def test_directed_swaps_preserve_each_nodes_degrees_and_outgoing_weights(self):
        edges = sorted([[i, (i + step) % 12, 1 + i * 3 + step] for i in range(12) for step in [1, 3, 5]])
        control, count = shuffled_control(edges)
        self.assertEqual(signature(edges, 12), signature(control, 12))
        self.assertEqual(len({tuple(row[:2]) for row in control}), len(edges))
        self.assertTrue(all(a != b and w > 0 for a,b,w in control))
        self.assertNotEqual(edges, control)
        self.assertGreaterEqual(count, len(edges))
        self.assertEqual((control, count), shuffled_control(edges))
    def test_canonical_cross_language_fingerprint(self):
        self.assertEqual(digest(['11','22'], [[0,1,3]]), hashlib.sha256(b'11,22\n0,1,3\n').hexdigest())
    def test_degenerate_control_rejected(self):
        with self.assertRaises(ValueError): shuffled_control([])
        with self.assertRaises(ValueError): shuffled_control([[0,1,1], [1,0,1]])

if __name__=='__main__': unittest.main()
