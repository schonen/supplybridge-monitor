"""Tests de l'Isolation Forest sans base de donnees (necessite numpy et scikit-learn)."""
import random
import unittest

from app.ml import isolation_forest as IF
from app.ml.features import Sample, profile_for, robust_z
from app.ml.rules import rules_for_flow

try:
    import numpy  # noqa: F401
    import sklearn  # noqa: F401
    HAS_SKLEARN = True
except ImportError:
    HAS_SKLEARN = False


class TestGraviteEtSelection(unittest.TestCase):
    def test_gravite(self):
        self.assertEqual(IF.severity_from_score(0.80), "critical")
        self.assertEqual(IF.severity_from_score(0.72), "high")
        self.assertEqual(IF.severity_from_score(0.67), "medium")
        self.assertEqual(IF.severity_from_score(0.63), "low")

    def test_selection_respecte_seuil_et_plafond(self):
        scores = [0.9, 0.8, 0.7, 0.3, 0.2] + [0.1] * 95          # 100 observations
        self.assertEqual(IF.select_anomalies(scores, 0.62, max_fraction=0.05), [0, 1, 2])
        self.assertEqual(IF.select_anomalies(scores, 0.62, max_fraction=0.02), [0, 1])   # plafond : 2
        self.assertEqual(IF.select_anomalies([0.3] * 50, 0.62), [])                       # rien au-dessus du seuil

    def test_seuil_par_profil(self):
        self.assertEqual(IF.score_min_for("export"), 0.62)
        self.assertEqual(IF.score_min_for("transfert"), 0.55)


class TestFeatures(unittest.TestCase):
    def test_profils(self):
        self.assertEqual(profile_for("RF"), "transfert")
        for f in ("FACTURES", "OA_HEADS", "OA_LINES", "FOURNISSEURS", "OPERATEURS"):
            self.assertEqual(profile_for(f), "export")

    def test_robust_z(self):
        col = [10.0] * 49 + [11.0] * 49 + [10.5, 10.5]
        self.assertGreater(robust_z(30.0, col), 10)
        self.assertAlmostEqual(robust_z(10.5, col), 0.0, places=6)
        self.assertEqual(robust_z(5.0, [5.0] * 20), 0.0)         # aucune variation : pas de division par zero

    def test_export_volume_haut_hors_rf(self):
        self.assertIn("export_volume_haut", rules_for_flow("FACTURES"))
        self.assertNotIn("export_volume_haut", rules_for_flow("RF"))


@unittest.skipUnless(HAS_SKLEARN, "scikit-learn non installe")
class TestModele(unittest.TestCase):
    def setUp(self):
        rnd = random.Random(1)
        self.rows = [(rnd.gauss(0, 1), rnd.gauss(0, 1), rnd.gauss(0, 1)) for _ in range(300)]
        self.rows += [(9.0, 0.1, 0.0), (0.0, -8.0, 0.2), (7.0, 7.0, 7.0)]      # 3 valeurs aberrantes (indices 300-302)

    def test_les_aberrantes_ont_les_plus_hauts_scores(self):
        scores = IF.score_samples(self.rows)
        top3 = sorted(range(len(scores)), key=lambda i: -scores[i])[:3]
        self.assertEqual(set(top3), {300, 301, 302})
        self.assertTrue(all(0.0 <= s <= 1.0 for s in scores))

    def test_resultat_reproductible(self):
        self.assertEqual(IF.score_samples(self.rows), IF.score_samples(self.rows))

    def test_explication_designe_la_bonne_mesure(self):
        names = ("a", "b", "c")
        columns = [[r[j] for r in self.rows] for j in range(3)]
        s = Sample("run", "evt", None, names, self.rows[301], {})      # anormal sur la mesure "b"
        self.assertEqual(IF.explain(s, columns, top=1)[0]["mesure"], "b")


if __name__ == "__main__":
    unittest.main()
