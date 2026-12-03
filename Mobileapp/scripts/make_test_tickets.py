"""Generate a local, gitignored QR test-ticket sheet for physical camera testing.

Uses the RUNNING backend's signing service for CCS-SUMMIT tickets. The only locally
signed item is the 'other event' ticket (needs the organizer key; key is never printed).
Output: server/data/test-tickets.html (gitignored).
"""
from __future__ import annotations

import html
import sys
import uuid
from pathlib import Path

import httpx

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "server"))

from app.config import ORGANIZER_KEY_PATH, STAFF_ACCESS_TOKEN  # noqa: E402
from app.crypto import (  # noqa: E402
    create_signed_ticket,
    generate_qr_png_data_uri,
    load_or_create_organizer_key,
)

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8000"
HDR = {"X-Airgate-Token": STAFF_ACCESS_TOKEN}


def main() -> None:
    c = httpx.Client(base_url=BASE, timeout=5)
    ov = c.get("/api/v1/admin/events/CCS-SUMMIT/overview", headers=HDR).json()
    reg_url = ov["registration_url"]

    gen = c.post(
        "/api/v1/tickets/generate",
        headers=HDR,
        json={"count": 9, "tier": "WALKIN", "attendee_prefix": "Test Guest"},
    ).json()["tickets"]

    # One online-registered synthetic participant (exercises the public API)
    suffix = uuid.uuid4().hex[:8]
    reg = c.post(
        "/api/events/CCS-SUMMIT/registrations",
        json={
            "full_name": f"Maria Test {suffix} (Synthetic)",
            "email": f"maria.{suffix}@example.com",
            "organization": "Quezon City University",
            "department": "College of Computer Studies",
            "request_id": f"test-sheet-{suffix}",
        },
    ).json()

    used = gen[0]
    # Pre-consume 'used' ticket at the central server so it is already checked in
    c.post(
        "/api/v1/scans/submit",
        headers=HDR,
        json={"qr_payload": used["qr_payload"], "device_id": "DEV-PREP-DESK"},
    )

    parts = gen[1]["qr_payload"].split("|")
    tampered = "|".join([*parts[:4], "TKT-9999", *parts[5:]])

    priv, _ = load_or_create_organizer_key(ORGANIZER_KEY_PATH)
    other_event = create_signed_ticket(priv, "OTHER-EVENT-2026", "TKT-0001", "REG-0001", 1796263200)
    del priv

    items = [
        ("Registration Link QR (participant browser - NOT a ticket)", reg_url, "info"),
        (f"1. AUTHENTIC unused - online registrant {reg['ticket_id']}", reg["ticket_payload"], "ok"),
        (f"2. PREVIOUSLY USED - {used['ticket_id']} (already checked in)", used["qr_payload"], "warn"),
        (f"3. MODIFIED - {gen[1]['ticket_id']} relabeled TKT-9999", tampered, "bad"),
        ("4. OTHER EVENT - authentic signature, event OTHER-EVENT-2026", other_event, "bad"),
        ("5. INVALID QR - plain text", "HELLO-THIS-IS-NOT-A-TICKET", "bad"),
    ]
    for t in gen[2:]:
        items.append((f"SYNC TEST - authentic {t['ticket_id']}", t["qr_payload"], "ok"))

    colors = {"ok": "#10b981", "warn": "#f59e0b", "bad": "#ef4444", "info": "#3b82f6"}
    cards = "\n".join(
        f'<div class="c" style="border-color:{colors[k]}"><h3>{html.escape(label)}</h3>'
        f'<img src="{generate_qr_png_data_uri(payload)}"/><code>{html.escape(payload[:60])}...</code></div>'
        for label, payload, k in items
    )
    out = REPO / "server" / "data" / "test-tickets.html"
    out.write_text(
        "<!doctype html><meta charset=utf-8><title>AIRGATE test tickets</title><style>"
        "body{font-family:system-ui;background:#0b1120;color:#eee;margin:16px}"
        ".g{display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:14px}"
        ".c{background:#1e293b;border:3px solid;border-radius:12px;padding:12px;text-align:center}"
        "img{width:260px;height:260px;background:#fff;padding:8px;image-rendering:pixelated}"
        "code{display:block;font-size:10px;color:#94a3b8;word-break:break-all}h3{font-size:14px}</style>"
        f"<h1>AIRGATE CCS-SUMMIT Physical Test Sheet</h1><p>Server: {html.escape(BASE)}</p>"
        f'<div class="g">{cards}</div>',
        encoding="utf-8",
    )
    print(f"Wrote {len(items)} QR codes -> {out}")


if __name__ == "__main__":
    main()
