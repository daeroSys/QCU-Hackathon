# AIRGATE — Monorepo (CCS Summit Access Control & Participant Registration)

**Product Name:** AIRGATE  
**Mock Event:** `CCS Summit` (`CCS-SUMMIT`, College of Computer Studies)

## Repository Structure

```text
QCU-Hackathon/
├── Webform/                 # Participant-facing registration website (HTML/CSS/JS)
├── Mobileapp/
│   ├── app/                 # Flutter Admin & Staff mobile application
│   ├── server/              # Shared FastAPI backend & single SQLite authority
│   ├── shared/              # Shared contracts & cross-language Ed25519 test vectors
│   └── scripts/             # Deterministic test-vector & test-ticket tooling
├── README.md
└── .gitignore
```

## Launch Commands

### 1. Start the Shared FastAPI Server (LAN + Webform + Staff API)
```powershell
cd "QCU-Hackathon\Mobileapp\server"
python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```
- Participant Registration Page (`Webform/`): `http://192.168.14.60:8000/register/CCS-SUMMIT`
- Event Metadata API: `http://192.168.14.60:8000/api/events/CCS-SUMMIT`
- Registration Submit API: `POST http://192.168.14.60:8000/api/events/CCS-SUMMIT/registrations`

### 2. Run Automated Tests
```powershell
# Backend registration, auth boundary, crypto & concurrency tests
cd "QCU-Hackathon\Mobileapp"
python -m pytest server/tests/test_server.py -v

# Flutter cross-language Ed25519, QR classifier, SQLite restart & sync tests
cd "QCU-Hackathon\Mobileapp\app"
flutter test
```

### 3. Build / Run Flutter Admin & Staff App
```powershell
cd "QCU-Hackathon\Mobileapp\app"
flutter run
```
