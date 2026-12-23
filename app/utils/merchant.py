"""Merchant-name normalisation, used for category learning and duplicate detection."""

import re

_UPI_HANDLE = re.compile(r"\S+@\S+")
_LONG_NUMBER = re.compile(r"\d{4,}")
_PREFIX = re.compile(r"^\s*(paid to|payment to|money sent to|sent to|to)\b", re.IGNORECASE)
_NOISE = {"upi", "pos", "imps", "neft", "rtgs", "pvt", "ltd", "limited", "private"}


def merchant_key(name: str | None) -> str | None:
    """Reduce a payee name to a comparable key: 'UPI-SWIGGY LIMITED-x@axl' -> 'swiggy'."""
    if not name:
        return None
    text = _UPI_HANDLE.sub(" ", name.lower())
    text = _LONG_NUMBER.sub(" ", text)
    text = re.sub(r"[-_/.*|:,]+", " ", text)
    text = _PREFIX.sub(" ", text)
    words = [w for w in re.sub(r"[^\w\s]", "", text).split() if w not in _NOISE]
    return " ".join(words)[:100] or None


def similar_merchants(a: str, b: str) -> bool:
    """True when one key's words are all contained in the other's."""
    first, second = set(a.split()), set(b.split())
    return first <= second or second <= first
