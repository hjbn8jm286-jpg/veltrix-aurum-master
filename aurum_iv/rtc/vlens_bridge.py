"""V-Lens 1:1 Private RTC Bridge for AURUM IV (Chapter 6).

Reuses V-Lens media capture, WebRTC signaling, device management, echo cancellation,
noise suppression, screen share, and adaptive bitrate controls while strictly blocking:
- Third participants (hard 2-party invariant matching the active 1:1 binding)
- V-Lens meeting host roles, group conferences, AI attendees, auto-transcription, or auto-minutes
- Unconsented call recording (default OFF; requires explicit dual consent + persistent visible banner)
- Dishonest E2EE claims: clearly distinguishes `dtls_srtp_transport_only` vs `sframe_e2ee_verified`
  and reports whether a TURN/SFU relay can decrypt media.
"""
from __future__ import annotations

import secrets
import threading
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Set

from ..crypto import utc_now
from ..sdk_bridge import FORBIDDEN_PRIVACY_READERS, IsolationViolationError

RTC_SDK_VERSION = "vlens-private-rtc-sdk/1.0"

FORBIDDEN_VLENS_FEATURES: Set[str] = {
    "meeting_host",
    "group_meeting",
    "ai_attendee",
    "auto_meeting_minutes",
    "auto_transcription",
    "silent_recording",
    "multi_party_room",
}


class CallSecurityError(IsolationViolationError):
    pass


class CallParticipantError(CallSecurityError):
    pass


@dataclass
class CallSession:
    call_id: str
    relationship_id: str
    caller_vid: str
    callee_vid: str
    call_type: str  # voice | video
    state: str  # ringing | active | reconnecting | ended | rejected
    started_at: str
    answered_at: Optional[str] = None
    ended_at: Optional[str] = None
    muted_vids: Set[str] = field(default_factory=set)
    camera_on_vids: Set[str] = field(default_factory=set)
    camera_facing: Dict[str, str] = field(default_factory=dict)  # front | back
    audio_route: Dict[str, str] = field(default_factory=dict)  # earpiece | speaker | bluetooth
    screen_sharing_vid: Optional[str] = None
    pip_enabled_vids: Set[str] = field(default_factory=set)
    active_device_by_vid: Dict[str, str] = field(default_factory=dict)
    network_quality: str = "good"  # excellent | good | fair | poor
    echo_cancellation: bool = True
    noise_suppression: bool = True
    adaptive_bitrate: bool = True
    # Encryption honesty
    media_topology: str = "p2p_ice"  # p2p_ice | turn_relay | sfu_relay
    sframe_e2ee_enabled: bool = False
    sframe_e2ee_verified: bool = False
    # Recording requires explicit dual consent
    recording_consent_vids: Set[str] = field(default_factory=set)
    recording_active: bool = False
    recording_indicator_visible: bool = False

    @property
    def relay_can_decrypt_media(self) -> bool:
        if self.media_topology == "sfu_relay":
            return not self.sframe_e2ee_verified
        return False  # Direct P2P ICE or TURN UDP/TCP byte relay does not terminate DTLS-SRTP

    @property
    def encryption_posture(self) -> Dict[str, Any]:
        if self.sframe_e2ee_enabled and self.sframe_e2ee_verified:
            label = "sframe_e2ee_verified"
        else:
            label = "dtls_srtp_transport_only"
        return {
            "encryption_mode": label,
            "sframe_e2ee_verified": self.sframe_e2ee_verified,
            "media_topology": self.media_topology,
            "relay_can_decrypt_media": self.relay_can_decrypt_media,
            "honesty_note": (
                "DTLS-SRTP protects hop transport; full application-layer SFrame E2EE is not yet independently audited."
                if not self.sframe_e2ee_verified
                else "Application-layer SFrame E2EE enabled over DTLS-SRTP."
            ),
        }

    def to_dict(self) -> Dict[str, Any]:
        return {
            "sdk_version": RTC_SDK_VERSION,
            "call_id": self.call_id,
            "relationship_id": self.relationship_id,
            "caller_vid": self.caller_vid,
            "callee_vid": self.callee_vid,
            "participants": [self.caller_vid, self.callee_vid],
            "max_participants": 2,
            "call_type": self.call_type,
            "state": self.state,
            "started_at": self.started_at,
            "answered_at": self.answered_at,
            "ended_at": self.ended_at,
            "muted_vids": sorted(self.muted_vids),
            "camera_on_vids": sorted(self.camera_on_vids),
            "camera_facing": dict(self.camera_facing),
            "audio_route": dict(self.audio_route),
            "screen_sharing_vid": self.screen_sharing_vid,
            "pip_enabled_vids": sorted(self.pip_enabled_vids),
            "active_device_by_vid": dict(self.active_device_by_vid),
            "network_quality": self.network_quality,
            "audio_dsp": {
                "echo_cancellation": self.echo_cancellation,
                "noise_suppression": self.noise_suppression,
                "adaptive_bitrate": self.adaptive_bitrate,
            },
            "encryption": self.encryption_posture,
            "recording": {
                "default_enabled": False,
                "dual_consent_required": True,
                "consented_vids": sorted(self.recording_consent_vids),
                "recording_active": self.recording_active,
                "recording_indicator_visible": self.recording_indicator_visible,
            },
            "ai_listening_allowed": False,
            "vlens_meeting_features_stripped": sorted(FORBIDDEN_VLENS_FEATURES),
        }


class VLensPrivateRTCBridge:
    """Reusable 1:1 private RTC engine adapted from V-Lens media/WebRTC capabilities."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._sessions: Dict[str, CallSession] = {}

    @staticmethod
    def assert_feature_allowed(feature_name: str) -> None:
        norm = (feature_name or "").strip().lower()
        if norm in FORBIDDEN_VLENS_FEATURES:
            raise CallSecurityError(
                f"V-Lens meeting feature '{feature_name}' is forbidden inside AURUM IV private 1:1 calls"
            )

    def start_call(
        self,
        *,
        relationship_id: str,
        caller_vid: str,
        callee_vid: str,
        caller_device_id: str,
        call_type: str = "voice",
        media_topology: str = "p2p_ice",
        requested_features: Optional[List[str]] = None,
    ) -> CallSession:
        if call_type not in ("voice", "video"):
            raise ValueError("call_type must be 'voice' or 'video'")
        if media_topology not in ("p2p_ice", "turn_relay", "sfu_relay"):
            raise ValueError("Invalid media_topology")
        if caller_vid == callee_vid:
            raise CallParticipantError("Cannot call self")
        for feat in requested_features or []:
            self.assert_feature_allowed(feat)
        if caller_vid.lower() in FORBIDDEN_PRIVACY_READERS or callee_vid.lower() in FORBIDDEN_PRIVACY_READERS:
            raise CallSecurityError("AI agents and non-human VOS services cannot participate in private calls")

        call_id = "call_" + secrets.token_hex(10)
        sess = CallSession(
            call_id=call_id,
            relationship_id=relationship_id,
            caller_vid=caller_vid,
            callee_vid=callee_vid,
            call_type=call_type,
            state="ringing",
            started_at=utc_now(),
            media_topology=media_topology,
        )
        sess.active_device_by_vid[caller_vid] = caller_device_id
        sess.audio_route[caller_vid] = "speaker" if call_type == "video" else "earpiece"
        if call_type == "video":
            sess.camera_on_vids.add(caller_vid)
            sess.camera_facing[caller_vid] = "front"
        with self._lock:
            self._sessions[call_id] = sess
        return sess

    def _require_member(self, call_id: str, actor_vid: str) -> CallSession:
        with self._lock:
            sess = self._sessions.get(call_id)
        if sess is None:
            raise CallParticipantError("Call session not found")
        if actor_vid.lower() in FORBIDDEN_PRIVACY_READERS:
            raise CallSecurityError(f"Forbidden actor '{actor_vid}' denied access to private call")
        if actor_vid not in (sess.caller_vid, sess.callee_vid):
            raise CallParticipantError("Third party cannot join or control a 1:1 AURUM IV call")
        return sess

    def answer_call(self, *, call_id: str, callee_vid: str, callee_device_id: str) -> CallSession:
        sess = self._require_member(call_id, callee_vid)
        if callee_vid != sess.callee_vid:
            raise CallParticipantError("Only the callee can answer")
        if sess.state != "ringing":
            raise ValueError(f"Cannot answer call in state '{sess.state}'")
        sess.state = "active"
        sess.answered_at = utc_now()
        sess.active_device_by_vid[callee_vid] = callee_device_id
        sess.audio_route[callee_vid] = "speaker" if sess.call_type == "video" else "earpiece"
        if sess.call_type == "video":
            sess.camera_on_vids.add(callee_vid)
            sess.camera_facing[callee_vid] = "front"
        return sess

    def reject_call(self, *, call_id: str, actor_vid: str) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        sess.state = "rejected"
        sess.ended_at = utc_now()
        return sess

    def hangup_call(self, *, call_id: str, actor_vid: str) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        sess.state = "ended"
        sess.ended_at = utc_now()
        sess.recording_active = False
        sess.recording_indicator_visible = False
        sess.screen_sharing_vid = None
        return sess

    def attempt_third_party_join(self, *, call_id: str, intruder_vid: str) -> None:
        self._require_member(call_id, intruder_vid)

    def toggle_mute(self, *, call_id: str, actor_vid: str, muted: bool) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        if muted:
            sess.muted_vids.add(actor_vid)
        else:
            sess.muted_vids.discard(actor_vid)
        return sess

    def switch_media_mode(self, *, call_id: str, actor_vid: str, video_enabled: bool, facing: str = "front") -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        if video_enabled:
            sess.call_type = "video"
            sess.camera_on_vids.add(actor_vid)
            sess.camera_facing[actor_vid] = "back" if facing == "back" else "front"
        else:
            sess.camera_on_vids.discard(actor_vid)
            if not sess.camera_on_vids:
                sess.call_type = "voice"
        return sess

    def set_audio_route(self, *, call_id: str, actor_vid: str, route: str) -> CallSession:
        if route not in ("earpiece", "speaker", "bluetooth"):
            raise ValueError("Audio route must be earpiece, speaker, or bluetooth")
        sess = self._require_member(call_id, actor_vid)
        sess.audio_route[actor_vid] = route
        return sess

    def set_screen_share(self, *, call_id: str, actor_vid: str, active: bool) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        sess.screen_sharing_vid = actor_vid if active else (None if sess.screen_sharing_vid == actor_vid else sess.screen_sharing_vid)
        return sess

    def set_pip(self, *, call_id: str, actor_vid: str, enabled: bool) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        if enabled:
            sess.pip_enabled_vids.add(actor_vid)
        else:
            sess.pip_enabled_vids.discard(actor_vid)
        return sess

    def handoff_to_device(self, *, call_id: str, actor_vid: str, new_device_id: str) -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        if sess.state != "active":
            raise ValueError("Device handoff requires an active call")
        sess.active_device_by_vid[actor_vid] = new_device_id
        return sess

    def handle_network_interruption(self, *, call_id: str, actor_vid: str, recovered: bool, quality: str = "fair") -> CallSession:
        sess = self._require_member(call_id, actor_vid)
        if quality not in ("excellent", "good", "fair", "poor"):
            raise ValueError("Invalid quality")
        sess.network_quality = quality
        if sess.state in ("active", "reconnecting"):
            sess.state = "active" if recovered else "reconnecting"
        return sess

    def set_recording_consent(self, *, call_id: str, actor_vid: str, consent: bool) -> CallSession:
        """Recording activates ONLY when BOTH bound participants explicitly consent."""
        sess = self._require_member(call_id, actor_vid)
        if consent:
            sess.recording_consent_vids.add(actor_vid)
        else:
            sess.recording_consent_vids.discard(actor_vid)
        both = {sess.caller_vid, sess.callee_vid}.issubset(sess.recording_consent_vids)
        sess.recording_active = both and sess.state == "active"
        sess.recording_indicator_visible = sess.recording_active
        return sess

    def get_session(self, *, call_id: str, actor_vid: str) -> CallSession:
        return self._require_member(call_id, actor_vid)
