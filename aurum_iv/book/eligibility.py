"""1-Natural-Year Continuous Binding Eligibility & Anti-Clock-Tamper Verification (Chapter 11.2-11.4).

Hard rules:
- Unlock threshold is strictly ONE NATURAL YEAR of continuous valid binding for the SAME relationship.
- Properly handles leap years (e.g., bound on Feb 29 -> 1st anniversary on Mar 1 of non-leap year, or
  calendar anniversary on next leap Feb 29), timezone changes, device replacements, reinstalls,
  and temporary offline periods.
- Resists local clock tampering via signed server binding attestation + trusted reference time check.
- NEVER allows paid/VIP/streak/message-count overrides to unlock early.
- Unbind freezes elapsed time immediately; elapsed time is NEVER transferred to a new binding.
- NEVER blocks ordinary personal data export (Section 11.11).
"""
from __future__ import annotations

import calendar
import hmac
import hashlib
import json
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional


class OneYearGateError(PermissionError):
    pass


class ClockTamperError(OneYearGateError):
    pass


def _parse_utc(ts: str) -> datetime:
    raw = ts.strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    dt = datetime.fromisoformat(raw)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def add_natural_years(dt: datetime, years: int) -> datetime:
    """Compute exact natural-year anniversary in UTC, handling Feb 29 leap-day cleanly.

    Rule for Feb 29 bindings: in a non-leap year, the 1-year milestone is reached at the
    start of Mar 1 at the same UTC time (never early on Feb 28 before a full 365-day year).
    """
    target_year = dt.year + years
    if dt.month == 2 and dt.day == 29 and not calendar.isleap(target_year):
        return dt.replace(year=target_year, month=3, day=1)
    return dt.replace(year=target_year)


@dataclass(frozen=True)
class BindingAttestation:
    relationship_id: str
    vid_a: str
    vid_b: str
    bound_at_utc: str
    status: str  # active | unbound
    unbound_at_utc: Optional[str]
    mac_hex: str

    def to_dict(self) -> Dict[str, Any]:
        return {
            "relationship_id": self.relationship_id,
            "vid_a": self.vid_a,
            "vid_b": self.vid_b,
            "bound_at_utc": self.bound_at_utc,
            "status": self.status,
            "unbound_at_utc": self.unbound_at_utc,
            "mac_hex": self.mac_hex,
        }


def _attestation_payload(
    relationship_id: str,
    vid_a: str,
    vid_b: str,
    bound_at_utc: str,
    status: str,
    unbound_at_utc: Optional[str],
) -> bytes:
    obj = {
        "relationship_id": relationship_id,
        "vid_a": vid_a,
        "vid_b": vid_b,
        "bound_at_utc": bound_at_utc,
        "status": status,
        "unbound_at_utc": unbound_at_utc,
    }
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")


def issue_binding_attestation(
    *,
    signing_key: bytes,
    relationship_id: str,
    vid_a: str,
    vid_b: str,
    bound_at_utc: str,
    status: str = "active",
    unbound_at_utc: Optional[str] = None,
) -> BindingAttestation:
    payload = _attestation_payload(relationship_id, vid_a, vid_b, bound_at_utc, status, unbound_at_utc)
    mac_hex = hmac.new(signing_key, payload, hashlib.sha256).hexdigest()
    return BindingAttestation(
        relationship_id=relationship_id,
        vid_a=vid_a,
        vid_b=vid_b,
        bound_at_utc=bound_at_utc,
        status=status,
        unbound_at_utc=unbound_at_utc,
        mac_hex=mac_hex,
    )


def verify_binding_attestation(attestation: BindingAttestation, signing_key: bytes) -> bool:
    payload = _attestation_payload(
        attestation.relationship_id,
        attestation.vid_a,
        attestation.vid_b,
        attestation.bound_at_utc,
        attestation.status,
        attestation.unbound_at_utc,
    )
    expected = hmac.new(signing_key, payload, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, attestation.mac_hex)


@dataclass(frozen=True)
class AnniversaryEligibility:
    relationship_id: str
    unlocked: bool
    completed_natural_years: int
    available_editions: List[str]
    bound_at_utc: str
    effective_end_utc: str
    next_anniversary_utc: str
    days_remaining_to_first_year: int
    relationship_status: str
    clock_verified: bool
    reason: str
    personal_data_export_allowed: bool = True  # Section 11.11: ALWAYS True

    def to_dict(self) -> Dict[str, Any]:
        return {
            "relationship_id": self.relationship_id,
            "unlocked": self.unlocked,
            "completed_natural_years": self.completed_natural_years,
            "available_editions": self.available_editions,
            "bound_at_utc": self.bound_at_utc,
            "effective_end_utc": self.effective_end_utc,
            "next_anniversary_utc": self.next_anniversary_utc,
            "days_remaining_to_first_year": self.days_remaining_to_first_year,
            "relationship_status": self.relationship_status,
            "clock_verified": self.clock_verified,
            "reason": self.reason,
            "personal_data_export_allowed": True,
            "paid_or_vip_early_unlock_supported": False,
        }


def evaluate_anniversary_eligibility(
    *,
    attestation: BindingAttestation,
    signing_key: bytes,
    trusted_now_utc: str,
    local_clock_utc: Optional[str] = None,
    max_clock_skew_seconds: int = 300,
    test_time_label: Optional[str] = None,
    # Explicitly forbidden bypass flags (if anyone passes True, reject loudly!)
    paid_override: bool = False,
    vip_override: bool = False,
) -> AnniversaryEligibility:
    """Evaluate 1-natural-year unlock strictly against signed binding history + trusted time."""
    if paid_override or vip_override:
        raise OneYearGateError(
            "Early unlock via payment, VIP, streak, or message count is strictly forbidden"
        )
    if not verify_binding_attestation(attestation, signing_key):
        raise ClockTamperError("Binding attestation signature verification failed")

    bound_dt = _parse_utc(attestation.bound_at_utc)
    trusted_dt = _parse_utc(trusted_now_utc)

    # Anti-local-clock-tampering check: if caller supplies a local clock that jumped far ahead
    # of trusted server time, fail closed and refuse to trust local time.
    if local_clock_utc is not None:
        local_dt = _parse_utc(local_clock_utc)
        skew = (local_dt - trusted_dt).total_seconds()
        if skew > max_clock_skew_seconds:
            raise ClockTamperError(
                f"Local clock is {int(skew)}s ahead of trusted time; local clock tampering cannot unlock LIBER MEMORIAE"
            )

    if trusted_dt < bound_dt:
        raise ClockTamperError("Trusted clock precedes binding timestamp")

    # Unbound relationships freeze accumulation permanently at unbound_at_utc.
    if attestation.status == "unbound":
        if not attestation.unbound_at_utc:
            raise OneYearGateError("Unbound relationship missing unbound_at_utc timestamp")
        eff_end = min(trusted_dt, _parse_utc(attestation.unbound_at_utc))
    else:
        eff_end = trusted_dt

    completed = 0
    while add_natural_years(bound_dt, completed + 1) <= eff_end:
        completed += 1
        if completed >= 100:
            break

    first_anniv = add_natural_years(bound_dt, 1)
    next_anniv = add_natural_years(bound_dt, completed + 1)
    unlocked = completed >= 1

    days_remaining = 0
    if not unlocked:
        rem_secs = max(0.0, (first_anniv - eff_end).total_seconds())
        days_remaining = int((rem_secs + 86399) // 86400)

    editions: List[str] = []
    if completed >= 1:
        for y in range(1, completed + 1):
            editions.append(f"year_{y}_anniversary")
        editions.append("custom_unlocked_range")
    if completed >= 2:
        editions.append("multi_year_anthology")
    if completed >= 5:
        editions.append("5th_anniversary_collector")
    if completed >= 10:
        editions.append("10th_anniversary_archival")
    if completed >= 20:
        editions.append("20th_anniversary_heritage")

    if unlocked:
        reason = f"Unlocked: {completed} continuous natural year(s) verified."
    elif attestation.status == "unbound":
        reason = "Locked: relationship unbound before reaching 1 continuous natural year (time accumulation stopped)."
    else:
        reason = f"Locked: {days_remaining} day(s) remaining until 1st natural-year anniversary ({first_anniv.date().isoformat()})."
    if test_time_label:
        reason += f" [TEST_TIME:{test_time_label}]"

    return AnniversaryEligibility(
        relationship_id=attestation.relationship_id,
        unlocked=unlocked,
        completed_natural_years=completed,
        available_editions=editions,
        bound_at_utc=bound_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        effective_end_utc=eff_end.strftime("%Y-%m-%dT%H:%M:%SZ"),
        next_anniversary_utc=next_anniv.strftime("%Y-%m-%dT%H:%M:%SZ"),
        days_remaining_to_first_year=days_remaining,
        relationship_status=attestation.status,
        clock_verified=True,
        reason=reason,
    )
