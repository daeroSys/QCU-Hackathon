# AIRGATE Participant Website

Mobile-first participant registration UI for CCS Summit. The website is served by the shared FastAPI server and calls only the public event and registration endpoints in `../Mobileapp/shared/registration-contract.md`.

## Integrated serving

The backend resolves `AIRGATE_WEB_DIR` to the repository `Webform/` directory by default. Start the one shared backend from `Mobileapp/server/`:

```powershell
python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Open `/register/CCS-SUMMIT` from a phone connected to the organizer LAN. The page uses relative `/api/...` calls and does not contain a fixed organizer IP.

## Development

A static development server can serve this directory, but API requests still need the FastAPI server and same-origin proxy or a permitted CORS origin. Use a local proxy for independent development; do not add a second backend.

## QR dependency status

`app.js` expects the locally bundled `vendor/qrcode.min.js` API provided by `qrcodejs` (`new QRCode(element, {text, width, height, colorDark, colorLight, correctLevel})`). The asset is intentionally not loaded from a CDN. The repository did not include this library at implementation time, so QR display and PNG ticket download remain pending until the licensed library file is added at that path. The site will not fabricate a pass if registration fails.

## Data handling

The form submits full name, email, optional organization and department, and an idempotency request ID. It does not store participant data in browser storage. The returned signed ticket string is treated as opaque and passed unchanged to the QR library.
