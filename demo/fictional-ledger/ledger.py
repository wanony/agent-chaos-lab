"""Small, fictional invoice ledger calculations."""


def compute_subtotal(items):
    """Sum item amounts in cents."""
    return sum(quantity * unit_cents for quantity, unit_cents in items)


def compute_fee(subtotal_cents, fee_bps):
    """Compute a fee in basis points, rounded to the nearest cent."""
    return (subtotal_cents * fee_bps + 5000) // 10000


def compute_total(items, fee_bps):
    subtotal = compute_subtotal(items)
    return subtotal + compute_fee(subtotal, fee_bps)


def balance_entries(entries):
    """Return whether signed cent entries net to zero."""
    return sum(entries) == 0
