"""Tests sans base de donnees : paliers de gravite et perimetre des regles par flux."""
import unittest

from app.ml.rules import retry_severity, rules_for_flow
from app.ml.db import FLOWS


class TestRetrySeverity(unittest.TestCase):
    def test_paliers(self):
        self.assertEqual(retry_severity(11), "low")
        self.assertEqual(retry_severity(14), "low")
        self.assertEqual(retry_severity(15), "medium")
        self.assertEqual(retry_severity(19), "medium")
        self.assertEqual(retry_severity(20), "high")
        self.assertEqual(retry_severity(30), "critical")


class TestPerimetreDesRegles(unittest.TestCase):
    def test_rf_a_toutes_les_regles(self):
        self.assertEqual(set(rules_for_flow("RF")),
                         {"retry_excessif", "run_incomplet", "volume_bas",
                          "degradation_nocturne", "pic_semaine"})

    def test_regles_calibrees_sur_rf_restent_sur_rf(self):
        for flow in FLOWS:
            if flow != "RF":
                self.assertNotIn("degradation_nocturne", rules_for_flow(flow))
                self.assertNotIn("pic_semaine", rules_for_flow(flow))
                self.assertIn("run_incomplet", rules_for_flow(flow))


if __name__ == "__main__":
    unittest.main()
