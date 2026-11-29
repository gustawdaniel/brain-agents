#!/usr/bin/env bash
# Kolektor aktywności okien — Linux (systemd --user) i macOS (launchd).
# Wymaga tylko Pythona 3 (stdlib). Nie kompiluje niczego.
set -euo pipefail

: "${BRAIN_HOST:?brak BRAIN_HOST}"
: "${BRAIN_BIN:?brak BRAIN_BIN}"
DEVICE="${BRAIN_DEVICE:-$(hostname -s)}"
OTLP="http://${BRAIN_HOST}:4318/v1/logs"
DATA_DIR="${HOME}/.local/share/window-tracker"
BIN_DIR="${HOME}/.local/bin"
OS="$(uname -s)"

command -v python3 >/dev/null 2>&1 || {
	echo "BŁĄD: brak python3 — zainstaluj Pythona 3 i uruchom ponownie." >&2
	exit 1
}
PYTHON="$(command -v python3)"

echo "== window-tracker: kopiowanie daemona do ${BIN_DIR}"
mkdir -p "${BIN_DIR}" "${DATA_DIR}"
install -m 0755 "${BRAIN_BIN}/window_tracker.py" "${BIN_DIR}/window_tracker.py"

if [ "$OS" = "Darwin" ]; then
	# Pomocnik Swift czyta aktywną aplikację (NSWorkspace) i tytuł okna (Accessibility).
	# Kompilujemy go na miejscu — Command Line Tools ma każdy Mac z Homebrew.
	# Bez niego tracker zbiera same nazwy aplikacji (lsappinfo), bez tytułów okien.
	HELPER="${BIN_DIR}/mac_window_helper"
	if command -v swiftc >/dev/null 2>&1; then
		echo "== window-tracker: kompilacja mac_window_helper"
		swiftc -O "${BRAIN_BIN}/mac_window_helper.swift" -o "${HELPER}"
	elif curl -fsSL "https://github.com/gustawdaniel/window-tracker/releases/latest/download/mac_window_helper-darwin-universal" -o "${HELPER}.tmp"; then
		# Bez swiftc: gotowa binarka z wydania window-tracker (budowana w CI).
		mv "${HELPER}.tmp" "${HELPER}" && chmod 0755 "${HELPER}"
		echo "== window-tracker: mac_window_helper z wydania window-tracker"
	else
		rm -f "${HELPER}" "${HELPER}.tmp"
		echo "   UWAGA: brak swiftc i brak dostępu do wydania — będą same nazwy aplikacji, bez tytułów okien."
		echo "   Tytuły: xcode-select --install, potem uruchom instalator ponownie."
	fi

	PLIST="${HOME}/Library/LaunchAgents/com.brain.window-tracker.plist"
	mkdir -p "${HOME}/Library/LaunchAgents"
	cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>com.brain.window-tracker</string>
	<key>ProgramArguments</key>
	<array>
		<string>${PYTHON}</string>
		<string>-u</string>
		<string>${BIN_DIR}/window_tracker.py</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PYTHONUNBUFFERED</key><string>1</string>
		<key>HOST_NAME</key><string>${DEVICE}</string>
		<key>OTLP_LOGS_URL</key><string>${OTLP}</string>
		<key>WINDOW_TRACKER_DATA_DIR</key><string>${DATA_DIR}</string>
		<key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
	</dict>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardOutPath</key><string>${DATA_DIR}/tracker.log</string>
	<key>StandardErrorPath</key><string>${DATA_DIR}/tracker.err</string>
</dict>
</plist>
PLIST_EOF

	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: nie ładuję agenta launchd)"
	else
		launchctl unload "${PLIST}" 2>/dev/null || true
		launchctl load -w "${PLIST}"
		echo "   agent launchd załadowany: com.brain.window-tracker"
	fi
	if [ -x "${HELPER}" ]; then
		echo
		echo "   Tytuły okien wymagają zgody macOS: Ustawienia systemowe → Prywatność i ochrona"
		echo "   → Dostępność → „+” → dodaj (Cmd+Shift+G, wklej ścieżkę):"
		echo "      $("${PYTHON}" -c 'import sys,os; print(os.path.realpath(sys.executable))')"
		echo "   Bez tej zgody zbieramy same nazwy aplikacji."
	fi
else
	UNIT_DIR="${HOME}/.config/systemd/user"
	mkdir -p "${UNIT_DIR}"
	cat > "${UNIT_DIR}/window-tracker.service" <<UNIT_EOF
[Unit]
Description=Brain OS Window Tracker (aktywne okno, czas skupienia)
After=graphical-session.target
PartOf=graphical-session.target

[Service]
Type=simple
ExecStart=${BIN_DIR}/window_tracker.py
Environment=OTLP_LOGS_URL=${OTLP}
Environment=HOST_NAME=${DEVICE}
Environment=WINDOW_TRACKER_DATA_DIR=${DATA_DIR}
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
UNIT_EOF

	systemctl --user daemon-reload
	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: unit zainstalowany, nie włączony)"
	else
		systemctl --user enable --now window-tracker.service
		echo "   usługa window-tracker aktywna (systemctl --user status window-tracker)"
	fi
fi

echo "   cel OTLP: ${OTLP} · urządzenie: ${DEVICE}"
