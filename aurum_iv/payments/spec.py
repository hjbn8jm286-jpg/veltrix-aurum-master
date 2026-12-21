"""AURUM IV Payment Readiness Specification & Simulated Test Engine (Chapter 13).

HARD COMPLIANCE GUARDRAILS:
- Stage 1 ONLY: interface contracts, red-packet/transfer/split/ledger schemas, idempotency,
  reconciliation, and explicitly labeled `SIMULATED_TEST_ONLY` dry-run testing.
- NEVER executes real money movement or charges.
- NEVER custodies user funds or stores raw bank card numbers / CVVs.
- Strictly separates real fiat currency codes (CNY/USD/EUR) from VTX AI tokens / inference credits.
  Attempting to treat AI tokens or internal credits as fiat currency raises `VTXResourceBoundaryError`.
- Live payment buttons MUST remain disabled until Stage 2 licensed payment partner approval.
"""
from __future__ import annotations

import secrets
import threading
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from typing import Any, Dict, List, Optional, Set

from ..crypto import utc_now
from ..sdk_bridge import IsolationViolationError, PrivacyDomainGuard

PAYMENT_MODE_SIMULATED = "SIMULATED_TEST_ONLY"
ALLOWED_FIAT_CURRENCIES: Set[str] = {"CNY", "USD", "EUR", "GBP", "JPY", "HKD"}
FORBIDDEN_NON_FIAT_UNITS: Set[str] = {
    "AI_TOKEN",
    "TOKEN",
    "VTX",
    "VTX_CREDIT",
    "COMPUTE",
    "INFERENCE_CREDIT",
    "POINTS",
    "MEMBERSHIP_QUOTA",
}


class PaymentComplianceError(ValueError):
    pass


class VTXResourceBoundaryError(IsolationViolationError):
    pass


@dataclass
class SimulatedPaymentRecord:
    tx_id: str
    idempotency_key: str
    relationship_id: str
    kind: str  # red_packet | transfer | payment_request | expense_split
    sender_vid: str
    recipient_vid: str
    currency: str
    amount_minor: int  # integer minor units (e.g. fen / cents)
    status: str  # simulated_pending | simulated_claimed | simulated_refunded | simulated_cancelled
    mode: str
    blessing: str
    cover_style: str
    attached_letter_id: Optional[str]
    scheduled_at: Optional[str]
    created_at: str
    updated_at: str

    def to_dict(self) -> Dict[str, Any]:
        return {
            "tx_id": self.tx_id,
            "idempotency_key": self.idempotency_key,
            "relationship_id": self.relationship_id,
            "kind": self.kind,
            "sender_vid": self.sender_vid,
            "recipient_vid": self.recipient_vid,
            "currency": self.currency,
            "amount_minor": self.amount_minor,
            "amount_display": f"{Decimal(self.amount_minor) / Decimal(100):.2f} {self.currency}",
            "status": self.status,
            "mode": self.mode,
            "real_money_moved": False,
            "funds_custodied_by_aurum": False,
            "blessing": self.blessing,
            "cover_style": self.cover_style,
            "attached_letter_id": self.attached_letter_id,
            "scheduled_at": self.scheduled_at,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
        }


class PaymentReadinessEngine:
    """Stage-1 specification & simulated transaction engine (real transactions hard-disabled)."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._members: Dict[str, Set[str]] = {}
        self._tx_by_id: Dict[str, SimulatedPaymentRecord] = {}
        self._tx_by_idem: Dict[str, str] = {}
        self._ledger: Dict[str, List[Dict[str, Any]]] = {}

    @staticmethod
    def status_banner() -> Dict[str, Any]:
        from .psp import licensed_channel_status

        channel = licensed_channel_status()
        notice = (
            "Payment features are in Stage-1 simulation specification only. No real money transactions are enabled."
            if not channel["licensed_psp_connected"]
            else "持牌收银台已配置。款项由支付机构收取，AURUM 不经手、不保存卡号。未收到验签回调前不算已支付。"
        )
        return {
            "stage": "stage_1_spec_and_simulated_only" if not channel["licensed_psp_connected"] else "stage_2_psp_checkout",
            "mode": PAYMENT_MODE_SIMULATED if not channel["live_charges_enabled"] else "PSP_CHECKOUT",
            "live_payments_enabled": False,
            "licensed_psp_connected": channel["licensed_psp_connected"],
            "live_charges_enabled": channel["live_charges_enabled"],
            "vtx_ai_credits_as_fiat_forbidden": True,
            "ui_notice": notice,
        }

    def register_relationship(self, relationship_id: str, vid_a: str, vid_b: str) -> None:
        with self._lock:
            self._members[relationship_id] = {vid_a, vid_b}

    def _validate_currency_and_amount(self, currency: str, amount_str: str) -> tuple[str, int]:
        cur = (currency or "").strip().upper()
        if cur in FORBIDDEN_NON_FIAT_UNITS:
            raise VTXResourceBoundaryError(
                f"Unit '{currency}' is an AI/compute/credit resource and MUST NOT be treated as real fiat currency"
            )
        if cur not in ALLOWED_FIAT_CURRENCIES:
            raise PaymentComplianceError(f"Unsupported currency '{currency}'")
        try:
            dec = Decimal(str(amount_str))
        except InvalidOperation as exc:
            raise PaymentComplianceError("Invalid decimal amount") from exc
        if dec <= 0 or dec > Decimal("50000.00"):
            raise PaymentComplianceError("Simulated amount must be between 0.01 and 50000.00")
        minor = int((dec * Decimal(100)).to_integral_exact())
        return cur, minor

    def create_simulated_transaction(
        self,
        *,
        relationship_id: str,
        kind: str,
        sender_vid: str,
        recipient_vid: str,
        currency: str,
        amount: str,
        idempotency_key: str,
        blessing: str = "",
        cover_style: str = "classical_gold",
        attached_letter_id: Optional[str] = None,
        scheduled_at: Optional[str] = None,
        live_mode_requested: bool = False,
    ) -> SimulatedPaymentRecord:
        if live_mode_requested:
            raise PaymentComplianceError(
                "Real-money transactions are strictly disabled until Stage 2 licensed PSP approval"
            )
        if kind not in ("red_packet", "transfer", "payment_request", "expense_split"):
            raise PaymentComplianceError(f"Unsupported transaction kind '{kind}'")
        allowed = self._members.get(relationship_id)
        PrivacyDomainGuard.assert_reader_allowed(
            actor="user",
            scope="payments_private",
            relationship_id=relationship_id,
            requester_vid=sender_vid,
            allowed_vids=allowed,
        )
        if not allowed or recipient_vid not in allowed or sender_vid == recipient_vid:
            raise IsolationViolationError("Private payment records are restricted to the two bound participants")
        if not idempotency_key or len(idempotency_key) < 8:
            raise PaymentComplianceError("Idempotency key (>=8 chars) is required to prevent double charges")

        cur, minor = self._validate_currency_and_amount(currency, amount)
        idem_scope = f"{relationship_id}:{sender_vid}:{idempotency_key}"
        with self._lock:
            if idem_scope in self._tx_by_idem:
                # Duplicate-charge prevention: return existing idempotent record.
                return self._tx_by_id[self._tx_by_idem[idem_scope]]
            now = utc_now()
            tx_id = "simtx_" + secrets.token_hex(10)
            rec = SimulatedPaymentRecord(
                tx_id=tx_id,
                idempotency_key=idempotency_key,
                relationship_id=relationship_id,
                kind=kind,
                sender_vid=sender_vid,
                recipient_vid=recipient_vid,
                currency=cur,
                amount_minor=minor,
                status="simulated_pending",
                mode=PAYMENT_MODE_SIMULATED,
                blessing=blessing.strip()[:140],
                cover_style=cover_style,
                attached_letter_id=attached_letter_id,
                scheduled_at=scheduled_at,
                created_at=now,
                updated_at=now,
            )
            self._tx_by_id[tx_id] = rec
            self._tx_by_idem[idem_scope] = tx_id
            return rec

    def claim_or_refund_simulated(
        self,
        *,
        tx_id: str,
        actor_vid: str,
        action: str,  # claim | refund | cancel
    ) -> SimulatedPaymentRecord:
        with self._lock:
            rec = self._tx_by_id.get(tx_id)
            if rec is None:
                raise PaymentComplianceError("Simulated transaction not found")
            if actor_vid not in (rec.sender_vid, rec.recipient_vid):
                raise IsolationViolationError("Not a participant of this transaction")
            if rec.status != "simulated_pending":
                raise PaymentComplianceError(f"Transaction already finalized in state '{rec.status}'")
            if action == "claim":
                if actor_vid != rec.recipient_vid:
                    raise IsolationViolationError("Only recipient can claim simulated red packet/transfer")
                rec.status = "simulated_claimed"
            elif action == "refund":
                rec.status = "simulated_refunded"
            elif action == "cancel":
                if actor_vid != rec.sender_vid:
                    raise IsolationViolationError("Only sender can cancel")
                rec.status = "simulated_cancelled"
            else:
                raise PaymentComplianceError("Action must be claim, refund, or cancel")
            rec.updated_at = utc_now()
            return rec

    def add_shared_ledger_entry(
        self,
        *,
        relationship_id: str,
        payer_vid: str,
        title: str,
        currency: str,
        amount: str,
        split_ratio_payer: float = 0.5,
    ) -> Dict[str, Any]:
        allowed = self._members.get(relationship_id)
        PrivacyDomainGuard.assert_reader_allowed(
            actor="user",
            scope="payments_private",
            relationship_id=relationship_id,
            requester_vid=payer_vid,
            allowed_vids=allowed,
        )
        if not (0.0 <= split_ratio_payer <= 1.0):
            raise PaymentComplianceError("split_ratio_payer must be between 0.0 and 1.0")
        cur, minor = self._validate_currency_and_amount(currency, amount)
        entry = {
            "ledger_id": "ldg_" + secrets.token_hex(8),
            "relationship_id": relationship_id,
            "payer_vid": payer_vid,
            "title": title.strip(),
            "currency": cur,
            "amount_minor": minor,
            "payer_share_minor": int(round(minor * split_ratio_payer)),
            "peer_share_minor": minor - int(round(minor * split_ratio_payer)),
            "mode": PAYMENT_MODE_SIMULATED,
            "created_at": utc_now(),
        }
        with self._lock:
            self._ledger.setdefault(relationship_id, []).append(entry)
        return entry

    def reconcile_ledger(self, *, relationship_id: str, requester_vid: str) -> Dict[str, Any]:
        allowed = self._members.get(relationship_id)
        PrivacyDomainGuard.assert_reader_allowed(
            actor="user",
            scope="payments_private",
            relationship_id=relationship_id,
            requester_vid=requester_vid,
            allowed_vids=allowed,
        )
        entries = list(self._ledger.get(relationship_id, []))
        totals: Dict[str, int] = {}
        for e in entries:
            totals[e["currency"]] = totals.get(e["currency"], 0) + e["amount_minor"]
        return {
            "relationship_id": relationship_id,
            "mode": PAYMENT_MODE_SIMULATED,
            "real_money_moved": False,
            "entry_count": len(entries),
            "totals_minor_by_currency": totals,
            "entries": entries,
        }
