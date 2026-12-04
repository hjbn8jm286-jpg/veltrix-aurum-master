"""LIBER MEMORIAE — 1-Year Physical Commemorative Book Engine (Chapter 11)."""
from __future__ import annotations

from .eligibility import (
    AnniversaryEligibility,
    BindingAttestation,
    ClockTamperError,
    OneYearGateError,
    evaluate_anniversary_eligibility,
    issue_binding_attestation,
    verify_binding_attestation,
)
from .generator import (
    BOOK_TEMPLATES,
    CommemorativeBookDraft,
    LiberMemoriaeEngine,
)
from .renderer import (
    PAGE_SIZES_MM,
    BookPrintExporter,
    calculate_spine_width_mm,
)

__all__ = [
    "AnniversaryEligibility",
    "BOOK_TEMPLATES",
    "BindingAttestation",
    "BookPrintExporter",
    "ClockTamperError",
    "CommemorativeBookDraft",
    "LiberMemoriaeEngine",
    "OneYearGateError",
    "PAGE_SIZES_MM",
    "calculate_spine_width_mm",
    "evaluate_anniversary_eligibility",
    "issue_binding_attestation",
    "verify_binding_attestation",
]
