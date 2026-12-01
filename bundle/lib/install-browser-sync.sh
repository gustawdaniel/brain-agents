#!/usr/bin/env bash
# Historia przeglądarki → ClickHouse (Safari, Brave, Chrome, Chromium, Zen). Tylko Python 3.
# Linux: systemd --user + timer · macOS: launchd z StartInterval.
set -euo pipefail

: "${BRAIN_HOST:?brak BRAIN_HOST}"
: "${BRAIN_BIN:?brak BRAIN_BIN}"
DEVICE="${BRAIN_DEVICE:-$(hostname -s)}"
BIN_DIR="${HOME}/.local/bin"
CFG_DIR="${HOME}/.config/brain"
CH_URL="http://${BRAIN_HOST}:8123"
OS="$(uname -s)"

command -v python3 >/dev/null 2>&1 || {
	echo "BŁĄD: brak python3 — zainstaluj Pythona 3 i uruchom ponownie." >&2
	exit 1
}

if [ -z "${BRAIN_CH_PASSWORD:-}" ]; then
	cat >&2 <<MSG

⚠️  Brak hasła ClickHouse (--password). Bez niego kolektor nic nie zapisze.
    Hasło jest na Twoim serwerze (konto brain_ingest):

        ssh root@${BRAIN_HOST} cat /etc/brain/secrets/events.ingest_password

    i uruchom instalator ponownie z --password '<hasło>'.

MSG
	exit 1
fi

echo "== browser-sync: kopiowanie skryptu i konfiguracja"
mkdir -p "${BIN_DIR}" "${CFG_DIR}"
install -m 0755 "${BRAIN_BIN}/browser_sync.py" "${BIN_DIR}/browser_sync.py"

ENV_FILE="${CFG_DIR}/browser-sync.env"
umask 077
cat > "${ENV_FILE}" <<ENV_EOF
CLICKHOUSE_URL=${CH_URL}
CLICKHOUSE_USER=brain_ingest
CLICKHOUSE_PASSWORD=${BRAIN_CH_PASSWORD}
CLICKHOUSE_TABLE=brain_events.web_history
HOST_NAME=${DEVICE}
ENV_EOF
umask 022

if [ "$OS" = "Darwin" ]; then
	PLIST="${HOME}/Library/LaunchAgents/com.brain.browser-sync.plist"
	mkdir -p "${HOME}/Library/LaunchAgents"
	# launchd nie czyta plików .env — wstawiamy wartości wprost do pliku agenta.
	cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>com.brain.browser-sync</string>
	<key>ProgramArguments</key>
	<array>
		<string>$(command -v python3)</string>
		<string>${BIN_DIR}/browser_sync.py</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>CLICKHOUSE_URL</key><string>${CH_URL}</string>
		<key>CLICKHOUSE_USER</key><string>brain_ingest</string>
		<key>CLICKHOUSE_PASSWORD</key><string>${BRAIN_CH_PASSWORD}</string>
		<key>CLICKHOUSE_TABLE</key><string>brain_events.web_history</string>
		<key>HOST_NAME</key><string>${DEVICE}</string>
	</dict>
	<key>StartInterval</key><integer>180</integer>
	<key>RunAtLoad</key><true/>
	<key>Nice</key><integer>19</integer>
	<key>StandardOutPath</key><string>${HOME}/Library/Logs/brain-browser-sync.log</string>
	<key>StandardErrorPath</key><string>${HOME}/Library/Logs/brain-browser-sync.err</string>
</dict>
</plist>
PLIST_EOF
	chmod 600 "${PLIST}"   # zawiera hasło
	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: agent zainstalowany, nie załadowany)"
	else
		launchctl unload "${PLIST}" 2>/dev/null || true
		launchctl load -w "${PLIST}"
		echo "   agent launchd załadowany: com.brain.browser-sync (co 180 s)"
	fi
	echo "   ℹ️  Dla Safari na macOS: odczyt historii (~/Library/Safari/History.db) wymaga Pełnego dostępu do dysku (Full Disk Access)"
	echo "      dla interpretera Pythona ($(command -v python3)) w: Ustawienia systemowe → Prywatność i ochrona → Pełny dostęp do dysku."
else
	UNIT_DIR="${HOME}/.config/systemd/user"
	mkdir -p "${UNIT_DIR}"
	cat > "${UNIT_DIR}/brain-browser-sync.service" <<UNIT_EOF
[Unit]
Description=Brain OS Browser History Sync (Safari/Brave/Chrome/Chromium/Zen → ClickHouse)
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_DIR}/browser_sync.py
Nice=19
CPUSchedulingPolicy=idle
UNIT_EOF

	cat > "${UNIT_DIR}/brain-browser-sync.timer" <<UNIT_EOF
[Unit]
Description=Brain OS Browser History Sync — co 3 minuty

[Timer]
OnBootSec=2min
OnUnitActiveSec=3min

[Install]
WantedBy=timers.target
UNIT_EOF

	systemctl --user daemon-reload
	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: unit + timer zainstalowane, nie włączone)"
	else
		systemctl --user enable --now brain-browser-sync.timer
		echo "   timer aktywny (systemctl --user list-timers brain-browser-sync.timer)"
	fi
fi

echo "   cel ClickHouse: ${CH_URL} (baza brain_events) · urządzenie: ${DEVICE}"
echo "   test bez zapisu:  set -a; . ${ENV_FILE}; set +a; python3 ${BIN_DIR}/browser_sync.py --dry-run"
