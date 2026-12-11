"""Tests des fonctions de calcul : ils ne necessitent pas de base de donnees."""
import unittest

from app.ml.zscore import MIN_ECHANTILLON, mean_std, severity_from_z, zscore


class TestZscore(unittest.TestCase):
    def test_moyenne_et_ecart_type(self):
        values = [1.0, 2.0, 3.0, 4.0, 5.0] * 6          # 30 valeurs, moyenne 3
        m, sd = mean_std(values)
        self.assertAlmostEqual(m, 3.0)
        self.assertAlmostEqual(sd, (60 / 29) ** 0.5)     # ecart-type d'echantillon

    def test_zscore_valeur_connue(self):
        self.assertAlmostEqual(zscore(5.0, 3.0, 1.0), 2.0)
        self.assertAlmostEqual(zscore(1.0, 3.0, 1.0), -2.0)

    def test_echantillon_trop_petit(self):
        self.assertLess(3, MIN_ECHANTILLON)
        self.assertIsNone(mean_std([1.0, 2.0, 3.0]))

    def test_aucune_variation(self):
        self.assertIsNone(mean_std([5.0] * 40))

    def test_severite(self):
        self.assertEqual(severity_from_z(2.6), "low")
        self.assertEqual(severity_from_z(3.2), "medium")
        self.assertEqual(severity_from_z(4.5), "high")
        self.assertEqual(severity_from_z(7.0), "critical")


class TestImports(unittest.TestCase):
    def test_modules_importables_sans_base(self):
        import app.ml.rules      # noqa: F401
        import app.ml.detector   # noqa: F401


if __name__ == "__main__":
    unittest.main()