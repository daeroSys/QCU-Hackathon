# AIRGATE Protocol Specification (v1)

**Working Name:** AIRGATE (configurable via `APP_NAME` / `AppConfig.appName`)  
**Protocol Prefix:** `AG1`  
**Schema Version:** `1`

---

## 1. Cryptographic Primitives

- **Signature Algorithm:** Ed25519 (RFC 8032 pure Ed25519)
  - Organizer Server (Python): `cryptography.hazmat.primitives.asymmetric.ed25519`
  - Staff Mobile App (Dart): `package:cryptography` (`Ed25519()`)
- **Binary-to-Text Encoding (`b64u`):** URL-safe Base64 (`RFC 4648 §5`, `-` and `_` alphabet) **with `=` padding stripped**.
  - Raw Ed25519 public key: `32` bytes -> `43` ASCII characters.
  - Raw Ed25519 signature: `64` bytes -> `86` ASCII characters.
- **Text Encoding for Signing:** Strict UTF-8 (`utf-8`) byte encoding of canonical pipe-delimited ASCII/UTF-8 strings. Arbitrary JSON serialization is **never** signed directly.
- **Security Guarantee:** Provides **tamper-evident cryptographic ticket and batch verification**. Any modification to signed fields invalidates the Ed25519 signature. A byte-for-byte copy of a legitimate QR remains cryptographically valid and is mitigated via local/global duplicate detection and reconciliation conflict tracking.

---

## 2. Ticket Payload & Canonical Signing Format (`AG1|TKT`)

### 2.1 Field Restrictions
None of the string fields (`event_id`, `ticket_id`, `holder_ref`) may contain the pipe character (`|`) or newline characters (`\r`, `\n`).
- `v`: `"1"`
- `event_id`: `[A-Za-z0-9_-]{1,64}` (canonical mock event: `CCS-SUMMIT`)
- `ticket_id`: `[A-Za-z0-9_-]{1,64}` (e.g., `TKT-0001`)
- `holder_ref`: `[A-Za-z0-9_ .-]{1,48}` opaque registration or tier reference with **zero PII** (e.g., `REG-0001`, `WLK-0001`)
- `issued_at`: Unix epoch timestamp in integer seconds (e.g., `1796263200`)

### 2.2 Canonical Ticket Signing String
```text
AG1|TKT|1|<event_id>|<ticket_id>|<holder_ref>|<issued_at>
```
The organizer signs `UTF8(canonical_ticket_string)` using the event's Ed25519 **private** key (held exclusively on the organizer server; never embedded in the Flutter app).

### 2.3 Encoded Ticket QR String
```text
AG1|TKT|1|<event_id>|<ticket_id>|<holder_ref>|<issued_at>|<sig_b64u>
```
Splitting on `|` MUST yield **exact length 8**:
- `[0]` = `"AG1"`
- `[1]` = `"TKT"`
- `[2]` = `"1"`
- `[3]` = `event_id`
- `[4]` = `ticket_id`
- `[5]` = `holder_ref`
- `[6]` = `issued_at` (base-10 integer)
- `[7]` = `sig_b64u` (decodes to 64 bytes)

### 2.4 Deterministic Ticket Verification Order
1. **Format Check:** Must split into 8 parts, `[0] == "AG1"`, `[1] == "TKT"`, `[2] == "1"`, non-empty `event_id` & `ticket_id`, valid integer `issued_at`, valid 64-byte `sig_b64u`. Otherwise -> `INVALID_FORMAT`.
2. **Signature Check:** Reconstruct `[0]..[6]` joined by `|` and verify `sig_b64u` against the provisioned `organizer_public_key`. If invalid -> `INVALID_SIGNATURE`.
3. **Event Check:** Compare `event_id` against active provisioned `event_id`. If mismatch -> `WRONG_EVENT`.
4. **Local Duplicate Check:** Check local SQLite `attendance_claims` / accepted `scan_records` for `(event_id, ticket_id)`. If already present -> `DUPLICATE_LOCAL`.
5. **Global LAN Check (Mode A) or Local Provisional Commit (Mode B):**
   - If LAN reachable within short timeout: atomic check-and-insert on server -> `VALID_CONFIRMED` or `DUPLICATE_GLOBAL`.
   - If LAN unreachable: insert locally as provisional and enqueue sync -> `VALID_PROVISIONAL`.

---

## 3. Scan Record Signing & Air-Gapped Batch Envelope (`AG1|SYN`)

### 3.1 Canonical Scan Record Signing String
Each staff device holds an Ed25519 keypair generated locally on setup; its public key is registered with the organizer and distributed in the trusted device roster.

```text
AG1|REC|1|<record_id>|<event_id>|<ticket_id>|<origin_device_id>|<scanned_at_ms>|<provisional_or_confirmed>
```
Signed by `origin_device_id`'s private key -> `record_sig_b64u`. Preserved unchanged when forwarded by peer devices.

### 3.2 Compact Batch QR Envelope
JSON transport container (for structured array transport), while signature verification uses a strict canonical pipe/comma string:
```json
{
  "p": "AG1",
  "t": "SYN",
  "v": 1,
  "e": "<event_id>",
  "b": "<batch_id>",
  "d": "<export_device_id>",
  "ts": 1796263500000,
  "r": [
    {
      "id": "<record_id>",
      "tk": "<ticket_id>",
      "od": "<origin_device_id>",
      "ts": 1796263400000,
      "st": "VALID_PROVISIONAL",
      "sg": "<record_sig_b64u>"
    }
  ],
  "sig": "<batch_sig_b64u>"
}
```
Canonical batch signing string:
```text
AG1|SYN|1|<e>|<b>|<d>|<ts>|<id>:<tk>:<od>:<ts>:<st>:<sg>,...
```
Signed by `export_device_id`'s Ed25519 private key.

---

## 4. Standardized Decision & Anomaly Codes

| Code | UI Color | Severity | Meaning |
| :--- | :--- | :--- | :--- |
| `VALID_CONFIRMED` | Green | `NONE` | Authentic ticket; atomically confirmed by LAN server |
| `VALID_PROVISIONAL` | Blue | `INFO` | Authentic ticket; accepted offline locally, pending sync |
| `DUPLICATE_LOCAL` | Amber | `MEDIUM` | Ticket already scanned/known on this device |
| `DUPLICATE_GLOBAL` | Amber | `MEDIUM` | Ticket already confirmed on central server / peer device |
| `SYNC_CONFLICT` | Amber | `HIGH` | Same ticket provisionally accepted on >=2 offline devices |
| `REPLAYED_BATCH` | Amber | `LOW` | Synchronization batch ID already imported (idempotent skip) |
| `INVALID_SIGNATURE` | Red | `CRITICAL` | Ed25519 ticket signature failed (tampered or forged) |
| `INVALID_FORMAT` | Red | `LOW` | Unsupported, truncated, or non-AIRGATE QR payload |
| `WRONG_EVENT` | Red | `MEDIUM` | Ticket belongs to a different event ID |
| `INVALID_SYNC_SIGNATURE` | Red | `CRITICAL` | Sync batch or record signature verification failed |
| `UNTRUSTED_DEVICE` | Red | `HIGH` | Exporting or originating device is not in trusted roster |
