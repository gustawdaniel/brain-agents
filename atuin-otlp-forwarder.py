#!/usr/bin/env python3
"""
atuin-otlp-forwarder.py — Forwarder historii powłoki Atuin do ClickHouse przez OTLP (Brain OS).

Czyta bazę SQLite ~/.local/share/atuin/history.db i przesyła wykonane polecenia
do instancji ingest (OTLP /v1/logs), skąd przez otel_logs i widok zmaterializowany
shell_commands_mv trafiają do tabeli brain_events.shell_commands w ClickHouse.

Używa wyłącznie biblioteki standardowej Pythona 3 (sqlite3, urllib, json, time).
"""
import datetime
import json
import os
import socket
from pathlib import Path
import sqlite3
import sys
import time
import urllib.request
from typing import List, Optional, Tuple

# ---------- Auto-load configuration ----------
def _load_env_file():
    for candidate in [
        Path.home() / ".config" / "hyperself" / "env",
        Path.home() / ".config" / "brain" / "env",
    ]:
        if candidate.exists():
            try:
                with open(candidate, "r", encoding="utf-8") as f:
                    for line in f:
                        line = line.strip()
                        if line and not line.startswith("#") and "=" in line:
                            k, v = line.split("=", 1)
                            k = k.strip()
                            v = v.strip().strip("'\"")
                            if k not in os.environ:
                                os.environ[k] = v
            except Exception:
                pass

_load_env_file()

# ---------- Konfiguracja ----------
OTLP_LOGS_ENDPOINT = os.getenv("OTLP_LOGS_URL", "http://127.0.0.1:4318/v1/logs")
DB_PATH = os.getenv("ATUIN_DB_PATH", os.path.expanduser("~/.local/share/atuin/history.db"))
HOSTNAME = os.getenv("HOST_NAME", socket.gethostname().split(".")[0])
POLL_INTERVAL = float(os.getenv("POLL_INTERVAL", "2.0"))
BATCH_SIZE = int(os.getenv("BATCH_SIZE", "100"))
CURSOR_PATH = os.getenv("ATUIN_CURSOR_PATH", "") or (DB_PATH + ".forwarder-cursor")
RETRY_INTERVAL = float(os.getenv("RETRY_INTERVAL", "5.0"))


def _resource() -> dict:
    return {
        "attributes": [
            {"key": "host.name", "value": {"stringValue": HOSTNAME}},
            {"key": "service.name", "value": {"stringValue": "atuin-forwarder"}},
        ]
    }


def _now_ns() -> int:
    return int(time.time() * 1e9)


def _send_batch(records: List[Tuple[int, str, str, int]]) -> bool:
    """Wysyła paczkę rekordów z atuin do endpointu OTLP.

    Rekord: (timestamp_ns, cwd, command, exit_code)
    """
    if not records:
        return True

    now_ns = _now_ns()
    log_records = []

    for ts_ns, cwd, cmd, exit_code in records:
        try:
            dt_iso = datetime.datetime.fromtimestamp(ts_ns / 1_000_000_000, tz=datetime.timezone.utc).isoformat()
        except Exception:
            dt_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()

        cmd_clean = (cmd or "").replace("\n", " ").strip()
        cwd_clean = (cwd or "").strip()
        body = f"[{dt_iso}] exit={int(exit_code or 0)} cwd={cwd_clean} | {cmd_clean}"

        log_records.append({
            "timeUnixNano": str(ts_ns),
            "observedTimeUnixNano": str(now_ns),
            "severityNumber": 9,
            "severityText": "INFO",
            "body": {"stringValue": body},
            "attributes": [
                {"key": "log_type", "value": {"stringValue": "atuin_history"}},
                {"key": "exit_code", "value": {"intValue": int(exit_code or 0)}},
                {"key": "cwd", "value": {"stringValue": cwd_clean}},
                {"key": "command", "value": {"stringValue": cmd_clean}},
            ]
        })

    payload = {
        "resourceLogs": [{
            "resource": _resource(),
            "scopeLogs": [{
                "scope": {"name": "atuin-forwarder", "version": "1.0"},
                "logRecords": log_records,
            }]
        }]
    }

    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        OTLP_LOGS_ENDPOINT,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST"
    )

    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return 200 <= resp.status < 300
    except Exception as e:
        print(f"[atuin-forwarder] Błąd wysyłania do {OTLP_LOGS_ENDPOINT}: {e}", file=sys.stderr)
        return False


def load_cursor() -> Optional[int]:
    if os.path.exists(CURSOR_PATH):
        try:
            with open(CURSOR_PATH, "r", encoding="utf-8") as f:
                val = f.read().strip()
                if val:
                    return int(val)
        except Exception:
            pass
    return None


def save_cursor(ts: int):
    tmp = CURSOR_PATH + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(str(ts))
        os.replace(tmp, CURSOR_PATH)
    except Exception as e:
        print(f"[atuin-forwarder] Nie udało się zapisać kursora: {e}", file=sys.stderr)


def open_db() -> sqlite3.Connection:
    if not os.path.exists(DB_PATH):
        raise FileNotFoundError(f"Baza Atuin nie istnieje: {DB_PATH}")
    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True, check_same_thread=False)
    conn.execute("PRAGMA journal_mode=WAL")
    return conn


def main():
    print(f"[atuin-forwarder] Start. DB={DB_PATH} host={HOSTNAME}", flush=True)
    print(f"[atuin-forwarder] Logs -> {OTLP_LOGS_ENDPOINT}", flush=True)

    waited = 0
    while not os.path.exists(DB_PATH):
        if waited == 0:
            print(f"[atuin-forwarder] Czekam na pojawienie się bazy: {DB_PATH}", flush=True)
        time.sleep(2)
        waited += 2
        if waited > 120:
            print("[atuin-forwarder] BŁĄD: Baza Atuin nie pojawiła się w ciągu 2 minut. Wyjście.", file=sys.stderr)
            sys.exit(1)

    conn = open_db()

    last_ts = load_cursor()
    if last_ts is None:
        # Przy pierwszym uruchomieniu sprawdzamy, czy baza jest niewielka (<50k wpisów).
        # Jeśli tak, przesyłamy całą dostępną historię, aby nie tracić poprzednich dni.
        try:
            count = conn.execute("SELECT count() FROM history").fetchone()[0]
            if count <= 50000:
                last_ts = 0
                print(f"[atuin-forwarder] Pierwsze uruchomienie: wysyłanie pełnej historii ({count} wpisów)", flush=True)
            else:
                # W przypadku olbrzymich baz zaczynamy od ostatnich 7 dni
                seven_days_ago_ns = int((time.time() - 7 * 86400) * 1e9)
                last_ts = seven_days_ago_ns
                print(f"[atuin-forwarder] Pierwsze uruchomienie: wysyłanie historii z ostatnich 7 dni", flush=True)
        except Exception:
            last_ts = 0

    print(f"[atuin-forwarder] Startujemy od timestamp={last_ts} (kursor: {CURSOR_PATH})", flush=True)

    while True:
        try:
            rows = conn.execute(
                "SELECT timestamp, cwd, command, exit FROM history "
                "WHERE timestamp > ? ORDER BY timestamp ASC LIMIT ?",
                (last_ts, BATCH_SIZE)
            ).fetchall()

            if rows:
                ok = _send_batch(rows)
                if ok:
                    last_ts = max(r[0] for r in rows)
                    save_cursor(last_ts)
                    print(f"[atuin-forwarder] Wysłano {len(rows)} poleceń (ts do {last_ts})", flush=True)
                    # Jeśli pobraliśmy pełną paczkę BATCH_SIZE, natychmiast próbujemy kolejną bez sleepa
                    if len(rows) == BATCH_SIZE:
                        continue
                else:
                    time.sleep(RETRY_INTERVAL)
                    continue

        except sqlite3.OperationalError as e:
            print(f"[atuin-forwarder] Błąd SQLite: {e} — ponowne łączenie...", file=sys.stderr)
            try:
                conn.close()
            except Exception:
                pass
            time.sleep(3)
            conn = open_db()
        except Exception as e:
            print(f"[atuin-forwarder] Nieoczekiwany błąd pętli: {e}", file=sys.stderr)

        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
