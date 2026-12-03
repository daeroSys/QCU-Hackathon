from __future__ import annotations

import os
import socket
from pathlib import Path

APP_NAME = os.getenv("AIRGATE_APP_NAME", "AIRGATE")
APP_VERSION = "1.1.0"
PROTOCOL_PREFIX = "AG1"
SCHEMA_VERSION = 1

SERVER_ROOT = Path(__file__).resolve().parent.parent
MOBILEAPP_ROOT = SERVER_ROOT.parent
REPO_ROOT = MOBILEAPP_ROOT.parent
WEB_DIR = Path(os.getenv("AIRGATE_WEB_DIR", str(REPO_ROOT / "Webform")))

DATA_DIR = Path(os.getenv("AIRGATE_DATA_DIR", str(SERVER_ROOT / "data")))
DB_PATH = Path(os.getenv("AIRGATE_DB_PATH", str(DATA_DIR / "airgate.db")))
ORGANIZER_KEY_PATH = Path(
    os.getenv("AIRGATE_KEY_PATH", str(DATA_DIR / "organizer_ed25519.key"))
)

DEFAULT_HOST = os.getenv("AIRGATE_HOST", "0.0.0.0")
DEFAULT_PORT = int(os.getenv("AIRGATE_PORT", "8000"))

# Shared access key protecting staff/admin operations from public website endpoints
STAFF_ACCESS_TOKEN = os.getenv("AIRGATE_STAFF_TOKEN", "airgate-ccs-2026")

DEFAULT_EVENT_ID = os.getenv("AIRGATE_DEFAULT_EVENT_ID", "CCS-SUMMIT")
DEFAULT_EVENT_NAME = os.getenv("AIRGATE_DEFAULT_EVENT_NAME", "CCS Summit")
DEFAULT_EVENT_ORGANIZER = os.getenv(
    "AIRGATE_DEFAULT_EVENT_ORGANIZER", "College of Computer Studies"
)
DEFAULT_EVENT_VENUE = os.getenv(
    "AIRGATE_DEFAULT_EVENT_VENUE", "QCU Main Auditorium"
)
DEFAULT_EVENT_DESCRIPTION = os.getenv(
    "AIRGATE_DEFAULT_EVENT_DESCRIPTION",
    "College of Computer Studies Annual Innovation & Systems Engineering Summit.",
)


def detect_lan_ipv4() -> str:
    """Detect the organizer laptop's primary private LAN IPv4 without internet traffic."""
    sock: socket.socket | None = None
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(0.2)
        sock.connect(("192.168.1.1", 80))
        ip = sock.getsockname()[0]
        if ip and not ip.startswith("127."):
            return ip
    except OSError:
        pass
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
    return "127.0.0.1"
