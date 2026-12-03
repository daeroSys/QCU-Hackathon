"""Deterministic cross-language test vector generator for Python <-> Dart verification.

Uses fixed RFC-style deterministic 32-byte test seeds strictly for automated testing.
Real runtime keys are randomly generated in server/data/ and never committed.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "server"))

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

from app.crypto import (
    b64u_decode,
    b64u_encode,
    canonical_record_string,
    canonical_sync_batch_string,
    canonical_ticket_string,
    create_signed_ticket,
    sign_bytes_ed25519,
)


def pub_from_seed(seed: bytes) -> str:
    pub = Ed25519PrivateKey.from_private_bytes(seed).public_key()
    return b64u_encode(pub.public_bytes(Encoding.Raw, PublicFormat.Raw))


def main() -> None:
    organizer_seed = bytes(range(1, 33))  # Deterministic test-only 32-byte seed
    attacker_seed = bytes(range(101, 133))
    staff_a_seed = bytes(range(33, 65))

    organizer_pub = pub_from_seed(organizer_seed)
    attacker_pub = pub_from_seed(attacker_seed)
    staff_a_pub = pub_from_seed(staff_a_seed)

    active_event_id = "CCS-SUMMIT"

    valid_vip = create_signed_ticket(
        organizer_seed, active_event_id, "TKT-0001", "REG-0001", 1796263200
    )
    valid_ga = create_signed_ticket(
        organizer_seed, active_event_id, "TKT-0002", "REG-0002", 1796263260
    )

    # Tampered ticket_id (TKT-0001 -> TKT-9999) keeping original signature
    vip_parts = valid_vip.split("|")
    tampered_ticket_id = "|".join([*vip_parts[:4], "TKT-9999", *vip_parts[5:]])

    # Tampered holder_ref (REG-0002 -> REG-9999) keeping original signature
    ga_parts = valid_ga.split("|")
    tampered_holder = "|".join([*ga_parts[:5], "REG-9999", *ga_parts[6:]])

    # Tampered signature (flip one bit in raw 64-byte signature)
    sig_raw = bytearray(b64u_decode(vip_parts[7]))
    sig_raw[0] ^= 0x01
    tampered_sig = "|".join([*vip_parts[:7], b64u_encode(bytes(sig_raw))])

    # Signed by wrong/forged key
    forged_key_ticket = create_signed_ticket(
        attacker_seed, active_event_id, "TKT-0003", "VIP-999", 1796263300
    )

    # Authentic organizer signature, but issued for a different event
    wrong_event_ticket = create_signed_ticket(
        organizer_seed, "EVT-OTHER-2025", "TKT-0004", "GA-0004", 1796263350
    )

    # Scan record & sync batch cross-language vector
    rec_canonical = canonical_record_string(
        record_id="REC-DEV1-0001",
        event_id=active_event_id,
        ticket_id="TKT-0001",
        origin_device_id="DEV-GATE-A",
        scanned_at_ms=1796263400000,
        status="VALID_PROVISIONAL",
    )
    rec_sig = sign_bytes_ed25519(staff_a_seed, rec_canonical.encode("utf-8"))

    batch_records = [
        {
            "id": "REC-DEV1-0001",
            "tk": "TKT-0001",
            "od": "DEV-GATE-A",
            "ts": 1796263400000,
            "st": "VALID_PROVISIONAL",
            "sg": rec_sig,
        }
    ]
    batch_canonical = canonical_sync_batch_string(
        event_id=active_event_id,
        batch_id="BAT-DEV1-0001",
        export_device_id="DEV-GATE-A",
        exported_at_ms=1796263500000,
        records=batch_records,
    )
    batch_sig = sign_bytes_ed25519(staff_a_seed, batch_canonical.encode("utf-8"))

    vectors = {
        "description": "AIRGATE v1 deterministic cross-language Ed25519 test vectors (TEST ONLY)",
        "active_event_id": active_event_id,
        "keys": {
            "organizer_seed_b64u": b64u_encode(organizer_seed),
            "organizer_public_key_b64u": organizer_pub,
            "attacker_public_key_b64u": attacker_pub,
            "staff_a_seed_b64u": b64u_encode(staff_a_seed),
            "staff_a_public_key_b64u": staff_a_pub,
        },
        "ticket_vectors": [
            {
                "name": "valid_vip_ticket",
                "qr_payload": valid_vip,
                "canonical_payload": canonical_ticket_string(
                    active_event_id, "TKT-0001", "REG-0001", 1796263200
                ),
                "expected_valid": True,
                "expected_outcome": "CRYPTO_VALID",
                "expected_ticket_id": "TKT-0001",
                "expected_holder_ref": "REG-0001",
            },
            {
                "name": "valid_ga_ticket",
                "qr_payload": valid_ga,
                "canonical_payload": canonical_ticket_string(
                    active_event_id, "TKT-0002", "REG-0002", 1796263260
                ),
                "expected_valid": True,
                "expected_outcome": "CRYPTO_VALID",
                "expected_ticket_id": "TKT-0002",
                "expected_holder_ref": "REG-0002",
            },
            {
                "name": "tampered_ticket_id",
                "qr_payload": tampered_ticket_id,
                "expected_valid": False,
                "expected_outcome": "INVALID_SIGNATURE",
            },
            {
                "name": "tampered_holder_tier",
                "qr_payload": tampered_holder,
                "expected_valid": False,
                "expected_outcome": "INVALID_SIGNATURE",
            },
            {
                "name": "tampered_signature_bitflip",
                "qr_payload": tampered_sig,
                "expected_valid": False,
                "expected_outcome": "INVALID_SIGNATURE",
            },
            {
                "name": "forged_untrusted_signer",
                "qr_payload": forged_key_ticket,
                "expected_valid": False,
                "expected_outcome": "INVALID_SIGNATURE",
            },
            {
                "name": "wrong_event_id",
                "qr_payload": wrong_event_ticket,
                "expected_valid": False,
                "expected_outcome": "WRONG_EVENT",
            },
            {
                "name": "invalid_format_random_url",
                "qr_payload": "https://example.com/ticket/12345",
                "expected_valid": False,
                "expected_outcome": "INVALID_FORMAT",
            },
            {
                "name": "invalid_format_unsupported_version",
                "qr_payload": f"AG1|TKT|2|{active_event_id}|TKT-0001|REG-0001|1796263200|{vip_parts[7]}",
                "expected_valid": False,
                "expected_outcome": "INVALID_FORMAT",
            },
            {
                "name": "invalid_format_extra_pipe",
                "qr_payload": f"{valid_vip}|EXTRA",
                "expected_valid": False,
                "expected_outcome": "INVALID_FORMAT",
            },
        ],
        "sync_vector": {
            "device_id": "DEV-GATE-A",
            "device_public_key_b64u": staff_a_pub,
            "record_canonical": rec_canonical,
            "record_sig_b64u": rec_sig,
            "batch_canonical": batch_canonical,
            "batch_sig_b64u": batch_sig,
            "batch_envelope": {
                "p": "AG1",
                "t": "SYN",
                "v": 1,
                "e": active_event_id,
                "b": "BAT-DEV1-0001",
                "d": "DEV-GATE-A",
                "ts": 1796263500000,
                "r": batch_records,
                "sig": batch_sig,
            },
        },
    }

    out_path = REPO_ROOT / "shared" / "test-vectors" / "ticket_vectors.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(vectors, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {len(vectors['ticket_vectors'])} ticket vectors + sync vector to {out_path}")


if __name__ == "__main__":
    main()
