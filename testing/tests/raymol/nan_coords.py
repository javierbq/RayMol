'''
Testing: atoms with NaN/Inf coordinates (issue #933).

RFD4-Proteina's annotated CIFs write "nan" for atoms without a position. One
such atom used to turn the zoom centroid, and with it the whole camera, into
NaN, so nothing was drawn for any object.

- The CIF reader leaves non-finite atoms out and keeps the rest.
- zoom, center, orient and reset ignore a non-finite atom that got into an
  object some other way (alter_state here).

Runs on a RayMol --testing build:
    pymol -ckqy testing/testing.py --run testing/tests/raymol/nan_coords.py
'''

import math

from pymol import cmd, testing

# One ALA residue. CB has no position at all, O has one infinite coordinate.
CIF_NAN = '''data_nan
loop_
_atom_site.group_PDB
_atom_site.id
_atom_site.type_symbol
_atom_site.label_atom_id
_atom_site.label_comp_id
_atom_site.label_asym_id
_atom_site.label_seq_id
_atom_site.Cartn_x
_atom_site.Cartn_y
_atom_site.Cartn_z
ATOM 1 N N  ALA A 1 10.000 20.000 30.000
ATOM 2 C CA ALA A 1 11.458 20.000 30.000
ATOM 3 C C  ALA A 1 12.009 21.420 30.000
ATOM 4 O O  ALA A 1 11.251 inf    30.000
ATOM 5 C CB ALA A 1 nan    nan    nan
'''

CHEM_COMP_NAN = '''data_XYZ
loop_
_chem_comp_atom.comp_id
_chem_comp_atom.atom_id
_chem_comp_atom.type_symbol
_chem_comp_atom.model_Cartn_x
_chem_comp_atom.model_Cartn_y
_chem_comp_atom.model_Cartn_z
XYZ C1 C 0.000 0.000 0.000
XYZ C2 C 1.500 0.000 0.000
XYZ O1 O nan   nan   nan
'''


def all_finite(values):
    return all(math.isfinite(v) for v in values)


class TestNanCoords(testing.PyMOLTestCase):

    def load_cif(self, text, name):
        with testing.mktemp('.cif') as filename:
            with open(filename, 'w') as handle:
                handle.write(text)
            cmd.load(filename, name)

    def assertViewFinite(self, msg):
        view = cmd.get_view()
        self.assertTrue(all_finite(view), '%s: view %s' % (msg, view))

    def testCifSkipsNonFiniteAtoms(self):
        self.load_cif(CIF_NAN, 'm')
        self.assertEqual(cmd.count_atoms('m'), 3)
        names = []
        cmd.iterate('m', 'names.append(name)', space={'names': names})
        self.assertEqual(sorted(names), ['C', 'CA', 'N'])
        coords = cmd.get_coords('m')
        self.assertTrue(all_finite(coords.flatten().tolist()))

    def testChemCompSkipsNonFiniteAtoms(self):
        self.load_cif(CHEM_COMP_NAN, 'm')
        self.assertEqual(cmd.count_atoms('m'), 2)

    def testLoadKeepsCameraFinite(self):
        cmd.fab('GG', 'other')
        cmd.zoom('other')
        self.load_cif(CIF_NAN, 'm')
        self.assertViewFinite('after load')
        # the loaded object is what got framed
        center = cmd.get_position()
        self.assertArrayEqual(center, [11.0, 20.7, 30.0], delta=1.0)

    def testCameraIgnoresNonFiniteAtom(self):
        cmd.fab('GGG', 'm')
        cmd.fab('AA', 'other')
        cmd.translate([20, 0, 0], 'other')
        expected = cmd.get_extent('m and not (resi 2 and name CA)')

        nan = float('nan')
        cmd.alter_state(1, 'm and resi 2 and name CA', '(x, y, z) = (v, v, v)',
                        space={'v': nan})
        self.assertEqual(
            cmd.count_atoms('m and resi 2 and name CA'), 1)

        self.assertArrayEqual(cmd.get_extent('m'), expected, delta=1e-4)

        for label, action in [
            ('zoom all', lambda: cmd.zoom()),
            ('zoom obj', lambda: cmd.zoom('m')),
            ('zoom complete', lambda: cmd.zoom('m', complete=1)),
            ('zoom state', lambda: cmd.zoom('m', state=1)),
            ('center', lambda: cmd.center('m')),
            ('center state', lambda: cmd.center('m', state=1)),
            ('origin', lambda: cmd.origin('m')),
            ('orient', lambda: cmd.orient('m')),
            ('orient state', lambda: cmd.orient('m', state=1)),
            ('reset', lambda: cmd.reset()),
        ]:
            action()
            self.assertViewFinite(label)

    def testInfiniteAtomDoesNotStretchExtent(self):
        cmd.fab('GGG', 'm')
        expected = cmd.get_extent('m and not (resi 2 and name CA)')
        cmd.alter_state(1, 'm and resi 2 and name CA', 'x = v',
                        space={'v': float('inf')})
        self.assertArrayEqual(cmd.get_extent('m'), expected, delta=1e-4)
        cmd.zoom('m')
        self.assertViewFinite('zoom with an Inf atom')
