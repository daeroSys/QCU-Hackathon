from __future__ import annotations

import base64
import io
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import qrcode
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
    Ed25519PublicKey,
)
from cryptography.hazmat.primitives.serialization import (
    Encoding,
    NoEncryption,
    PrivateFormat,
    PublicFormat,
)

from .config import PROTOCOL_PREFIX, SCHEMA_VERSION

SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
SAFE_HOLDER_RE = re.compile(r"^[A-Za-z0-9_ .-]{1,48}$")


def b64u_encode(raw: bytes) -> str:
    """URL-safe Base64 without '=' padding."""
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def b64u_decode(encoded: str) -> bytes:
    """Strict URL-safe Base64 decode supporting unpadded strings."""
    if not encoded or not isinstance(encoded, str):
        raise ValueError("Empty base64url string")
    if any(ch not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" for ch in encoded):
        raise ValueError("Invalid base64url characters")
    pad_len = (-len(encoded)) % 4
    if pad_len == 3:
        raise ValueError("Invalid base64url length")
    raw = base64.urlsafe_b64decode(encoded + ("=" * pad_len))
    # Ensure canonical round-trip (reject non-canonical trailing bits)
    if b64u_encode(raw) != encoded:
        raise ValueError("Non-canonical base64url encoding")
    return raw


def generate_keypair_raw() -> tuple[bytes, bytes]:
    """Generate a new Ed25519 keypair returning (private_32_bytes, public_32_bytes)."""
    priv = Ed25519PrivateKey.generate()
    priv_bytes = priv.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())
    pub_bytes = priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    return priv_bytes, pub_bytes


def load_or_create_organizer_key(key_path: Path) -> tuple[bytes, str]:
    """Load or create the 32-byte organizer Ed25519 private seed (stored as b64u on disk)."""
    key_path.parent.mkdir(parents=True, exist_ok=True)
    if key_path.exists():
        seed_b64u = key_path.read_text(encoding="utf-8").strip()
        priv_bytes = b64u_decode(seed_b64u)
        if len(priv_bytes) != 32:
            raise ValueError("Invalid organizer private key length")
    else:
        priv_bytes, _ = generate_keypair_raw()
        key_path.write_text(b64u_encode(priv_bytes), encoding="utf-8")
        try:
            os.chmod(key_path, 0o600)
        except OSError:
            pass
    priv = Ed25519PrivateKey.from_private_bytes(priv_bytes)
    pub_bytes = priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    return priv_bytes, b64u_encode(pub_bytes)


def validate_ticket_fields(event_id: str, ticket_id: str, holder_ref: str, issued_at: int) -> None:
    if not SAFE_ID_RE.match(event_id):
        raise ValueError(f"Invalid event_id: {event_id!r}")
    if not SAFE_ID_RE.match(ticket_id):
        raise ValueError(f"Invalid ticket_id: {ticket_id!r}")
    if not SAFE_HOLDER_RE.match(holder_ref):
        raise ValueError(f"Invalid holder_ref: {holder_ref!r}")
    if not isinstance(issued_at, int) or isinstance(issued_at, bool) or issued_at <= 0:
        raise ValueError(f"Invalid issued_at: {issued_at!r}")


def canonical_ticket_string(
    event_id: str,
    ticket_id: str,
    holder_ref: str,
    issued_at: int,
    version: int = SCHEMA_VERSION,
) -> str:
    validate_ticket_fields(event_id, ticket_id, holder_ref, issued_at)
    return f"{PROTOCOL_PREFIX}|TKT|{version}|{event_id}|{ticket_id}|{holder_ref}|{issued_at}"


def sign_bytes_ed25519(priv_bytes: bytes, message: bytes) -> str:
    priv = Ed25519PrivateKey.from_private_bytes(priv_bytes)
    sig = priv.sign(message)
    return b64u_encode(sig)


def verify_bytes_ed25519(pub_b64u: str, message: bytes, sig_b64u: str) -> bool:
    try:
        pub_bytes = b64u_decode(pub_b64u)
        sig_bytes = b64u_decode(sig_b64u)
        if len(pub_bytes) != 32 or len(sig_bytes) != 64:
            return False
        pub = Ed25519PublicKey.from_public_bytes(pub_bytes)
        pub.verify(sig_bytes, message)
        return True
    except (ValueError, InvalidSignature):
        return False


def create_signed_ticket(
    priv_bytes: bytes,
    event_id: str,
    ticket_id: str,
    holder_ref: str,
    issued_at: int,
) -> str:
    canonical = canonical_ticket_string(event_id, ticket_id, holder_ref, issued_at)
    sig_b64u = sign_bytes_ed25519(priv_bytes, canonical.encode("utf-8"))
    return f"{canonical}|{sig_b64u}"


@dataclass(frozen=True)
class ParsedTicket:
    version: int
    event_id: str
    ticket_id: str
    holder_ref: str
    issued_at: int
    signature_b64u: str
    canonical_payload: str


@dataclass(frozen=True)
class TicketCheckResult:
    valid: bool
    outcome: str
    reason: str
    ticket: ParsedTicket | None = None


def parse_and_verify_ticket(
    qr_payload: str,
    organizer_pub_b64u: str,
    expected_event_id: str | None = None,
) -> TicketCheckResult:
    """Deterministically parse and cryptographically verify an AIRGATE ticket QR string."""
    if not qr_payload or not isinstance(qr_payload, str) or "\n" in qr_payload or "\r" in qr_payload:
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_FORMAT",
            reason="Empty or multiline QR payload.",
        )

    parts = qr_payload.split("|")
    if len(parts) != 8:
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_FORMAT",
            reason=f"Expected 8 pipe-delimited fields, got {len(parts)}.",
        )

    prefix, kind, ver_str, event_id, ticket_id, holder_ref, issued_str, sig_b64u = parts
    if prefix != PROTOCOL_PREFIX or kind != "TKT":
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_FORMAT",
            reason="Unrecognized QR protocol prefix or payload type.",
        )

    if ver_str != str(SCHEMA_VERSION):
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_FORMAT",
            reason=f"Unsupported ticket schema version: {ver_str}.",
        )

    try:
        issued_at = int(issued_str)
        if str(issued_at) != issued_str:
            raise ValueError("Leading zeros or non-canonical integer")
        validate_ticket_fields(event_id, ticket_id, holder_ref, issued_at)
        sig_raw = b64u_decode(sig_b64u)
        if len(sig_raw) != 64:
            raise ValueError("Signature must decode to 64 bytes")
    except ValueError as exc:
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_FORMAT",
            reason=f"Malformed ticket field: {exc}",
        )

    canonical = f"{prefix}|{kind}|{ver_str}|{event_id}|{ticket_id}|{holder_ref}|{issued_str}"
    parsed = ParsedTicket(
        version=SCHEMA_VERSION,
        event_id=event_id,
        ticket_id=ticket_id,
        holder_ref=holder_ref,
        issued_at=issued_at,
        signature_b64u=sig_b64u,
        canonical_payload=canonical,
    )

    if not verify_bytes_ed25519(organizer_pub_b64u, canonical.encode("utf-8"), sig_b64u):
        return TicketCheckResult(
            valid=False,
            outcome="INVALID_SIGNATURE",
            reason="Ed25519 signature verification failed. Ticket payload or signature was modified.",
            ticket=parsed,
        )

    if expected_event_id and event_id != expected_event_id:
        return TicketCheckResult(
            valid=False,
            outcome="WRONG_EVENT",
            reason=f"Ticket is signed for event '{event_id}', but active event is '{expected_event_id}'.",
            ticket=parsed,
        )

    return TicketCheckResult(
        valid=True,
        outcome="CRYPTO_VALID",
        reason="Authentic Ed25519 ticket signature verified.",
        ticket=parsed,
    )


def canonical_record_string(
    record_id: str,
    event_id: str,
    ticket_id: str,
    origin_device_id: str,
    scanned_at_ms: int,
    status: str,
    version: int = SCHEMA_VERSION,
) -> str:
    return (
        f"{PROTOCOL_PREFIX}|REC|{version}|{record_id}|{event_id}|"
        f"{ticket_id}|{origin_device_id}|{scanned_at_ms}|{status}"
    )


def canonical_sync_batch_string(
    event_id: str,
    batch_id: str,
    export_device_id: str,
    exported_at_ms: int,
    records: list[dict[str, Any]],
    version: int = SCHEMA_VERSION,
) -> str:
    encoded_records = ",".join(
        f"{r['id']}:{r['tk']}:{r['od']}:{r['ts']}:{r['st']}:{r['sg']}"
        for r in records
    )
    return (
        f"{PROTOCOL_PREFIX}|SYN|{version}|{event_id}|{batch_id}|"
        f"{export_device_id}|{exported_at_ms}|{encoded_records}"
    )


def generate_qr_png_data_uri(payload: str) -> str:
    """Render a crisp local PNG data URI for a QR payload without external dependencies."""
    qr = qrcode.QRCode(
        version=None,
        error_correction=qrcode.constants.ERROR_CORRECT_M,
        box_size=7,
        border=2,
    )
    qr.add_data(payload)
    qr.make(fit=True)
    img = qr.make_image(fill_color="black", back_color="white")
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")
    return f"data:image/png;base64,{b64}"
