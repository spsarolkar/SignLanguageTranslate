import copy
import unittest
from prepare_visual_central import select_extension

class VisualCentralTests(unittest.TestCase):
    def setUp(self):
        self.base=dict(nodes=[dict(bodyId='1',type='L1',column=[1,1],columnMethod='assignedOlHex'),dict(bodyId='2',type='T4a',column=None,columnMethod='proxy')],inputIndices=[0],outputIndices=[1],connectome=[[0,1,5]])
        self.annotations={n:dict(bodyId=n,status='Traced',superclass=c,type=t) for n,c,t in [(3,'visual_projection','LC'),(4,'cb_intrinsic','CB'),(5,'motor','MN'),(6,'visual_projection','LC2'),(7,'cb_intrinsic','CB2')]}
        self.edges=[(1,2,5),(2,3,10),(3,4,7),(3,5,100),(2,6,10),(6,7,6)]
    def test_core_and_inputs_retained_with_real_central_path(self):
        selection=select_extension(self.base,self.annotations,self.edges,4)
        self.assertEqual(selection['ids'],[1,2,3,4])
        self.assertEqual(selection['inputs'],[1]);self.assertEqual(selection['outputs'],[4])
        self.assertNotIn(5,selection['ids'])
        self.assertEqual(self.base['outputIndices'],[1])
    def test_ties_are_numeric_and_permutation_independent(self):
        first=select_extension(self.base,self.annotations,self.edges,4)
        self.assertEqual(first,select_extension(copy.deepcopy(self.base),self.annotations,list(reversed(self.edges)),4))
    def test_no_connected_central_readout_fails(self):
        with self.assertRaises(ValueError): select_extension(self.base,self.annotations,[(1,2,5),(2,3,10)],4)
        with self.assertRaises(ValueError): select_extension(self.base,self.annotations,self.edges,3)

if __name__=='__main__':unittest.main()
