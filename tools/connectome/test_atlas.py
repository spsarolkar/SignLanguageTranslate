import json
import unittest
from prepare_atlas import parse_swc, simplify, catalogue_rows

class AtlasTests(unittest.TestCase):
    def test_swc_units_parents_and_missing_soma(self):
        nodes = parse_swc('1 3 1000 2000 3000 1 -1\n2 3 2000 2000 3000 1 1\n')
        self.assertEqual(nodes[0][1:4], [8.0,16.0,24.0])
        self.assertEqual(nodes[1][-1], 1)
        rows = catalogue_rows([dict(bodyId=9007199254740993, type='L2', status='Traced', superclass='ol_intrinsic', somaLocation=None)])
        self.assertEqual(rows[0][0], '9007199254740993')
        self.assertIsNone(rows[0][-1])
    def test_invalid_swc_never_emits_fake_geometry(self):
        for text in ['1 3 nan 0 0 1 -1', '1 3 0 0 0 1 2',
                     '1 3 0 0 0 1 -1\n1 3 1 0 0 1 1',
                     '1 3 0 0 0 1 2\n2 3 1 0 0 1 1']:
            with self.subTest(text=text), self.assertRaises(ValueError): parse_swc(text)
    def test_simplification_preserves_branch_and_is_bounded(self):
        nodes=parse_swc('1 3 0 0 0 1 -1\n2 3 100 0 0 1 1\n3 3 200 0 0 1 2\n4 3 300 0 0 1 3\n5 3 200 100 0 1 2\n')
        lines=simplify(nodes,3)
        self.assertLessEqual(len(lines),3)
        self.assertIn([0.0,0.0,0.0,0.8,0.0,0.0],lines)
        self.assertEqual(lines,simplify(nodes,3))

if __name__=='__main__': unittest.main()

class AdjacencyPackTests(unittest.TestCase):
    def test_pack_keeps_directions_and_weights_with_numeric_id_buckets(self):
        from prepare_atlas import adjacency_buckets
        result=adjacency_buckets([(1,2,7),(2,1,3),(1,1,2)],bucket_count=4)
        self.assertEqual(result[1]['1'],[['2',7,'out'],['2',3,'in'],['1',2,'out'],['1',2,'in']])
        self.assertEqual(result[2]['2'],[['1',7,'in'],['1',3,'out']])

class PackBuildSafetyTests(unittest.TestCase):
    def test_reused_work_directory_cannot_duplicate_all_edge_rows(self):
        import tempfile
        from pathlib import Path
        from prepare_atlas import build_adjacency_pack
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);work=root/'work';work.mkdir();(work/'0.tsv').write_text('previous partial generation')
            with self.assertRaisesRegex(ValueError,'fresh work'):
                build_adjacency_pack(root/'unused-source',root/'output',work)
