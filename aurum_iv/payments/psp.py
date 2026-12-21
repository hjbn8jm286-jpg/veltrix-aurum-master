"""Licensed-channel checkout. AURUM never stores card numbers or custodies funds.

Stripe is the wired PSP. Without ``AURUM_STRIPE_SECRET_KEY`` every live charge is refused.
A Checkout Session only means the payer left for the PSP. ``real_money_moved`` stays false
until a webhook signature verifies ``checkout.session.completed`` with ``payment_status=paid``.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, Optional

from .spec import PaymentComplianceError, PaymentReadinessEngine

STRIPE_SESSIONS_URL = "https://api.stripe.com/v1/checkout/sessions"
OpenUrl = Callable[..., Any]


def licensed_channel_status() -> Dict[str, Any]:
    key = os.environ.get("AURUM_STRIPE_SECRET_KEY", "").strip()
    webhook = os.environ.get("AURUM_STRIPE_WEBHOOK_SECRET", "").strip()
    if key.startswith("sk_live_"):
        mode = "stripe_live"
    elif key.startswith("sk_test_"):
        mode = "stripe_test"
    elif key:
        mode = "stripe_unrecognized"
    else:
        mode = "absent"
    return {
        "provider": "stripe" if mode.startswith("stripe_") and mode != "stripe_unrecognized" else None,
        "mode": mode,
        "licensed_psp_connected": mode in ("stripe_test", "stripe_live"),
        "webhook_configured": webhook.startswith("whsec_"),
        "live_charges_enabled": mode == "stripe_live" and webhook.startswith("whsec_"),
        "real_money_moved": False,
        "funds_custodied_by_aurum": False,
        "card_data_stored": False,
    }


def create_licensed_checkout(
    *,
    relationship_id: str,
    sender_vid: str,
    recipient_vid: str,
    currency: str,
    amount: str,
    idempotency_key: str,
    kind: str = "red_packet",
    opener: Optional[OpenUrl] = None,
) -> Dict[str, Any]:
    """Open a PSP checkout. Raises if no licensed key is configured."""
    status = licensed_channel_status()
    if not status["licensed_psp_connected"]:
        raise PaymentComplianceError(
            "持牌通道未接通。配置 AURUM_STRIPE_SECRET_KEY（sk_test_ 或 sk_live_）后才会向 Stripe 下单。"
            "AURUM 不保存卡号、不经手资金。"
        )
    if status["mode"] == "stripe_live" and not status["webhook_configured"]:
        raise PaymentComplianceError(
            "sk_live_ 还需要 AURUM_STRIPE_WEBHOOK_SECRET（whsec_）才能确认收款。未确认前不记为已支付。"
        )
    engine = PaymentReadinessEngine()
    engine.register_relationship(relationship_id, sender_vid, recipient_vid)
    cur, minor = engine._validate_currency_and_amount(currency, amount)
    if kind not in ("red_packet", "transfer", "payment_request", "expense_split"):
        raise PaymentComplianceError(f"Unsupported transaction kind '{kind}'")
    if not idempotency_key or len(idempotency_key) < 8:
        raise PaymentComplianceError("Idempotency key (>=8 chars) is required to prevent double charges")

    success = os.environ.get("AURUM_STRIPE_SUCCESS_URL", "https://example.com/aurum/pay/success")
    cancel = os.environ.get("AURUM_STRIPE_CANCEL_URL", "https://example.com/aurum/pay/cancel")
    form = {
        "mode": "payment",
        "success_url": success,
        "cancel_url": cancel,
        "client_reference_id": idempotency_key,
        "line_items[0][quantity]": "1",
        "line_items[0][price_data][currency]": cur.lower(),
        "line_items[0][price_data][unit_amount]": str(minor),
        "line_items[0][price_data][product_data][name]": f"AURUM IV {kind}",
        "metadata[relationship_id]": relationship_id,
        "metadata[sender_vid]": sender_vid,
        "metadata[recipient_vid]": recipient_vid,
        "metadata[kind]": kind,
    }
    body = urllib.parse.urlencode(form).encode()
    req = urllib.request.Request(
        STRIPE_SESSIONS_URL,
        data=body,
        method="POST",
        headers={
            "Authorization": "Bearer " + os.environ["AURUM_STRIPE_SECRET_KEY"].strip(),
            "Content-Type": "application/x-www-form-urlencoded",
            "Idempotency-Key": idempotency_key,
        },
    )
    open_fn = opener or urllib.request.urlopen
    try:
        with open_fn(req, timeout=20) as resp:
            payload = json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")[:240]
        raise PaymentComplianceError(f"Stripe 拒单：{detail}") from exc
    url = payload.get("url") or ""
    if not url:
        raise PaymentComplianceError("Stripe 没有返回收银台地址")
    return {
        "provider": "stripe",
        "mode": status["mode"],
        "checkout_url": url,
        "session_id": payload.get("id") or "",
        "currency": cur,
        "amount_minor": minor,
        "idempotency_key": idempotency_key,
        "real_money_moved": False,
        "funds_custodied_by_aurum": False,
        "card_data_stored": False,
        "settled_by_psp": False,
    }


def verify_stripe_webhook(payload: bytes, sig_header: str, secret: str) -> Dict[str, Any]:
    """Confirm a Stripe event. AURUM still does not hold the funds."""
    if not secret.startswith("whsec_"):
        raise PaymentComplianceError("webhook secret missing")
    items = [part.strip() for part in sig_header.split(",") if "=" in part]
    parsed = [part.split("=", 1) for part in items]
    timestamps = [v for k, v in parsed if k == "t"]
    signatures = [v for k, v in parsed if k == "v1"]
    if not timestamps or not signatures:
        raise PaymentComplianceError("webhook signature mismatch")
    signed = timestamps[0].encode() + b"." + payload
    expected = hmac.new(secret.encode(), signed, hashlib.sha256).hexdigest()
    if not any(hmac.compare_digest(expected, sig) for sig in signatures):
        raise PaymentComplianceError("webhook signature mismatch")
    event = json.loads(payload.decode())
    obj = (event.get("data") or {}).get("object") or {}
    settled = event.get("type") == "checkout.session.completed" and obj.get("payment_status") == "paid"
    return {
        "verified": True,
        "event_type": event.get("type") or "",
        "settled_by_psp": settled,
        "real_money_moved_by_aurum": False,
        "funds_custodied_by_aurum": False,
    }
