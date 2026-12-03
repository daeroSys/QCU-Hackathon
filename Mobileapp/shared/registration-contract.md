# AIRGATE — Shared Participant Registration Integration Contract (v1.0)

**Product Name:** AIRGATE  
**Canonical Event ID:** `CCS-SUMMIT`  
**Event Name:** `CCS Summit`  
**Organizer:** `College of Computer Studies`  
**Contract Status:** FINALIZED FOR PARALLEL DEVELOPMENT (`app/` + `server/` <-> `web/`)

---

## 1. Base URLs & Routing

- **Final Integrated Mode (Same-Origin via FastAPI):**
  - Base URL in `web/` JS: `""` (relative paths, e.g., `fetch('/api/events/CCS-SUMMIT')`)
  - Organizer Laptop LAN Origin (current Wi-Fi IPv4): `http://192.168.14.60:8000` *(configurable via host/port; never hardcode IP in `web/` JavaScript—derive from `window.location.origin` or an optional `?api=` dev override)*
- **Standalone Frontend Dev Mode (if running Vite/live-server on another port):**
  - CORS is enabled on FastAPI for local development (`http://localhost:*`, `http://127.0.0.1:*`, LAN IPs).
- **Where to put your files:** `Webform/` (`Webform/index.html` or `Webform/dist/index.html`). FastAPI automatically serves `index.html` on `GET /register/{event_id}` and static assets on `/web/...` as well as root-level asset paths (`/styles.css`, `/app.js`, `/vendor/...`, `/assets/...`).
  - `http://<organizer-lan-ip>:8000/register/CCS-SUMMIT`
  - Current LAN example: `http://192.168.14.60:8000/register/CCS-SUMMIT`
  - FastAPI serves `web/index.html` on `GET /register/{event_id}` and static assets from `web/` (both `/web/...` and root-level static files like `/assets/...`, `/styles.css`, `/app.js`).
  - **How `web/` should read `event_id`:** Parse the last path segment of `window.location.pathname` when matching `/register/{event_id}`, falling back to query param `?event_id=` or `"CCS-SUMMIT"`.

---

## 2. Public Participant Endpoints (No Auth Header Required)

Public endpoints are strictly isolated to event metadata lookup and participant registration. They cannot access staff devices, scan logs, anomalies, admin controls, or signing secrets.

### 2.1 Get Event Information
`GET /api/events/{event_id}`

Example: `GET /api/events/CCS-SUMMIT`

#### Success Response (`200 OK`)
```json
{
  "event_id": "CCS-SUMMIT",
  "name": "CCS Summit",
  "organizer": "College of Computer Studies",
  "venue": "QCU Main Auditorium",
  "description": "College of Computer Studies Annual Innovation & Systems Engineering Summit.",
  "registration_open": true
}
```

#### Error Response (`404 Not Found`)
```json
{
  "error_code": "EVENT_NOT_FOUND",
  "message": "Event 'UNKNOWN-ID' does not exist.",
  "details": {}
}
```

---

### 2.2 Register Participant & Issue Signed Ticket
`POST /api/events/{event_id}/registrations`

Example: `POST /api/events/CCS-SUMMIT/registrations`  
Header: `Content-Type: application/json`

#### Request Body Schema
```json
{
  "full_name": "Juan Dela Cruz",
  "email": "juan@example.com",
  "organization": "Quezon City University",
  "department": "College of Computer Studies",
  "request_id": "f47ac10b-58cc-4372-a567-0e02b2c3d479"
}
```

| Field | Required | Constraints | Normalization |
| :--- | :---: | :--- | :--- |
| `full_name` | **Yes** | `2..120` chars after trim; non-empty | Trimmed, internal whitespace collapsed |
| `email` | **Yes** | `5..160` chars; valid `local@domain.tld` syntax | Trimmed + lowercased (`juan@example.com`) |
| `request_id` | **Yes** | `8..128` chars matching `^[A-Za-z0-9_.:-]+$` (use `crypto.randomUUID()` or random hex per form attempt) | Exact match |
| `organization` | No | `0..120` chars (defaults to `""`) | Trimmed |
| `department` | No | `0..120` chars (defaults to `""`) | Trimmed |

#### Success Response (`201 Created` on first creation, `200 OK` on identical `request_id` retry)
```json
{
  "status": "registered",
  "registration_id": "REG-0001",
  "event_id": "CCS-SUMMIT",
  "ticket_id": "TKT-0001",
  "participant_name": "Juan Dela Cruz",
  "ticket_payload": "AG1|TKT|1|CCS-SUMMIT|TKT-0001|REG-0001|1796266800|7vK9..."
}
```

---

## 3. Exact `ticket_payload` Semantics (CRITICAL FOR `web/`)

1. **Opaque String Contract:** `ticket_payload` is a complete, ASCII-safe, Ed25519-signed AIRGATE v1 ticket string (~160–175 characters).
2. **Render Verbatim:** The `web/` client **MUST** pass `ticket_payload` **unchanged, character-for-character** into its QR renderer:
   - Do **NOT** JSON-stringify, URL-encode, Base64-encode, trim, or append parameters to `ticket_payload`.
   - Do **NOT** attempt to construct or sign tickets in browser JavaScript.
   - Recommended QR rendering settings for downloadable/phone-screen tickets: dark foreground (`#000000`) on solid white quiet-zone background (`#FFFFFF`, minimum 2-module margin), Error Correction Level `M` (or `L`), minimum `240x240 px`.
3. **Zero PII in QR:** `ticket_payload` intentionally embeds only `event_id`, `ticket_id`, `registration_id` (`REG-XXXX`), `issued_at`, and the 64-byte Ed25519 signature—**no participant name or email is stored inside the QR code**. Display `participant_name`, `ticket_id`, and `registration_id` visually on the downloadable ticket card alongside the QR image.

---

## 4. Idempotency & Duplicate Email Policy

1. **Network Retry Safety (`request_id`):**
   - Generate `request_id` (e.g., `crypto.randomUUID()`) when the participant prepares to submit the form, and reuse that **same** `request_id` only when retrying that exact submission after a network timeout.
   - If the server receives the same `(event_id, request_id)` with **identical** normalized form fields (`full_name`, `email`, `organization`, `department`), it returns `200 OK` with the **exact same `registration_id`, `ticket_id`, and `ticket_payload`** without issuing a second ticket.
2. **Idempotency Key Misuse (`409 IDEMPOTENCY_KEY_CONFLICT`):**
   - If the same `request_id` is sent with **different** form data, the backend rejects it with `409 Conflict` (`IDEMPOTENCY_KEY_CONFLICT`). Generate a fresh `request_id` whenever the user edits form inputs after an error.
3. **One Ticket Per Email (`409 EMAIL_ALREADY_REGISTERED` — No Ticket Disclosure):**
   - Each normalized `email` may register **at most once** per `event_id`.
   - If a new `request_id` submits an email that is already registered for `CCS-SUMMIT`, the server returns `409 Conflict` (`EMAIL_ALREADY_REGISTERED`) and **never discloses** the existing participant's `ticket_id`, `registration_id`, or `ticket_payload` (since email input is unverified).

---

## 5. Standardized Error Schema & Error Codes

All `4xx`/`5xx` API responses return JSON with consistent top-level keys:
```json
{
  "error_code": "VALIDATION_ERROR",
  "message": "Please enter a valid email address.",
  "details": {
    "field": "email"
  }
}
```

| HTTP Status | `error_code` | Trigger Condition |
| :---: | :--- | :--- |
| `404` | `EVENT_NOT_FOUND` | `{event_id}` does not exist |
| `403` | `REGISTRATION_CLOSED` | Admin has paused/closed registration for `{event_id}` |
| `422` | `VALIDATION_ERROR` | Missing/invalid `full_name`, `email`, `request_id`, or malformed JSON |
| `409` | `EMAIL_ALREADY_REGISTERED` | Normalized email already has a ticket for `{event_id}` |
| `409` | `IDEMPOTENCY_KEY_CONFLICT` | `request_id` was already used with different registration data |
| `401` | `UNAUTHORIZED_STAFF` | Protected `/api/v1/*` staff/admin endpoint called without valid `X-Airgate-Token` |
| `500` | `INTERNAL_ERROR` | Unexpected server error |

---

## 6. Authentication & Admin/Staff Statistics Boundary

- **Participant Website (`web/`):** Calls only `GET /api/events/{event_id}` and `POST /api/events/{event_id}/registrations`. **Zero tokens or secrets in browser code.**
- **Admin & Staff Flutter App (`app/`):** Sends `X-Airgate-Token: <configured_staff_key>` (default local demo key: `airgate-ccs-2026`, override via `AIRGATE_STAFF_TOKEN` env var) to access:
  - `GET /api/v1/admin/events/{event_id}/overview` — returns event metadata, `registration_open`, `registration_url`, and live counts (`registered_participants`, `issued_tickets`, `walkin_tickets`, `confirmed_attendees`, `reconciled_offline_records`, `duplicate_attempts`, `sync_conflicts`, `detected_anomalies`, `registered_devices`).
  - `POST /api/v1/admin/events/{event_id}/registration-status` — toggles `{"registration_open": true|false}`.
  - Staff provisioning, live Mode A scan submission, and Mode B/C batch reconciliation endpoints.

---

## 7. Launch Commands

```powershell
# Launch the single shared FastAPI backend (serves API + Webform/ when present)
cd "QCU-Hackathon\Mobileapp\server"
python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Optional environment overrides:
- `AIRGATE_HOST` (default `0.0.0.0`), `AIRGATE_PORT` (default `8000`)
- `AIRGATE_STAFF_TOKEN` (default `airgate-ccs-2026`)
- `AIRGATE_WEB_DIR` (defaults automatically to `<repo_root>/web`)
