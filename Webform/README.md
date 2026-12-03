# AIRGATE Participant Website

Mobile-first participant registration UI for CCS Summit. The website is served by the shared FastAPI server and calls only the public event and registration endpoints in `../Mobileapp/shared/registration-contract.md`.

## Integrated serving

The backend resolves `AIRGATE_WEB_DIR` to the repository-root `Webform/` directory by default. From the repository root, start the one shared backend:

```powershell
cd Mobileapp\server
python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Open `/register/CCS-SUMMIT` from a phone connected to the organizer LAN. The HTML and local assets load through `/web/...`; API calls use same-origin `/api/...` paths. The website does not contain a fixed organizer IP. If another AIRGATE server is already using port 8000, stop it before starting this server so requests reach the current checkout.

## Development

A static development server can serve this directory, but API requests still need the shared FastAPI server and a same-origin proxy or a permitted CORS origin. Do not add a second backend.

## QR generation and ticket download

The locally bundled `vendor/qrcode.min.js` library (QRCode.js, MIT licensed) generates the personal QR from the exact `ticket_payload` string returned by FastAPI. No decoding, re-encoding, or signing happens in the browser. The ticket PNG is composed locally in the browser and includes the QR, CCS Summit name, participant name, ticket reference, and entry instructions. The library and its license are included under `vendor/`.

## Data handling

The form submits full name, email, optional organization and department, and an idempotency request ID. It does not store participant data in browser storage. The returned signed ticket string is treated as opaque and passed unchanged to the QR library.
