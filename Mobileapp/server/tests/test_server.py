from __future__ import annotations

import concurrent.futures
import json
import sys
from pathlib import Path

from fastapi.testclient import TestClient

MOBILEAPP_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(MOBILEAPP_ROOT / "server"))

from app.crypto import (
    b64u_encode,
    canonical_record_string,
    canonical_sync_batch_string,
    generate_keypair_raw,
    parse_and_verify_ticket,
    sign_bytes_ed25519,
)
from app.main import create_app

STAFF_TOKEN = "test-staff-token-2026"
STAFF_HEADERS = {"X-Airgate-Token": STAFF_TOKEN}


def test_shared_vectors_python_verification() -> None:
    vectors_path = MOBILEAPP_ROOT / "shared" / "test-vectors" / "ticket_vectors.json"
    data = json.loads(vectors_path.read_text(encoding="utf-8"))
    org_pub = data["keys"]["organizer_public_key_b64u"]
    active_event = data["active_event_id"]
    assert active_event == "CCS-SUMMIT"

    for vec in data["ticket_vectors"]:
        res = parse_and_verify_ticket(
            qr_payload=vec["qr_payload"],
            organizer_pub_b64u=org_pub,
            expected_event_id=active_event,
        )
        assert res.valid is vec["expected_valid"], f"Failed vector {vec['name']}"
        assert res.outcome == vec["expected_outcome"], f"Wrong outcome on {vec['name']}"


def test_participant_registration_idempotency_privacy_and_auth_boundary(
    tmp_path: Path,
) -> None:
    app = create_app(
        db_path=tmp_path / "reg.db",
        key_path=tmp_path / "org.key",
        web_dir=tmp_path / "nonexistent_web",
        staff_token=STAFF_TOKEN,
        seed_demo_tickets=False,
    )
    client = TestClient(app)

    # 1. Public event lookup (no auth needed)
    ev = client.get("/api/events/CCS-SUMMIT")
    assert ev.status_code == 200
    ev_json = ev.json()
    assert ev_json["event_id"] == "CCS-SUMMIT"
    assert ev_json["name"] == "CCS Summit"
    assert ev_json["organizer"] == "College of Computer Studies"
    assert ev_json["registration_open"] is True

    missing_ev = client.get("/api/events/NO-SUCH-EVENT")
    assert missing_ev.status_code == 404
    assert missing_ev.json()["error_code"] == "EVENT_NOT_FOUND"

    # 2. Server works cleanly even when web/ does not exist yet
    reg_page = client.get("/register/CCS-SUMMIT")
    assert reg_page.status_code == 200
    assert reg_page.json()["status"] == "web_frontend_not_mounted_yet"

    # 3. Protected staff/admin endpoints reject unauthenticated public callers
    for protected_url in (
        "/api/v1/admin/events/CCS-SUMMIT/overview",
        "/api/v1/provision",
        "/api/v1/tickets",
        "/api/v1/attendance/snapshot",
    ):
        unauth = client.get(protected_url)
        assert unauth.status_code == 401
        assert unauth.json()["error_code"] == "UNAUTHORIZED_STAFF"

    unauth_scan = client.post(
        "/api/v1/scans/submit",
        json={"qr_payload": "AG1|TKT|1|X|Y|Z|1|sig", "device_id": "DEV-1"},
    )
    assert unauth_scan.status_code == 401

    # 4. Participant registration -> 201 Created + zero PII in ticket_payload
    reg_body = {
        "full_name": "Juan Dela Cruz",
        "email": "Juan.DelaCruz@Example.com",
        "organization": "Quezon City University",
        "department": "College of Computer Studies",
        "request_id": "req-uuid-11112222-3333",
    }
    r1 = client.post("/api/events/CCS-SUMMIT/registrations", json=reg_body)
    assert r1.status_code == 201
    d1 = r1.json()
    assert d1["status"] == "registered"
    assert d1["registration_id"] == "REG-0001"
    assert d1["event_id"] == "CCS-SUMMIT"
    assert d1["ticket_id"] == "TKT-0001"
    assert d1["participant_name"] == "Juan Dela Cruz"
    ticket_payload = d1["ticket_payload"]
    # Ensure NO PII leaked into signed QR payload
    assert "Juan" not in ticket_payload
    assert "example.com" not in ticket_payload.lower()
    assert "|REG-0001|" in ticket_payload

    # 5. Exact retry with same request_id -> 200 OK, exact same ticket, no inflation
    r1_retry = client.post("/api/events/CCS-SUMMIT/registrations", json=reg_body)
    assert r1_retry.status_code == 200
    assert r1_retry.json() == d1

    # 6. Reuse same request_id with altered participant data -> 409 IDEMPOTENCY_KEY_CONFLICT
    r_conflict = client.post(
        "/api/events/CCS-SUMMIT/registrations",
        json={**reg_body, "full_name": "Different Person"},
    )
    assert r_conflict.status_code == 409
    assert r_conflict.json()["error_code"] == "IDEMPOTENCY_KEY_CONFLICT"

    # 7. Duplicate normalized email with a new request_id -> 409 EMAIL_ALREADY_REGISTERED
    #    MUST NOT disclose TKT-0001, REG-0001, or ticket_payload!
    r_dup_email = client.post(
        "/api/events/CCS-SUMMIT/registrations",
        json={
            "full_name": "Impersonator",
            "email": "  juan.delacruz@example.com  ",
            "request_id": "req-uuid-99998888-7777",
        },
    )
    assert r_dup_email.status_code == 409
    dup_json = r_dup_email.json()
    assert dup_json["error_code"] == "EMAIL_ALREADY_REGISTERED"
    raw_dup_text = json.dumps(dup_json)
    assert "TKT-0001" not in raw_dup_text
    assert "REG-0001" not in raw_dup_text
    assert ticket_payload not in raw_dup_text

    # 8. Registered participant's ticket_payload scans as VALID_CONFIRMED at staff gate!
    scan_ok = client.post(
        "/api/v1/scans/submit",
        headers=STAFF_HEADERS,
        json={"qr_payload": ticket_payload, "device_id": "DEV-GATE-1", "record_id": "REC-REG-1"},
    )
    assert scan_ok.status_code == 200
    assert scan_ok.json()["outcome"] == "VALID_CONFIRMED"

    # 9. Admin closes registration -> subsequent registration returns 403 REGISTRATION_CLOSED
    close_resp = client.post(
        "/api/v1/admin/events/CCS-SUMMIT/registration-status",
        headers=STAFF_HEADERS,
        json={"registration_open": False},
    )
    assert close_resp.status_code == 200
    assert close_resp.json()["registration_open"] is False

    closed_attempt = client.post(
        "/api/events/CCS-SUMMIT/registrations",
        json={
            "full_name": "Late Attendee",
            "email": "late@example.com",
            "request_id": "req-late-00001111",
        },
    )
    assert closed_attempt.status_code == 403
    assert closed_attempt.json()["error_code"] == "REGISTRATION_CLOSED"


def test_web_directory_serving_when_present(tmp_path: Path) -> None:
    mock_web = tmp_path / "mock_web"
    mock_web.mkdir()
    (mock_web / "index.html").write_text("<html><body>CCS Summit Registration</body></html>", encoding="utf-8")
    (mock_web / "app.js").write_text("console.log('ready');", encoding="utf-8")

    app = create_app(
        db_path=tmp_path / "web.db",
        key_path=tmp_path / "org.key",
        web_dir=mock_web,
        staff_token=STAFF_TOKEN,
        seed_demo_tickets=False,
    )
    client = TestClient(app)

    page = client.get("/register/CCS-SUMMIT")
    assert page.status_code == 200
    assert "CCS Summit Registration" in page.text

    js = client.get("/app.js")
    assert js.status_code == 200
    assert "ready" in js.text


def test_atomic_concurrent_duplicates_and_batch_reconciliation(tmp_path: Path) -> None:
    app = create_app(
        db_path=tmp_path / "test.db",
        key_path=tmp_path / "org.key",
        staff_token=STAFF_TOKEN,
        seed_demo_tickets=True,
    )
    client = TestClient(app)

    health = client.get("/api/v1/health").json()
    assert health["status"] == "ok"
    assert health["active_event_id"] == "CCS-SUMMIT"

    gen = client.post(
        "/api/v1/tickets/generate",
        headers=STAFF_HEADERS,
        json={"count": 2, "tier": "VIP"},
    ).json()
    ticket_qr_1 = gen["tickets"][0]["qr_payload"]
    ticket_qr_2 = gen["tickets"][1]["qr_payload"]

    # Concurrent simultaneous scans -> exactly 1 VALID_CONFIRMED
    def worker(idx: int) -> str:
        resp = client.post(
            "/api/v1/scans/submit",
            headers=STAFF_HEADERS,
            json={
                "qr_payload": ticket_qr_1,
                "device_id": f"DEV-RACE-{idx}",
                "record_id": f"REC-RACE-{idx}",
            },
        )
        return resp.json()["outcome"]

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        outcomes = list(pool.map(worker, range(6)))

    assert outcomes.count("VALID_CONFIRMED") == 1
    assert outcomes.count("DUPLICATE_GLOBAL") == 5

    # Offline batch conflict & replay test
    dev_a_priv, dev_a_pub = generate_keypair_raw()
    dev_b_priv, dev_b_pub = generate_keypair_raw()
    client.post(
        "/api/v1/devices/register",
        headers=STAFF_HEADERS,
        json={"device_id": "DEV-A", "device_name": "Gate A", "public_key_b64u": b64u_encode(dev_a_pub)},
    )
    client.post(
        "/api/v1/devices/register",
        headers=STAFF_HEADERS,
        json={"device_id": "DEV-B", "device_name": "Gate B", "public_key_b64u": b64u_encode(dev_b_pub)},
    )

    tkt2_id = gen["tickets"][1]["ticket_id"]
    rec_a_canon = canonical_record_string("REC-A-1", "CCS-SUMMIT", tkt2_id, "DEV-A", 1796263400000, "VALID_PROVISIONAL")
    rec_a = {
        "id": "REC-A-1",
        "tk": tkt2_id,
        "od": "DEV-A",
        "ts": 1796263400000,
        "st": "VALID_PROVISIONAL",
        "sg": sign_bytes_ed25519(dev_a_priv, rec_a_canon.encode("utf-8")),
        "hr": "VIP-001",
    }
    batch_a_canon = canonical_sync_batch_string("CCS-SUMMIT", "BAT-A-1", "DEV-A", 1796263500000, [rec_a])
    resp_a = client.post(
        "/api/v1/sync/reconcile",
        headers=STAFF_HEADERS,
        json={
            "event_id": "CCS-SUMMIT",
            "batch_id": "BAT-A-1",
            "export_device_id": "DEV-A",
            "exported_at_ms": 1796263500000,
            "records": [rec_a],
            "batch_sig_b64u": sign_bytes_ed25519(dev_a_priv, batch_a_canon.encode("utf-8")),
        },
    ).json()
    assert resp_a["accepted"] is True
    assert resp_a["conflict_count"] == 0

    rec_b_canon = canonical_record_string("REC-B-1", "CCS-SUMMIT", tkt2_id, "DEV-B", 1796263390000, "VALID_PROVISIONAL")
    rec_b = {
        "id": "REC-B-1",
        "tk": tkt2_id,
        "od": "DEV-B",
        "ts": 1796263390000,
        "st": "VALID_PROVISIONAL",
        "sg": sign_bytes_ed25519(dev_b_priv, rec_b_canon.encode("utf-8")),
        "hr": "VIP-001",
    }
    batch_b_canon = canonical_sync_batch_string("CCS-SUMMIT", "BAT-B-1", "DEV-B", 1796263600000, [rec_b])
    resp_b = client.post(
        "/api/v1/sync/reconcile",
        headers=STAFF_HEADERS,
        json={
            "event_id": "CCS-SUMMIT",
            "batch_id": "BAT-B-1",
            "export_device_id": "DEV-B",
            "exported_at_ms": 1796263600000,
            "records": [rec_b],
            "batch_sig_b64u": sign_bytes_ed25519(dev_b_priv, batch_b_canon.encode("utf-8")),
        },
    ).json()
    assert resp_b["accepted"] is True
    assert resp_b["conflict_count"] == 1
    assert resp_b["results"][0]["outcome"] == "SYNC_CONFLICT"
    _ = ticket_qr_2
