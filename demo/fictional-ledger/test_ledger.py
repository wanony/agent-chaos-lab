import unittest

from ledger import balance_entries, compute_fee, compute_subtotal, compute_total


class LedgerTests(unittest.TestCase):
    def test_subtotal(self):
        self.assertEqual(compute_subtotal([(2, 125), (1, 350)]), 600)

    def test_fee_rounding_in_basis_points(self):
        self.assertEqual(compute_fee(101, 250), 3)
        self.assertEqual(compute_fee(100, 250), 3)

    def test_total(self):
        self.assertEqual(compute_total([(2, 500)], 250), 1025)

    def test_balanced_and_unbalanced_entries(self):
        self.assertTrue(balance_entries([500, -200, -300]))
        self.assertFalse(balance_entries([500, -200]))


if __name__ == "__main__":
    unittest.main()
