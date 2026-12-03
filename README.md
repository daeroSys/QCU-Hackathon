# AIRGATE — Monorepo (CCS Summit Access Control & Participant Registration)

**Product Name:** AIRGATE  
**Mock Event:** `CCS Summit` (`CCS-SUMMIT`, College of Computer Studies)

## Monorepo Ownership Structure

- `app/` — Flutter Admin & Staff mobile application (CCS Summit admin controls, registration link & QR generator, offline Ed25519 ticket verification, local SQLite duplicate detection, LAN Mode A check-in, Mode C air-gapped QR batch sync).
- `server/` — Shared FastAPI backend & single SQLite authority (serves participant registration APIs + `web/` static UI on `/register/{event_id}`, Ed25519 ticket signing, staff authentication & provisioning, atomic duplicate prevention, batch reconciliation).
- `web/` — Participant-facing registration website (owned by frontend developer; consumes `shared/registration-contract.md`).
- `shared/` — Shared contracts (`registration-contract.md`, `protocol.md`) and cross-language Ed25519 test vectors (`test-vectors/ticket_vectors.json`).
- `scripts/` — Deterministic test vector tooling.

## Launch Commands

### 1. Start the Shared FastAPI Server (LAN + Web + Staff API)
```powershell
cd "QCU-Hackathon\server"
python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```
- Participant Registration URL: `http://192.168.14.60:8000/register/CCS-SUMMIT`
- Event Metadata API: `http://192.168.14.60:8000/api/events/CCS-SUMMIT`
- Registration Submit API: `POST http://192.168.14.60:8000/api/events/CCS-SUMMIT/registrations`

### 2. Run Automated Tests
```powershell
# Backend registration, auth boundary, crypto & concurrency tests
cd "QCU-Hackathon"
python -m pytest server/tests/test_server.py -v

# Flutter cross-language Ed25519, QR classifier, SQLite restart & sync tests
cd "QCU-Hackathon\app"
flutter test
```

### 3. Build / Run Flutter Admin & Staff App
```powershell
cd "QCU-Hackathon\app"
flutter run
```
