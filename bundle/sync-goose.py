#!/usr/bin/env python3
"""Synchronizuje lokalne sesje Goose do LLM Archive na serwerze Brain OS."""
import json
import os
import sqlite3
import sys
import urllib.request
from pathlib import Path

CANDIDATE_PATHS = [
    Path.home() / ".local" / "share" / "goose" / "sessions" / "sessions.db",
    Path.home() / "Library" / "Application Support" / "goose" / "sessions" / "sessions.db",
    Path.home() / "Library" / "Application Support" / "Block" / "goose" / "sessions" / "sessions.db",
]

db_path = None
for p in CANDIDATE_PATHS:
    if p.is_file():
        db_path = p
        break

if not db_path:
    print("❌ Nie znaleziono bazy Goose. Sprawdzone ścieżki:")
    for p in CANDIDATE_PATHS:
        print(f"  - {p}")
    sys.exit(1)

print(f"📂 Znaleziono bazę Goose: {db_path}")

SERVER_URL = os.environ.get("BRAIN_SERVER_URL", "http://llm-archive")
INGEST_URL = f"{SERVER_URL.rstrip('/')}/api/v1/ingest"

# Próba załadowania lokalnego GooseNormalizer z repozytorium (dla precyzyjnych tokenów i per-message usage)
normalizer = None
try:
    repo_root = Path(__file__).resolve().parent.parent.parent.parent
    llm_archive_dir = repo_root / "apps" / "llm-archive"
    if llm_archive_dir.is_dir() and str(llm_archive_dir) not in sys.path:
        sys.path.insert(0, str(llm_archive_dir))
    from src.normalizers import GooseNormalizer
    normalizer = GooseNormalizer()
    print("✨ Aktywny lokalny GooseNormalizer (precyzyjna akumulacja tokenów i metryki per-wiadomość)")
except Exception:
    normalizer = None

try:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    cur = conn.cursor()
    cur.execute("SELECT * FROM sessions ORDER BY updated_at ASC")
    sessions = [dict(r) for r in cur.fetchall()]
except Exception as e:
    print(f"❌ Błąd odczytu bazy Goose: {e}")
    sys.exit(1)

if not sessions:
    print("ℹ️ Brak zapisanych sesji w bazie Goose.")
    sys.exit(0)

print(f"🚀 Znaleziono {len(sessions)} sesji. Rozpoczynam wysyłkę do LLM Archive ({INGEST_URL})...\n")

def clean_val(v):
    if isinstance(v, (bytes, bytearray)):
        return v.decode("utf-8", errors="replace")
    return v

success_count = 0
for idx, s in enumerate(sessions, 1):
    sess_id = s.get("id")
    sess_name = (s.get("name") or s.get("description") or f"Sesja {str(sess_id)[:8]}").strip()
    cur.execute("SELECT * FROM messages WHERE session_id = ? ORDER BY id ASC", (sess_id,))
    msgs = [dict(r) for r in cur.fetchall()]
    if not msgs:
        # Puste sesje (np. uruchomione CLI bez wiadomości) pomijamy
        continue

    s_clean = {k: clean_val(v) for k, v in s.items()}
    msgs_clean = [{k: clean_val(v) for k, v in m.items()} for m in msgs]
    device_name = os.environ.get("DEVICE_NAME", os.uname().nodename)

    payload = None
    if normalizer:
        try:
            conv = normalizer.parse(
                {"session": s_clean, "messages": msgs_clean},
                {"device": device_name, "session_id": str(sess_id)}
            )
            payload = {
                "platform": "goose",
                "external_id": str(sess_id),
                "raw_data": [m.model_dump(mode="json") for m in conv.messages],
                "metadata": {
                    "device": device_name,
                    "title": conv.title,
                    "model": conv.model,
                    "project_path": conv.project_path,
                    "session_id": conv.external_id,
                    "token_summary": conv.raw_metadata.get("token_summary"),
                    "cost_usd": conv.raw_metadata.get("cost_usd"),
                }
            }
        except Exception as norm_err:
            pass

    if not payload:
        payload = {
            "platform": "goose",
            "external_id": str(sess_id),
            "raw_data": {
                "session": s_clean,
                "messages": msgs_clean,
            },
            "metadata": {
                "device": device_name,
            }
        }

    req_data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        INGEST_URL,
        data=req_data,
        headers={"Content-Type": "application/json"}
    )

    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            if resp.status == 200:
                print(f"  [{idx}/{len(sessions)}] ✓ {sess_name} ({len(msgs)} wiadomości)")
                success_count += 1
            else:
                print(f"  [{idx}/{len(sessions)}] ⚠️ HTTP {resp.status}: {sess_name}")
    except Exception as ex:
        print(f"  [{idx}/{len(sessions)}] ❌ Błąd '{sess_name}': {ex}")

conn.close()
print(f"\n🎉 Gotowe! Zsynchronizowano {success_count}/{len(sessions)} sesji do LLM Archive.")
