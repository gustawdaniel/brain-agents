#!/usr/bin/env bash
# Historia shella (Atuin) → ClickHouse przez OTLP. Wymaga tylko Pythona 3.
# Linux: systemd --user · macOS: launchd.
set -euo pipefail

: "${BRAIN_HOST:?brak BRAIN_HOST}"
: "${BRAIN_BIN:?brak BRAIN_BIN}"
DEVICE="${BRAIN_DEVICE:-$(hostname -s)}"
BIN_DIR="${HOME}/.local/bin"
DATA_DIR="${HOME}/.local/share/atuin"
OTLP="http://${BRAIN_HOST}:4318/v1/logs"
OS="$(uname -s)"

command -v python3 >/dev/null 2>&1 || {
	echo "BŁĄD: brak python3 — zainstaluj Pythona 3 i uruchom ponownie." >&2
	exit 1
}
PYTHON="$(command -v python3)"

echo "== atuin: kopiowanie daemona do ${BIN_DIR}"
mkdir -p "${BIN_DIR}" "${DATA_DIR}"
install -m 0755 "${BRAIN_BIN}/atuin-otlp-forwarder.py" "${BIN_DIR}/atuin-otlp-forwarder.py"

if [ "$OS" = "Darwin" ]; then
	PLIST="${HOME}/Library/LaunchAgents/com.brain.atuin-forwarder.plist"
	mkdir -p "${HOME}/Library/LaunchAgents"
	cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>com.brain.atuin-forwarder</string>
	<key>ProgramArguments</key>
	<array>
		<string>${PYTHON}</string>
		<string>-u</string>
		<string>${BIN_DIR}/atuin-otlp-forwarder.py</string>
	</array>
	<key>WorkingDirectory</key>
	<string>${DATA_DIR}</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PYTHONUNBUFFERED</key><string>1</string>
		<key>HOST_NAME</key><string>${DEVICE}</string>
		<key>OTLP_LOGS_URL</key><string>${OTLP}</string>
		<key>ATUIN_DB_PATH</key><string>${DATA_DIR}/history.db</string>
		<key>ATUIN_CURSOR_PATH</key><string>${DATA_DIR}/history.db.forwarder-cursor</string>
		<key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
	</dict>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardOutPath</key><string>${DATA_DIR}/forwarder.log</string>
	<key>StandardErrorPath</key><string>${DATA_DIR}/forwarder.err</string>
</dict>
</plist>
PLIST_EOF

	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: nie ładuję agenta launchd)"
	else
		launchctl unload "${PLIST}" 2>/dev/null || true
		launchctl load -w "${PLIST}"
		echo "   agent launchd załadowany: com.brain.atuin-forwarder"
	fi
else
	UNIT_DIR="${HOME}/.config/systemd/user"
	mkdir -p "${UNIT_DIR}"
	cat > "${UNIT_DIR}/atuin-forwarder.service" <<UNIT_EOF
[Unit]
Description=Brain OS Atuin Shell History Forwarder (OTLP -> ClickHouse)
After=default.target

[Service]
Type=simple
ExecStart=${PYTHON} -u ${BIN_DIR}/atuin-otlp-forwarder.py
Environment=PYTHONUNBUFFERED=1
Environment=OTLP_LOGS_URL=${OTLP}
Environment=HOST_NAME=${DEVICE}
Environment=ATUIN_DB_PATH=${DATA_DIR}/history.db
Environment=ATUIN_CURSOR_PATH=${DATA_DIR}/history.db.forwarder-cursor
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT_EOF

	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: nie startuję systemd)"
	else
		systemctl --user daemon-reload
		systemctl --user enable --now atuin-forwarder.service
		echo "   usługa systemd włączona: atuin-forwarder.service"
	fi
fi
