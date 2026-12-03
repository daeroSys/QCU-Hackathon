from __future__ import annotations

import hmac
import json
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, Header, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from .config import (
    APP_NAME,
    APP_VERSION,
    DB_PATH,
    DEFAULT_PORT,
    ORGANIZER_KEY_PATH,
    SERVER_ROOT,
    STAFF_ACCESS_TOKEN,
    WEB_DIR,
    detect_lan_ipv4,
)
from .crypto import generate_qr_png_data_uri, load_or_create_organizer_key
from .db import ApiDomainError, CentralDatabase, now_ms


class ParticipantRegistrationRequest(BaseModel):
    full_name: str
    email: str
    request_id: str
    organization: str = ""
    department: str = ""


class RegistrationStatusUpdateRequest(BaseModel):
    registration_open: bool


class DeviceRegistrationRequest(BaseModel):
    device_id: str = Field(..., min_length=3, max_length=64)
    device_name: str = Field(..., min_length=1, max_length=64)
    public_key_b64u: str = Field(..., min_length=40, max_length=64)


class GenerateTicketsRequest(BaseModel):
    count: int = Field(default=1, ge=1, le=50)
    tier: str = Field(default="WALKIN", max_length=16)
    attendee_prefix: str = Field(default="Walk-in Guest", max_length=32)


class LiveScanRequest(BaseModel):
    qr_payload: str = Field(..., min_length=1, max_length=1024)
    device_id: str = Field(..., min_length=2, max_length=64)
    record_id: str | None = Field(default=None, max_length=64)
    scanned_at_ms: int | None = None
    record_sig_b64u: str = Field(default="", max_length=128)


class SyncRecordItem(BaseModel):
    id: str
    tk: str
    od: str
    ts: int
    st: str
    sg: str
    hr: str = ""


class SyncBatchRequest(BaseModel):
    event_id: str
    batch_id: str
    export_device_id: str
    exported_at_ms: int
    records: list[SyncRecordItem]
    batch_sig_b64u: str


def create_app(
    db_path: Path | None = None,
    key_path: Path | None = None,
    web_dir: Path | None = None,
    staff_token: str | None = None,
    seed_demo_tickets: bool = True,
) -> FastAPI:
    actual_db_path = db_path or DB_PATH
    actual_key_path = key_path or ORGANIZER_KEY_PATH
    actual_web_dir = (web_dir or WEB_DIR).resolve()
    expected_token = staff_token if staff_token is not None else STAFF_ACCESS_TOKEN

    organizer_priv, organizer_pub_b64u = load_or_create_organizer_key(actual_key_path)
    database = CentralDatabase(actual_db_path)
    database.ensure_default_event_and_seed(
        organizer_priv=organizer_priv,
        organizer_pub_b64u=organizer_pub_b64u,
        seed_demo_tickets=seed_demo_tickets,
    )

    app = FastAPI(
        title=f"{APP_NAME} Shared Backend",
        version=APP_VERSION,
        docs_url="/api/docs",
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_methods=["*"],
        allow_headers=["*"],
    )

    static_dir = SERVER_ROOT / "static"
    static_dir.mkdir(parents=True, exist_ok=True)
    app.mount("/static", StaticFiles(directory=str(static_dir)), name="static")

    app.state.db = database
    app.state.organizer_pub_b64u = organizer_pub_b64u
    app.state.web_dir = actual_web_dir

    @app.exception_handler(ApiDomainError)
    async def handle_domain_error(_: Request, exc: ApiDomainError) -> JSONResponse:
        return JSONResponse(
            status_code=exc.status_code,
            content={
                "error_code": exc.error_code,
                "message": exc.message,
                "details": exc.details,
            },
        )

    @app.exception_handler(RequestValidationError)
    async def handle_validation_error(
        _: Request, exc: RequestValidationError
    ) -> JSONResponse:
        errors = exc.errors()
        first_field = ""
        first_msg = "Invalid request payload."
        if errors:
            loc = errors[0].get("loc", ())
            first_field = str(loc[-1]) if loc else ""
            first_msg = str(errors[0].get("msg", first_msg))
        return JSONResponse(
            status_code=422,
            content={
                "error_code": "VALIDATION_ERROR",
                "message": first_msg,
                "details": {"field": first_field},
            },
        )

    def require_staff_auth(
        x_airgate_token: str | None = Header(default=None),
        authorization: str | None = Header(default=None),
    ) -> None:
        candidate = x_airgate_token or ""
        if not candidate and authorization and authorization.lower().startswith("bearer "):
            candidate = authorization[7:].strip()
        if not candidate or not hmac.compare_digest(candidate, expected_token):
            raise ApiDomainError(
                status_code=401,
                error_code="UNAUTHORIZED_STAFF",
                message="Valid staff/admin access key required.",
            )

    # =========================================================================
    # PUBLIC PARTICIPANT ENDPOINTS (Shared Contract with web/ developer)
    # =========================================================================

    @app.get("/api/events/{event_id}")
    def get_public_event(event_id: str) -> dict[str, Any]:
        return database.get_public_event_info(event_id)

    @app.post("/api/events/{event_id}/registrations")
    def create_participant_registration(
        event_id: str, req: ParticipantRegistrationRequest
    ) -> JSONResponse:
        status_code, payload = database.register_participant(
            organizer_priv=organizer_priv,
            event_id=event_id,
            full_name=req.full_name,
            email=req.email,
            request_id=req.request_id,
            organization=req.organization,
            department=req.department,
        )
        return JSONResponse(status_code=status_code, content=payload)

    def _resolve_safe_web_file(relative_path: str) -> Path | None:
        if not actual_web_dir.is_dir():
            return None
        # Support built dist/ subfolder if web developer uses a bundler, or direct web/ root
        for base in (actual_web_dir, actual_web_dir / "dist"):
            if not base.is_dir():
                continue
            target = (base / relative_path).resolve()
            try:
                target.relative_to(base.resolve())
            except ValueError:
                continue
            if target.is_file():
                return target
        return None

    @app.get("/register/{event_id}", response_model=None)
    def serve_participant_registration_page(event_id: str) -> Any:
        # Validate event exists first so invalid registration links fail clearly
        ev_info = database.get_public_event_info(event_id)
        for candidate in ("index.html", "register.html"):
            page = _resolve_safe_web_file(candidate)
            if page is not None:
                return FileResponse(str(page))
        return JSONResponse(
            status_code=200,
            content={
                "status": "web_frontend_not_mounted_yet",
                "event": ev_info,
                "api_event_endpoint": f"/api/events/{event_id}",
                "api_registration_endpoint": f"/api/events/{event_id}/registrations",
                "note": "Place Webform/index.html in the monorepo Webform/ folder to serve the participant UI here.",
            },
        )

    @app.get("/web/{asset_path:path}", response_model=None)
    def serve_web_prefixed_assets(asset_path: str) -> Any:
        found = _resolve_safe_web_file(asset_path)
        if found is None:
            raise ApiDomainError(404, "ASSET_NOT_FOUND", "Frontend asset not found.")
        return FileResponse(str(found))

    # =========================================================================
    # PUBLIC SAFE HEALTH CHECK (Does NOT expose staff roster, scans, or keys)
    # =========================================================================

    @app.get("/api/v1/health")
    def health_check() -> dict[str, Any]:
        ev = database.get_active_event()
        lan_ip = detect_lan_ipv4()
        return {
            "status": "ok",
            "app_name": APP_NAME,
            "version": APP_VERSION,
            "active_event_id": ev.get("event_id"),
            "active_event_name": ev.get("name"),
            "lan_ip": lan_ip,
            "recommended_server_url": f"http://{lan_ip}:{DEFAULT_PORT}",
            "web_mounted": actual_web_dir.is_dir(),
            "server_time_ms": now_ms(),
        }

    # =========================================================================
    # PROTECTED ADMIN & STAFF ENDPOINTS (Require X-Airgate-Token)
    # =========================================================================

    @app.get(
        "/api/v1/admin/events/{event_id}/overview",
        dependencies=[Depends(require_staff_auth)],
    )
    def admin_event_overview(
        event_id: str,
        request: Request,
        port: int = Query(default=DEFAULT_PORT),
    ) -> dict[str, Any]:
        summary = database.get_dashboard_summary(event_id)
        lan_ip = detect_lan_ipv4()
        # Prefer host header if already accessed over LAN IP, else detected LAN IPv4
        host_hdr = request.headers.get("host", "")
        if host_hdr and not host_hdr.startswith("127.") and not host_hdr.startswith("localhost"):
            origin = f"http://{host_hdr}"
        else:
            origin = f"http://{lan_ip}:{port}"
        reg_url = f"{origin}/register/{event_id}"
        return {
            "app_name": APP_NAME,
            "origin": origin,
            "registration_url": reg_url,
            "organizer_public_key_b64u": organizer_pub_b64u,
            **summary,
        }

    @app.post(
        "/api/v1/admin/events/{event_id}/registration-status",
        dependencies=[Depends(require_staff_auth)],
    )
    def admin_toggle_registration(
        event_id: str, req: RegistrationStatusUpdateRequest
    ) -> dict[str, Any]:
        return database.set_registration_open(event_id, req.registration_open)

    @app.get("/api/v1/provision", dependencies=[Depends(require_staff_auth)])
    def get_provision_info(port: int = Query(default=DEFAULT_PORT)) -> dict[str, Any]:
        bundle = database.get_provision_bundle()
        lan_ip = detect_lan_ipv4()
        server_url = f"http://{lan_ip}:{port}"
        qr_envelope = {
            "p": "AG1",
            "t": "PRV",
            "v": 1,
            "e": bundle["event_id"],
            "n": bundle["event_name"],
            "pk": bundle["organizer_public_key_b64u"],
            "u": server_url,
            "k": expected_token,
            "td": {
                d["device_id"]: d["public_key_b64u"]
                for d in bundle["trusted_devices"]
            },
        }
        compact_json = json.dumps(qr_envelope, separators=(",", ":"))
        return {
            **bundle,
            "server_url": server_url,
            "provision_qr_payload": compact_json,
            "provision_qr_data_uri": generate_qr_png_data_uri(compact_json),
        }

    @app.post(
        "/api/v1/devices/register", dependencies=[Depends(require_staff_auth)]
    )
    def register_staff_device(req: DeviceRegistrationRequest) -> dict[str, Any]:
        ev = database.get_active_event()
        bundle = database.register_device(
            device_id=req.device_id,
            device_name=req.device_name,
            public_key_b64u=req.public_key_b64u,
            event_id=ev["event_id"],
        )
        confirmed = database.get_confirmed_snapshot(ev["event_id"])
        return {
            **bundle,
            "confirmed_attendance": confirmed,
            "server_time_ms": now_ms(),
        }

    @app.get("/api/v1/tickets", dependencies=[Depends(require_staff_auth)])
    def get_tickets(
        include_qr: bool = Query(default=True),
        limit: int = Query(default=50, ge=1, le=200),
    ) -> dict[str, Any]:
        ev = database.get_active_event()
        tickets = database.list_tickets(ev["event_id"], limit=limit)
        enriched = []
        for t in tickets:
            item = dict(t)
            if include_qr:
                item["qr_data_uri"] = generate_qr_png_data_uri(t["qr_payload"])
                parts = t["qr_payload"].split("|")
                tampered_payload = "|".join(
                    [*parts[:4], f"{t['ticket_id']}-FORGED", *parts[5:]]
                )
                item["tampered_qr_payload"] = tampered_payload
                item["tampered_qr_data_uri"] = generate_qr_png_data_uri(tampered_payload)
            enriched.append(item)
        return {"event_id": ev["event_id"], "tickets": enriched}

    @app.post(
        "/api/v1/tickets/generate", dependencies=[Depends(require_staff_auth)]
    )
    def generate_tickets(req: GenerateTicketsRequest) -> dict[str, Any]:
        ev = database.get_active_event()
        created = database.create_tickets(
            organizer_priv=organizer_priv,
            event_id=ev["event_id"],
            count=req.count,
            tier=req.tier,
            attendee_prefix=req.attendee_prefix,
        )
        for item in created:
            item["qr_data_uri"] = generate_qr_png_data_uri(item["qr_payload"])
        return {"created_count": len(created), "tickets": created}

    @app.post("/api/v1/scans/submit", dependencies=[Depends(require_staff_auth)])
    def submit_scan(req: LiveScanRequest) -> dict[str, Any]:
        result = database.submit_live_scan(
            qr_payload=req.qr_payload,
            device_id=req.device_id,
            record_id=req.record_id,
            scanned_at_ms=req.scanned_at_ms,
            record_sig_b64u=req.record_sig_b64u,
        )
        ev = database.get_active_event()
        result["confirmed_count"] = len(database.get_confirmed_snapshot(ev["event_id"]))
        return result

    @app.post(
        "/api/v1/sync/reconcile", dependencies=[Depends(require_staff_auth)]
    )
    def reconcile_sync_batch(req: SyncBatchRequest) -> dict[str, Any]:
        records_raw = [r.model_dump() for r in req.records]
        outcome = database.reconcile_batch(
            event_id=req.event_id,
            batch_id=req.batch_id,
            export_device_id=req.export_device_id,
            exported_at_ms=req.exported_at_ms,
            records=records_raw,
            batch_sig_b64u=req.batch_sig_b64u,
            verify_device_signatures=True,
        )
        outcome["confirmed_attendance"] = database.get_confirmed_snapshot(req.event_id)
        outcome["trusted_devices"] = database.get_provision_bundle(req.event_id)["trusted_devices"]
        return outcome

    @app.get(
        "/api/v1/attendance/snapshot", dependencies=[Depends(require_staff_auth)]
    )
    def attendance_snapshot() -> dict[str, Any]:
        ev = database.get_active_event()
        return {
            "event_id": ev["event_id"],
            "confirmed_attendance": database.get_confirmed_snapshot(ev["event_id"]),
            "trusted_devices": database.get_provision_bundle(ev["event_id"])["trusted_devices"],
            "server_time_ms": now_ms(),
        }

    @app.get(
        "/api/v1/dashboard/summary", dependencies=[Depends(require_staff_auth)]
    )
    def dashboard_summary() -> dict[str, Any]:
        ev = database.get_active_event()
        summary = database.get_dashboard_summary(ev["event_id"])
        lan_ip = detect_lan_ipv4()
        return {
            "app_name": APP_NAME,
            "event": ev,
            "lan_url": f"http://{lan_ip}:{DEFAULT_PORT}",
            **summary,
        }

    @app.get("/", response_class=HTMLResponse)
    def serve_root() -> Any:
        # Prefer participant web/index.html if present or optional local debug console
        index_file = static_dir / "index.html"
        if index_file.exists():
            return FileResponse(str(index_file))
        return HTMLResponse("<h1>AIRGATE Backend Running</h1>")

    # Root-level static fallback for web/ assets (e.g. /styles.css, /app.js, /assets/*)
    # Placed last so /api/* and /register/* always take priority.
    @app.get("/{asset_path:path}", response_model=None)
    def serve_root_web_assets(asset_path: str) -> Any:
        if asset_path.startswith("api/"):
            raise ApiDomainError(404, "ENDPOINT_NOT_FOUND", "API endpoint not found.")
        found = _resolve_safe_web_file(asset_path)
        if found is not None:
            return FileResponse(str(found))
        raise ApiDomainError(404, "NOT_FOUND", f"Resource '/{asset_path}' not found.")

    return app


app = create_app()
