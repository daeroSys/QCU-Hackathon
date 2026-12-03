from __future__ import annotations

import hashlib
import re
import sqlite3
import threading
import time
import uuid
from pathlib import Path
from typing import Any

from .config import (
    DEFAULT_EVENT_DESCRIPTION,
    DEFAULT_EVENT_ID,
    DEFAULT_EVENT_NAME,
    DEFAULT_EVENT_ORGANIZER,
    DEFAULT_EVENT_VENUE,
)
from .crypto import (
    canonical_record_string,
    canonical_sync_batch_string,
    create_signed_ticket,
    parse_and_verify_ticket,
    verify_bytes_ed25519,
)


class ApiDomainError(Exception):
    """Structured domain error mapped directly to JSON HTTP error responses."""

    def __init__(
        self,
        status_code: int,
        error_code: str,
        message: str,
        details: dict[str, Any] | None = None,
    ) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.error_code = error_code
        self.message = message
        self.details = details or {}


EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]{2,}$")
REQUEST_ID_RE = re.compile(r"^[A-Za-z0-9_.:-]{8,128}$")

SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS events (
    event_id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    organizer TEXT NOT NULL DEFAULT 'College of Computer Studies',
    venue TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    public_key_b64u TEXT NOT NULL,
    registration_open INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    is_active INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS tickets (
    event_id TEXT NOT NULL,
    ticket_id TEXT NOT NULL,
    holder_ref TEXT NOT NULL,
    attendee_name TEXT NOT NULL,
    tier TEXT NOT NULL,
    issued_at INTEGER NOT NULL,
    qr_payload TEXT NOT NULL,
    PRIMARY KEY (event_id, ticket_id),
    FOREIGN KEY (event_id) REFERENCES events(event_id)
);

CREATE TABLE IF NOT EXISTS registrations (
    registration_id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL,
    ticket_id TEXT NOT NULL UNIQUE,
    full_name TEXT NOT NULL,
    email_normalized TEXT NOT NULL,
    organization TEXT NOT NULL DEFAULT '',
    department TEXT NOT NULL DEFAULT '',
    request_id TEXT NOT NULL,
    request_payload_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE (event_id, email_normalized),
    UNIQUE (event_id, request_id),
    FOREIGN KEY (event_id, ticket_id) REFERENCES tickets(event_id, ticket_id)
);

CREATE TABLE IF NOT EXISTS staff_devices (
    device_id TEXT PRIMARY KEY,
    device_name TEXT NOT NULL,
    event_id TEXT NOT NULL,
    public_key_b64u TEXT NOT NULL,
    trusted INTEGER NOT NULL DEFAULT 1,
    registered_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL,
    FOREIGN KEY (event_id) REFERENCES events(event_id)
);

CREATE TABLE IF NOT EXISTS scan_records (
    record_id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL,
    ticket_id TEXT NOT NULL,
    holder_ref TEXT NOT NULL DEFAULT '',
    origin_device_id TEXT NOT NULL,
    submitted_by_device_id TEXT NOT NULL,
    scanned_at_ms INTEGER NOT NULL,
    received_at_ms INTEGER NOT NULL,
    outcome TEXT NOT NULL,
    record_sig_b64u TEXT NOT NULL DEFAULT '',
    source_mode TEXT NOT NULL DEFAULT 'LAN'
);

CREATE INDEX IF NOT EXISTS idx_scan_records_event_ticket
    ON scan_records(event_id, ticket_id);

CREATE TABLE IF NOT EXISTS confirmed_attendance (
    event_id TEXT NOT NULL,
    ticket_id TEXT NOT NULL,
    holder_ref TEXT NOT NULL DEFAULT '',
    winning_record_id TEXT NOT NULL UNIQUE,
    origin_device_id TEXT NOT NULL,
    scanned_at_ms INTEGER NOT NULL,
    confirmed_at_ms INTEGER NOT NULL,
    attendance_state TEXT NOT NULL DEFAULT 'CONFIRMED',
    PRIMARY KEY (event_id, ticket_id),
    FOREIGN KEY (winning_record_id) REFERENCES scan_records(record_id)
);

CREATE TABLE IF NOT EXISTS sync_batches (
    batch_id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL,
    export_device_id TEXT NOT NULL,
    record_count INTEGER NOT NULL,
    conflict_count INTEGER NOT NULL DEFAULT 0,
    batch_sig_b64u TEXT NOT NULL,
    imported_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS anomalies (
    anomaly_id TEXT PRIMARY KEY,
    event_id TEXT NOT NULL,
    anomaly_type TEXT NOT NULL,
    severity TEXT NOT NULL,
    explanation TEXT NOT NULL,
    related_id TEXT NOT NULL,
    source_device_id TEXT NOT NULL,
    recorded_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_anomalies_event_time
    ON anomalies(event_id, recorded_at_ms DESC);
"""


def now_ms() -> int:
    return int(time.time() * 1000)


def now_sec() -> int:
    return int(time.time())


def _collapse_ws(value: str) -> str:
    return " ".join(value.strip().split())


class CentralDatabase:
    """Thread-safe SQLite access layer with atomic BEGIN IMMEDIATE transactions."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=10.0, isolation_level=None)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 5000;")
        return conn

    def _init_schema(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.executescript(SCHEMA_SQL)
                # Ensure non-destructive column migrations if a Phase 1 local DB exists
                cols = {
                    row["name"]
                    for row in conn.execute("PRAGMA table_info(events)").fetchall()
                }
                if "organizer" not in cols:
                    conn.execute(
                        "ALTER TABLE events ADD COLUMN organizer TEXT NOT NULL DEFAULT 'College of Computer Studies';"
                    )
                if "description" not in cols:
                    conn.execute(
                        "ALTER TABLE events ADD COLUMN description TEXT NOT NULL DEFAULT '';"
                    )
                if "registration_open" not in cols:
                    conn.execute(
                        "ALTER TABLE events ADD COLUMN registration_open INTEGER NOT NULL DEFAULT 1;"
                    )
            finally:
                conn.close()

    def ensure_default_event_and_seed(
        self,
        organizer_priv: bytes,
        organizer_pub_b64u: str,
        seed_demo_tickets: bool = True,
    ) -> dict[str, Any]:
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                # Ensure canonical CCS-SUMMIT event exists and is active
                conn.execute(
                    "UPDATE events SET is_active = 0 WHERE event_id != ?",
                    (DEFAULT_EVENT_ID,),
                )
                row = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?",
                    (DEFAULT_EVENT_ID,),
                ).fetchone()
                if row is None:
                    created = now_sec()
                    conn.execute(
                        """
                        INSERT INTO events (
                            event_id, name, organizer, venue, description,
                            public_key_b64u, registration_open, created_at, is_active
                        )
                        VALUES (?, ?, ?, ?, ?, ?, 1, ?, 1)
                        """,
                        (
                            DEFAULT_EVENT_ID,
                            DEFAULT_EVENT_NAME,
                            DEFAULT_EVENT_ORGANIZER,
                            DEFAULT_EVENT_VENUE,
                            DEFAULT_EVENT_DESCRIPTION,
                            organizer_pub_b64u,
                            created,
                        ),
                    )
                else:
                    conn.execute(
                        """
                        UPDATE events
                        SET public_key_b64u = ?, is_active = 1
                        WHERE event_id = ?
                        """,
                        (organizer_pub_b64u, DEFAULT_EVENT_ID),
                    )

                existing_count = conn.execute(
                    "SELECT COUNT(*) AS c FROM tickets WHERE event_id = ?",
                    (DEFAULT_EVENT_ID,),
                ).fetchone()["c"]

                if seed_demo_tickets and existing_count == 0:
                    issued = now_sec()
                    synthetic_walkins = [
                        ("TKT-0001", "WLK-0001", "Alex Rivera (Synthetic)", "VIP"),
                        ("TKT-0002", "WLK-0002", "Samira Santos (Synthetic)", "GENERAL"),
                        ("TKT-0003", "WLK-0003", "Jordan Reyes (Synthetic)", "SPEAKER"),
                    ]
                    for idx, (tid, href, name, tier) in enumerate(synthetic_walkins):
                        qr = create_signed_ticket(
                            organizer_priv, DEFAULT_EVENT_ID, tid, href, issued + idx
                        )
                        conn.execute(
                            """
                            INSERT INTO tickets (event_id, ticket_id, holder_ref, attendee_name, tier, issued_at, qr_payload)
                            VALUES (?, ?, ?, ?, ?, ?, ?)
                            """,
                            (DEFAULT_EVENT_ID, tid, href, name, tier, issued + idx, qr),
                        )

                conn.execute("COMMIT;")
                final_row = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?", (DEFAULT_EVENT_ID,)
                ).fetchone()
                return dict(final_row) if final_row else {}
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()

    def get_active_event(self) -> dict[str, Any]:
        conn = self._connect()
        try:
            row = conn.execute(
                "SELECT * FROM events WHERE is_active = 1 ORDER BY created_at DESC LIMIT 1"
            ).fetchone()
            return dict(row) if row else {}
        finally:
            conn.close()

    def get_public_event_info(self, event_id: str) -> dict[str, Any]:
        conn = self._connect()
        try:
            row = conn.execute(
                "SELECT event_id, name, organizer, venue, description, registration_open FROM events WHERE event_id = ?",
                (event_id,),
            ).fetchone()
            if row is None:
                raise ApiDomainError(
                    status_code=404,
                    error_code="EVENT_NOT_FOUND",
                    message=f"Event '{event_id}' does not exist.",
                )
            return {
                "event_id": row["event_id"],
                "name": row["name"],
                "organizer": row["organizer"],
                "venue": row["venue"],
                "description": row["description"],
                "registration_open": bool(row["registration_open"]),
            }
        finally:
            conn.close()

    def set_registration_open(self, event_id: str, registration_open: bool) -> dict[str, Any]:
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                row = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?", (event_id,)
                ).fetchone()
                if row is None:
                    conn.execute("ROLLBACK;")
                    raise ApiDomainError(
                        status_code=404,
                        error_code="EVENT_NOT_FOUND",
                        message=f"Event '{event_id}' does not exist.",
                    )
                conn.execute(
                    "UPDATE events SET registration_open = ? WHERE event_id = ?",
                    (1 if registration_open else 0, event_id),
                )
                conn.execute("COMMIT;")
            except ApiDomainError:
                raise
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()
        return self.get_public_event_info(event_id)

    def register_participant(
        self,
        organizer_priv: bytes,
        event_id: str,
        full_name: str,
        email: str,
        request_id: str,
        organization: str = "",
        department: str = "",
    ) -> tuple[int, dict[str, Any]]:
        """Transactional, idempotency-protected participant registration and Ed25519 ticket issuance."""
        norm_name = _collapse_ws(full_name)
        norm_email = email.strip().lower()
        norm_org = _collapse_ws(organization)
        norm_dept = _collapse_ws(department)
        clean_req_id = request_id.strip()

        if len(norm_name) < 2 or len(norm_name) > 120:
            raise ApiDomainError(
                status_code=422,
                error_code="VALIDATION_ERROR",
                message="Full name must be between 2 and 120 characters.",
                details={"field": "full_name"},
            )
        if (
            len(norm_email) < 5
            or len(norm_email) > 160
            or not EMAIL_RE.match(norm_email)
        ):
            raise ApiDomainError(
                status_code=422,
                error_code="VALIDATION_ERROR",
                message="Please enter a valid email address.",
                details={"field": "email"},
            )
        if not REQUEST_ID_RE.match(clean_req_id):
            raise ApiDomainError(
                status_code=422,
                error_code="VALIDATION_ERROR",
                message="request_id must be 8–128 characters using letters, digits, '-', '_', '.', or ':'.",
                details={"field": "request_id"},
            )
        if len(norm_org) > 120:
            raise ApiDomainError(
                status_code=422,
                error_code="VALIDATION_ERROR",
                message="Organization must be 120 characters or fewer.",
                details={"field": "organization"},
            )
        if len(norm_dept) > 120:
            raise ApiDomainError(
                status_code=422,
                error_code="VALIDATION_ERROR",
                message="Department must be 120 characters or fewer.",
                details={"field": "department"},
            )

        payload_fingerprint = hashlib.sha256(
            f"{event_id}\n{norm_name}\n{norm_email}\n{norm_org}\n{norm_dept}".encode(
                "utf-8"
            )
        ).hexdigest()

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                ev = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?", (event_id,)
                ).fetchone()
                if ev is None:
                    conn.execute("ROLLBACK;")
                    raise ApiDomainError(
                        status_code=404,
                        error_code="EVENT_NOT_FOUND",
                        message=f"Event '{event_id}' does not exist.",
                    )

                # 1. Idempotency check on (event_id, request_id)
                existing_req = conn.execute(
                    """
                    SELECT r.*, t.qr_payload
                    FROM registrations r
                    JOIN tickets t ON r.event_id = t.event_id AND r.ticket_id = t.ticket_id
                    WHERE r.event_id = ? AND r.request_id = ?
                    """,
                    (event_id, clean_req_id),
                ).fetchone()

                if existing_req is not None:
                    if existing_req["request_payload_hash"] != payload_fingerprint:
                        conn.execute("ROLLBACK;")
                        raise ApiDomainError(
                            status_code=409,
                            error_code="IDEMPOTENCY_KEY_CONFLICT",
                            message="This request_id was already used with different registration data.",
                            details={"field": "request_id"},
                        )
                    conn.execute("COMMIT;")
                    return 200, {
                        "status": "registered",
                        "registration_id": existing_req["registration_id"],
                        "event_id": existing_req["event_id"],
                        "ticket_id": existing_req["ticket_id"],
                        "participant_name": existing_req["full_name"],
                        "ticket_payload": existing_req["qr_payload"],
                    }

                # 2. Check whether registration is open
                if not ev["registration_open"]:
                    conn.execute("ROLLBACK;")
                    raise ApiDomainError(
                        status_code=403,
                        error_code="REGISTRATION_CLOSED",
                        message=f"Registration for '{ev['name']}' is currently closed.",
                    )

                # 3. Single registration per normalized email per event (NO ticket disclosure!)
                existing_email = conn.execute(
                    "SELECT 1 FROM registrations WHERE event_id = ? AND email_normalized = ?",
                    (event_id, norm_email),
                ).fetchone()
                if existing_email is not None:
                    conn.execute("ROLLBACK;")
                    raise ApiDomainError(
                        status_code=409,
                        error_code="EMAIL_ALREADY_REGISTERED",
                        message="A participant with this email address is already registered for this event.",
                        details={"field": "email"},
                    )

                # 4. Allocate unique REG-XXXX and TKT-XXXX inside transaction
                reg_seq = (
                    conn.execute(
                        "SELECT COUNT(*) AS c FROM registrations WHERE event_id = ?",
                        (event_id,),
                    ).fetchone()["c"]
                    + 1
                )
                registration_id = f"REG-{reg_seq:04d}"
                while conn.execute(
                    "SELECT 1 FROM registrations WHERE registration_id = ?",
                    (registration_id,),
                ).fetchone():
                    reg_seq += 1
                    registration_id = f"REG-{reg_seq:04d}"

                tkt_seq = (
                    conn.execute(
                        "SELECT COUNT(*) AS c FROM tickets WHERE event_id = ?",
                        (event_id,),
                    ).fetchone()["c"]
                    + 1
                )
                ticket_id = f"TKT-{tkt_seq:04d}"
                while conn.execute(
                    "SELECT 1 FROM tickets WHERE event_id = ? AND ticket_id = ?",
                    (event_id, ticket_id),
                ).fetchone():
                    tkt_seq += 1
                    ticket_id = f"TKT-{tkt_seq:04d}"

                issued = now_sec()
                # Embed opaque registration_id as holder_ref -> ZERO PII in signed QR payload!
                qr_payload = create_signed_ticket(
                    priv_bytes=organizer_priv,
                    event_id=event_id,
                    ticket_id=ticket_id,
                    holder_ref=registration_id,
                    issued_at=issued,
                )

                conn.execute(
                    """
                    INSERT INTO tickets (event_id, ticket_id, holder_ref, attendee_name, tier, issued_at, qr_payload)
                    VALUES (?, ?, ?, ?, 'PARTICIPANT', ?, ?)
                    """,
                    (event_id, ticket_id, registration_id, norm_name, issued, qr_payload),
                )
                conn.execute(
                    """
                    INSERT INTO registrations (
                        registration_id, event_id, ticket_id, full_name,
                        email_normalized, organization, department,
                        request_id, request_payload_hash, created_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        registration_id,
                        event_id,
                        ticket_id,
                        norm_name,
                        norm_email,
                        norm_org,
                        norm_dept,
                        clean_req_id,
                        payload_fingerprint,
                        issued,
                    ),
                )
                conn.execute("COMMIT;")
                return 201, {
                    "status": "registered",
                    "registration_id": registration_id,
                    "event_id": event_id,
                    "ticket_id": ticket_id,
                    "participant_name": norm_name,
                    "ticket_payload": qr_payload,
                }
            except ApiDomainError:
                raise
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()

    def register_device(
        self,
        device_id: str,
        device_name: str,
        public_key_b64u: str,
        event_id: str,
    ) -> dict[str, Any]:
        ts = now_ms()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                conn.execute(
                    """
                    INSERT INTO staff_devices (device_id, device_name, event_id, public_key_b64u, trusted, registered_at, last_seen_at)
                    VALUES (?, ?, ?, ?, 1, ?, ?)
                    ON CONFLICT(device_id) DO UPDATE SET
                        device_name = excluded.device_name,
                        event_id = excluded.event_id,
                        public_key_b64u = excluded.public_key_b64u,
                        last_seen_at = excluded.last_seen_at
                    """,
                    (device_id, device_name, event_id, public_key_b64u, ts, ts),
                )
                conn.execute("COMMIT;")
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()
        return self.get_provision_bundle(event_id)

    def get_provision_bundle(self, event_id: str | None = None) -> dict[str, Any]:
        conn = self._connect()
        try:
            if event_id:
                ev = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?", (event_id,)
                ).fetchone()
            else:
                ev = conn.execute(
                    "SELECT * FROM events WHERE is_active = 1 ORDER BY created_at DESC LIMIT 1"
                ).fetchone()
            if not ev:
                raise ValueError("No active event configured")
            devices = conn.execute(
                "SELECT device_id, device_name, public_key_b64u, trusted, last_seen_at FROM staff_devices WHERE event_id = ? AND trusted = 1",
                (ev["event_id"],),
            ).fetchall()
            return {
                "event_id": ev["event_id"],
                "event_name": ev["name"],
                "organizer": ev["organizer"],
                "venue": ev["venue"],
                "description": ev["description"],
                "registration_open": bool(ev["registration_open"]),
                "organizer_public_key_b64u": ev["public_key_b64u"],
                "trusted_devices": [dict(d) for d in devices],
            }
        finally:
            conn.close()

    def create_tickets(
        self,
        organizer_priv: bytes,
        event_id: str,
        count: int,
        tier: str = "WALKIN",
        attendee_prefix: str = "Walk-in Guest",
    ) -> list[dict[str, Any]]:
        created_tickets: list[dict[str, Any]] = []
        tier_clean = "".join(ch for ch in tier.upper() if ch.isalnum() or ch in "-_")[:12] or "WLK"
        prefix_code = tier_clean[:3]
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                current_max_row = conn.execute(
                    "SELECT COUNT(*) AS c FROM tickets WHERE event_id = ?",
                    (event_id,),
                ).fetchone()
                start_idx = (current_max_row["c"] if current_max_row else 0) + 1
                issued = now_sec()
                for offset in range(count):
                    seq = start_idx + offset
                    ticket_id = f"TKT-{seq:04d}"
                    while conn.execute(
                        "SELECT 1 FROM tickets WHERE event_id = ? AND ticket_id = ?",
                        (event_id, ticket_id),
                    ).fetchone():
                        seq += 1
                        ticket_id = f"TKT-{seq:04d}"

                    holder_ref = f"{prefix_code}-{seq:04d}"
                    attendee_name = f"{attendee_prefix} #{seq:04d} (Synthetic)"
                    qr_payload = create_signed_ticket(
                        organizer_priv, event_id, ticket_id, holder_ref, issued
                    )
                    conn.execute(
                        """
                        INSERT INTO tickets (event_id, ticket_id, holder_ref, attendee_name, tier, issued_at, qr_payload)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                        (event_id, ticket_id, holder_ref, attendee_name, tier_clean, issued, qr_payload),
                    )
                    created_tickets.append(
                        {
                            "event_id": event_id,
                            "ticket_id": ticket_id,
                            "holder_ref": holder_ref,
                            "attendee_name": attendee_name,
                            "tier": tier_clean,
                            "issued_at": issued,
                            "qr_payload": qr_payload,
                        }
                    )
                conn.execute("COMMIT;")
                return created_tickets
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()

    def list_tickets(self, event_id: str, limit: int = 100) -> list[dict[str, Any]]:
        conn = self._connect()
        try:
            rows = conn.execute(
                """
                SELECT t.*,
                       CASE WHEN ca.ticket_id IS NOT NULL THEN 1 ELSE 0 END AS is_checked_in,
                       ca.origin_device_id AS checked_in_by,
                       ca.confirmed_at_ms
                FROM tickets t
                LEFT JOIN confirmed_attendance ca
                  ON t.event_id = ca.event_id AND t.ticket_id = ca.ticket_id
                WHERE t.event_id = ?
                ORDER BY t.ticket_id DESC
                LIMIT ?
                """,
                (event_id, limit),
            ).fetchall()
            return [dict(r) for r in rows]
        finally:
            conn.close()

    def _insert_anomaly(
        self,
        conn: sqlite3.Connection,
        event_id: str,
        anomaly_type: str,
        severity: str,
        explanation: str,
        related_id: str,
        source_device_id: str,
        recorded_at_ms: int,
    ) -> str:
        anomaly_id = f"ANM-{uuid.uuid4().hex[:12].upper()}"
        conn.execute(
            """
            INSERT INTO anomalies (anomaly_id, event_id, anomaly_type, severity, explanation, related_id, source_device_id, recorded_at_ms)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                anomaly_id,
                event_id,
                anomaly_type,
                severity,
                explanation,
                related_id,
                source_device_id,
                recorded_at_ms,
            ),
        )
        return anomaly_id

    def submit_live_scan(
        self,
        qr_payload: str,
        device_id: str,
        record_id: str | None = None,
        scanned_at_ms: int | None = None,
        record_sig_b64u: str = "",
    ) -> dict[str, Any]:
        """Mode A: Atomic ticket verification, global duplicate check, and confirmed insertion."""
        received_ms = now_ms()
        scan_ms = scanned_at_ms if scanned_at_ms and scanned_at_ms > 0 else received_ms
        rec_id = record_id or f"REC-{uuid.uuid4().hex[:12].upper()}"

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                ev = conn.execute(
                    "SELECT * FROM events WHERE is_active = 1 ORDER BY created_at DESC LIMIT 1"
                ).fetchone()
                if not ev:
                    raise RuntimeError("No active event on server")

                active_event_id = ev["event_id"]
                organizer_pub = ev["public_key_b64u"]

                conn.execute(
                    "UPDATE staff_devices SET last_seen_at = ? WHERE device_id = ?",
                    (received_ms, device_id),
                )

                existing_rec = conn.execute(
                    "SELECT * FROM scan_records WHERE record_id = ?",
                    (rec_id,),
                ).fetchone()
                if existing_rec is not None:
                    conn.execute("COMMIT;")
                    return {
                        "record_id": rec_id,
                        "outcome": existing_rec["outcome"],
                        "event_id": existing_rec["event_id"],
                        "ticket_id": existing_rec["ticket_id"],
                        "holder_ref": existing_rec["holder_ref"],
                        "explanation": "Idempotent replay of already processed scan record.",
                        "idempotent_replay": True,
                        "server_time_ms": received_ms,
                    }

                check = parse_and_verify_ticket(
                    qr_payload=qr_payload,
                    organizer_pub_b64u=organizer_pub,
                    expected_event_id=active_event_id,
                )

                if not check.valid:
                    ticket_id_ref = check.ticket.ticket_id if check.ticket else "UNKNOWN"
                    holder_ref = check.ticket.holder_ref if check.ticket else ""
                    severity_map = {
                        "INVALID_SIGNATURE": "CRITICAL",
                        "WRONG_EVENT": "MEDIUM",
                        "INVALID_FORMAT": "LOW",
                    }
                    conn.execute(
                        """
                        INSERT INTO scan_records (record_id, event_id, ticket_id, holder_ref, origin_device_id, submitted_by_device_id, scanned_at_ms, received_at_ms, outcome, record_sig_b64u, source_mode)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'LAN')
                        """,
                        (
                            rec_id,
                            active_event_id,
                            ticket_id_ref,
                            holder_ref,
                            device_id,
                            device_id,
                            scan_ms,
                            received_ms,
                            check.outcome,
                            record_sig_b64u,
                        ),
                    )
                    self._insert_anomaly(
                        conn=conn,
                        event_id=active_event_id,
                        anomaly_type=check.outcome,
                        severity=severity_map.get(check.outcome, "MEDIUM"),
                        explanation=check.reason,
                        related_id=ticket_id_ref,
                        source_device_id=device_id,
                        recorded_at_ms=received_ms,
                    )
                    conn.execute("COMMIT;")
                    return {
                        "record_id": rec_id,
                        "outcome": check.outcome,
                        "event_id": active_event_id,
                        "ticket_id": ticket_id_ref,
                        "holder_ref": holder_ref,
                        "explanation": check.reason,
                        "idempotent_replay": False,
                        "server_time_ms": received_ms,
                    }

                parsed = check.ticket
                assert parsed is not None

                existing_att = conn.execute(
                    "SELECT * FROM confirmed_attendance WHERE event_id = ? AND ticket_id = ?",
                    (active_event_id, parsed.ticket_id),
                ).fetchone()

                if existing_att is not None:
                    explanation = (
                        f"Ticket {parsed.ticket_id} was already confirmed at gate device "
                        f"'{existing_att['origin_device_id']}'."
                    )
                    conn.execute(
                        """
                        INSERT INTO scan_records (record_id, event_id, ticket_id, holder_ref, origin_device_id, submitted_by_device_id, scanned_at_ms, received_at_ms, outcome, record_sig_b64u, source_mode)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'DUPLICATE_GLOBAL', ?, 'LAN')
                        """,
                        (
                            rec_id,
                            active_event_id,
                            parsed.ticket_id,
                            parsed.holder_ref,
                            device_id,
                            device_id,
                            scan_ms,
                            received_ms,
                            record_sig_b64u,
                        ),
                    )
                    self._insert_anomaly(
                        conn=conn,
                        event_id=active_event_id,
                        anomaly_type="DUPLICATE_GLOBAL",
                        severity="MEDIUM",
                        explanation=explanation,
                        related_id=parsed.ticket_id,
                        source_device_id=device_id,
                        recorded_at_ms=received_ms,
                    )
                    conn.execute("COMMIT;")
                    return {
                        "record_id": rec_id,
                        "outcome": "DUPLICATE_GLOBAL",
                        "event_id": active_event_id,
                        "ticket_id": parsed.ticket_id,
                        "holder_ref": parsed.holder_ref,
                        "first_device_id": existing_att["origin_device_id"],
                        "first_confirmed_at_ms": existing_att["confirmed_at_ms"],
                        "explanation": explanation,
                        "idempotent_replay": False,
                        "server_time_ms": received_ms,
                    }

                conn.execute(
                    """
                    INSERT INTO scan_records (record_id, event_id, ticket_id, holder_ref, origin_device_id, submitted_by_device_id, scanned_at_ms, received_at_ms, outcome, record_sig_b64u, source_mode)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'VALID_CONFIRMED', ?, 'LAN')
                    """,
                    (
                        rec_id,
                        active_event_id,
                        parsed.ticket_id,
                        parsed.holder_ref,
                        device_id,
                        device_id,
                        scan_ms,
                        received_ms,
                        record_sig_b64u,
                    ),
                )
                conn.execute(
                    """
                    INSERT INTO confirmed_attendance (event_id, ticket_id, holder_ref, winning_record_id, origin_device_id, scanned_at_ms, confirmed_at_ms, attendance_state)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 'CONFIRMED')
                    """,
                    (
                        active_event_id,
                        parsed.ticket_id,
                        parsed.holder_ref,
                        rec_id,
                        device_id,
                        scan_ms,
                        received_ms,
                    ),
                )
                conn.execute("COMMIT;")
                return {
                    "record_id": rec_id,
                    "outcome": "VALID_CONFIRMED",
                    "event_id": active_event_id,
                    "ticket_id": parsed.ticket_id,
                    "holder_ref": parsed.holder_ref,
                    "explanation": f"Entry confirmed for {parsed.ticket_id} ({parsed.holder_ref}).",
                    "idempotent_replay": False,
                    "server_time_ms": received_ms,
                }
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()

    def reconcile_batch(
        self,
        event_id: str,
        batch_id: str,
        export_device_id: str,
        exported_at_ms: int,
        records: list[dict[str, Any]],
        batch_sig_b64u: str,
        verify_device_signatures: bool = True,
    ) -> dict[str, Any]:
        """Reconcile offline provisional records or air-gapped peer batches with conflict detection."""
        received_ms = now_ms()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                ev = conn.execute(
                    "SELECT * FROM events WHERE event_id = ?", (event_id,)
                ).fetchone()
                if not ev:
                    conn.execute("ROLLBACK;")
                    return {
                        "accepted": False,
                        "outcome": "WRONG_EVENT",
                        "explanation": f"Unknown event '{event_id}'.",
                        "results": [],
                    }

                existing_batch = conn.execute(
                    "SELECT * FROM sync_batches WHERE batch_id = ?", (batch_id,)
                ).fetchone()
                if existing_batch is not None:
                    self._insert_anomaly(
                        conn=conn,
                        event_id=event_id,
                        anomaly_type="REPLAYED_BATCH",
                        severity="LOW",
                        explanation=f"Sync batch {batch_id} from '{export_device_id}' was already imported; skipped idempotently.",
                        related_id=batch_id,
                        source_device_id=export_device_id,
                        recorded_at_ms=received_ms,
                    )
                    conn.execute("COMMIT;")
                    return {
                        "accepted": True,
                        "idempotent_replay": True,
                        "outcome": "REPLAYED_BATCH",
                        "explanation": f"Batch {batch_id} already processed; zero duplicate entries created.",
                        "results": [],
                    }

                if verify_device_signatures:
                    exporter = conn.execute(
                        "SELECT * FROM staff_devices WHERE device_id = ? AND event_id = ? AND trusted = 1",
                        (export_device_id, event_id),
                    ).fetchone()
                    if exporter is None:
                        self._insert_anomaly(
                            conn=conn,
                            event_id=event_id,
                            anomaly_type="UNTRUSTED_DEVICE",
                            severity="HIGH",
                            explanation=f"Sync batch {batch_id} rejected: exporting device '{export_device_id}' is not a trusted registered device.",
                            related_id=batch_id,
                            source_device_id=export_device_id,
                            recorded_at_ms=received_ms,
                        )
                        conn.execute("COMMIT;")
                        return {
                            "accepted": False,
                            "outcome": "UNTRUSTED_DEVICE",
                            "explanation": f"Device '{export_device_id}' is not registered as trusted.",
                            "results": [],
                        }

                    canonical_batch = canonical_sync_batch_string(
                        event_id=event_id,
                        batch_id=batch_id,
                        export_device_id=export_device_id,
                        exported_at_ms=exported_at_ms,
                        records=records,
                    )
                    if not verify_bytes_ed25519(
                        exporter["public_key_b64u"],
                        canonical_batch.encode("utf-8"),
                        batch_sig_b64u,
                    ):
                        self._insert_anomaly(
                            conn=conn,
                            event_id=event_id,
                            anomaly_type="INVALID_SYNC_SIGNATURE",
                            severity="CRITICAL",
                            explanation=f"Sync batch {batch_id} signature check failed against '{export_device_id}'.",
                            related_id=batch_id,
                            source_device_id=export_device_id,
                            recorded_at_ms=received_ms,
                        )
                        conn.execute("COMMIT;")
                        return {
                            "accepted": False,
                            "outcome": "INVALID_SYNC_SIGNATURE",
                            "explanation": "Batch signature verification failed.",
                            "results": [],
                        }

                results: list[dict[str, Any]] = []
                conflict_count = 0

                for item in records:
                    rec_id = item["id"]
                    ticket_id = item["tk"]
                    origin_dev = item["od"]
                    scanned_ms = int(item["ts"])
                    rec_status = item["st"]
                    rec_sig = item["sg"]
                    holder_ref = item.get("hr", "")

                    already = conn.execute(
                        "SELECT * FROM scan_records WHERE record_id = ?", (rec_id,)
                    ).fetchone()
                    if already is not None:
                        results.append(
                            {
                                "record_id": rec_id,
                                "ticket_id": ticket_id,
                                "outcome": already["outcome"],
                                "deduplicated": True,
                            }
                        )
                        continue

                    if verify_device_signatures:
                        origin_row = conn.execute(
                            "SELECT * FROM staff_devices WHERE device_id = ? AND event_id = ? AND trusted = 1",
                            (origin_dev, event_id),
                        ).fetchone()
                        if origin_row is None:
                            self._insert_anomaly(
                                conn=conn,
                                event_id=event_id,
                                anomaly_type="UNTRUSTED_DEVICE",
                                severity="HIGH",
                                explanation=f"Record {rec_id} originated from untrusted device '{origin_dev}'.",
                                related_id=rec_id,
                                source_device_id=origin_dev,
                                recorded_at_ms=received_ms,
                            )
                            results.append(
                                {
                                    "record_id": rec_id,
                                    "ticket_id": ticket_id,
                                    "outcome": "UNTRUSTED_DEVICE",
                                    "deduplicated": False,
                                }
                            )
                            continue

                        rec_canonical = canonical_record_string(
                            record_id=rec_id,
                            event_id=event_id,
                            ticket_id=ticket_id,
                            origin_device_id=origin_dev,
                            scanned_at_ms=scanned_ms,
                            status=rec_status,
                        )
                        if not verify_bytes_ed25519(
                            origin_row["public_key_b64u"],
                            rec_canonical.encode("utf-8"),
                            rec_sig,
                        ):
                            self._insert_anomaly(
                                conn=conn,
                                event_id=event_id,
                                anomaly_type="INVALID_SYNC_SIGNATURE",
                                severity="CRITICAL",
                                explanation=f"Originating record signature invalid for {rec_id} ({ticket_id}).",
                                related_id=rec_id,
                                source_device_id=origin_dev,
                                recorded_at_ms=received_ms,
                            )
                            results.append(
                                {
                                    "record_id": rec_id,
                                    "ticket_id": ticket_id,
                                    "outcome": "INVALID_SYNC_SIGNATURE",
                                    "deduplicated": False,
                                }
                            )
                            continue

                    existing_att = conn.execute(
                        "SELECT * FROM confirmed_attendance WHERE event_id = ? AND ticket_id = ?",
                        (event_id, ticket_id),
                    ).fetchone()

                    if existing_att is not None:
                        conflict_count += 1
                        explanation = (
                            f"Offline reconciliation conflict on ticket {ticket_id}: "
                            f"provisionally accepted by '{origin_dev}', but already confirmed via "
                            f"'{existing_att['origin_device_id']}' (record {existing_att['winning_record_id']})."
                        )
                        conn.execute(
                            """
                            INSERT INTO scan_records (record_id, event_id, ticket_id, holder_ref, origin_device_id, submitted_by_device_id, scanned_at_ms, received_at_ms, outcome, record_sig_b64u, source_mode)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'SYNC_CONFLICT', ?, 'SYNC')
                            """,
                            (
                                rec_id,
                                event_id,
                                ticket_id,
                                holder_ref,
                                origin_dev,
                                export_device_id,
                                scanned_ms,
                                received_ms,
                                rec_sig,
                            ),
                        )
                        self._insert_anomaly(
                            conn=conn,
                            event_id=event_id,
                            anomaly_type="SYNC_CONFLICT",
                            severity="HIGH",
                            explanation=explanation,
                            related_id=ticket_id,
                            source_device_id=origin_dev,
                            recorded_at_ms=received_ms,
                        )
                        results.append(
                            {
                                "record_id": rec_id,
                                "ticket_id": ticket_id,
                                "outcome": "SYNC_CONFLICT",
                                "winning_device_id": existing_att["origin_device_id"],
                                "deduplicated": False,
                            }
                        )
                    else:
                        conn.execute(
                            """
                            INSERT INTO scan_records (record_id, event_id, ticket_id, holder_ref, origin_device_id, submitted_by_device_id, scanned_at_ms, received_at_ms, outcome, record_sig_b64u, source_mode)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'VALID_CONFIRMED', ?, 'SYNC')
                            """,
                            (
                                rec_id,
                                event_id,
                                ticket_id,
                                holder_ref,
                                origin_dev,
                                export_device_id,
                                scanned_ms,
                                received_ms,
                                rec_sig,
                            ),
                        )
                        conn.execute(
                            """
                            INSERT INTO confirmed_attendance (event_id, ticket_id, holder_ref, winning_record_id, origin_device_id, scanned_at_ms, confirmed_at_ms, attendance_state)
                            VALUES (?, ?, ?, ?, ?, ?, ?, 'CONFIRMED')
                            """,
                            (
                                event_id,
                                ticket_id,
                                holder_ref,
                                rec_id,
                                origin_dev,
                                scanned_ms,
                                received_ms,
                            ),
                        )
                        results.append(
                            {
                                "record_id": rec_id,
                                "ticket_id": ticket_id,
                                "outcome": "VALID_CONFIRMED",
                                "deduplicated": False,
                            }
                        )

                conn.execute(
                    """
                    INSERT INTO sync_batches (batch_id, event_id, export_device_id, record_count, conflict_count, batch_sig_b64u, imported_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        batch_id,
                        event_id,
                        export_device_id,
                        len(records),
                        conflict_count,
                        batch_sig_b64u,
                        received_ms,
                    ),
                )
                conn.execute("COMMIT;")
                return {
                    "accepted": True,
                    "idempotent_replay": False,
                    "outcome": "SYNC_CONFLICT" if conflict_count > 0 else "VALID_CONFIRMED",
                    "conflict_count": conflict_count,
                    "results": results,
                }
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            finally:
                conn.close()

    def get_confirmed_snapshot(self, event_id: str) -> list[dict[str, Any]]:
        conn = self._connect()
        try:
            rows = conn.execute(
                """
                SELECT ticket_id, holder_ref, winning_record_id, origin_device_id, confirmed_at_ms
                FROM confirmed_attendance
                WHERE event_id = ?
                ORDER BY confirmed_at_ms ASC
                """,
                (event_id,),
            ).fetchall()
            return [dict(r) for r in rows]
        finally:
            conn.close()

    def get_dashboard_summary(self, event_id: str) -> dict[str, Any]:
        conn = self._connect()
        try:
            ev = conn.execute(
                "SELECT * FROM events WHERE event_id = ?", (event_id,)
            ).fetchone()
            if ev is None:
                raise ApiDomainError(
                    status_code=404,
                    error_code="EVENT_NOT_FOUND",
                    message=f"Event '{event_id}' does not exist.",
                )

            registered_participants = conn.execute(
                "SELECT COUNT(*) AS c FROM registrations WHERE event_id = ?",
                (event_id,),
            ).fetchone()["c"]
            issued_tickets = conn.execute(
                "SELECT COUNT(*) AS c FROM tickets WHERE event_id = ?", (event_id,)
            ).fetchone()["c"]
            confirmed_attendees = conn.execute(
                "SELECT COUNT(*) AS c FROM confirmed_attendance WHERE event_id = ?",
                (event_id,),
            ).fetchone()["c"]
            synced_from_offline = conn.execute(
                "SELECT COUNT(*) AS c FROM scan_records WHERE event_id = ? AND source_mode = 'SYNC' AND outcome = 'VALID_CONFIRMED'",
                (event_id,),
            ).fetchone()["c"]
            duplicate_attempts = conn.execute(
                "SELECT COUNT(*) AS c FROM scan_records WHERE event_id = ? AND outcome IN ('DUPLICATE_GLOBAL', 'SYNC_CONFLICT')",
                (event_id,),
            ).fetchone()["c"]
            conflict_count = conn.execute(
                "SELECT COUNT(*) AS c FROM scan_records WHERE event_id = ? AND outcome = 'SYNC_CONFLICT'",
                (event_id,),
            ).fetchone()["c"]
            anomaly_count = conn.execute(
                "SELECT COUNT(*) AS c FROM anomalies WHERE event_id = ?", (event_id,)
            ).fetchone()["c"]

            devices = conn.execute(
                "SELECT * FROM staff_devices WHERE event_id = ? ORDER BY last_seen_at DESC",
                (event_id,),
            ).fetchall()
            recent_scans = conn.execute(
                "SELECT * FROM scan_records WHERE event_id = ? ORDER BY received_at_ms DESC LIMIT 25",
                (event_id,),
            ).fetchall()
            recent_anomalies = conn.execute(
                "SELECT * FROM anomalies WHERE event_id = ? ORDER BY recorded_at_ms DESC LIMIT 25",
                (event_id,),
            ).fetchall()

            return {
                "event_info": {
                    "event_id": ev["event_id"],
                    "name": ev["name"],
                    "organizer": ev["organizer"],
                    "venue": ev["venue"],
                    "description": ev["description"],
                    "registration_open": bool(ev["registration_open"]),
                },
                "metrics": {
                    "registered_participants": registered_participants,
                    "issued_tickets": issued_tickets,
                    "walkin_tickets": max(0, issued_tickets - registered_participants),
                    "confirmed_attendees": confirmed_attendees,
                    "reconciled_offline_records": synced_from_offline,
                    "duplicate_attempts": duplicate_attempts,
                    "sync_conflicts": conflict_count,
                    "detected_anomalies": anomaly_count,
                    "registered_devices": len(devices),
                },
                "devices": [dict(d) for d in devices],
                "recent_scans": [dict(s) for s in recent_scans],
                "recent_anomalies": [dict(a) for a in recent_anomalies],
            }
        finally:
            conn.close()
