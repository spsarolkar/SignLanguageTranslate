import json
import unittest
from pathlib import Path
from prepare_malecns import digest,signature
from prepare_visual_patch import reachable,distance

class VisualPatchTests(unittest.TestCase):
    def setUp(self):
        path=Path(__file__).resolve().parents[2]/'SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json'
        self.g=json.loads(path.read_text())
    def test_exact_pinned_patch_and_provenance(self):
        g=self.g
        self.assertEqual(len(g['nodes']),560)
        self.assertEqual(len(g['connectome']),9464)
        self.assertEqual(g['countsByType']['L5'],37)
        self.assertEqual(g['countsByType']['CT1'],1)
        self.assertEqual(g['boundary']['outputIncomingOmittedWeight'],4124)
        self.assertEqual(g['boundary']['outputIncomingRetainedWeight'],9854)
        for key in ['connectome','shuffled']:
            self.assertEqual(digest([n['bodyId'] for n in g['nodes']],g[key]),g[key+'SHA256'])
    def test_controls_preserve_degrees_weights_and_output_reachability(self):
        g=self.g;n=len(g['nodes'])
        self.assertEqual(signature(g['connectome'],n),signature(g['shuffled'],n))
        self.assertNotEqual(g['connectome'],g['shuffled'])
        for key in ['connectome','shuffled']:
            self.assertTrue(set(g['outputIndices'])<=reachable(n,g[key],g['inputIndices']))
    def test_spatial_inputs_and_recorded_column_proxy(self):
        g=self.g
        for i in g['inputIndices']:
            n=g['nodes'][i]
            self.assertIn(n['type'],['L1','L2','L3'])
            self.assertEqual(n['columnMethod'],'assignedOlHex')
            self.assertLessEqual(distance(n['column'],g['center']),g['radius']+g['halo'])
        for i in g['outputIndices']:
            n=g['nodes'][i]
            self.assertIn(n['type'][:2],['T4','T5'])
            self.assertIn('proxy',n['columnMethod'])
            self.assertLessEqual(distance(n['column'],g['center']),g['radius'])
        # CT1 is selected by its actual synapses, not assigned to a fake column.
        ct=next(n for n in g['nodes'] if n['type']=='CT1')
        self.assertIsNone(ct['column'])

if __name__=='__main__':unittest.main()
