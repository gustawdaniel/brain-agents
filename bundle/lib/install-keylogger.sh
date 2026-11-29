#!/usr/bin/env bash
# Kolektor klawiatury — Linux (evdev) i macOS (CGEventTap przez rdev).
# Binarka przychodzi prebuilt z /agents/ — klient nie ma repo ani kompilatora.
#   Linux:  systemd --user + grupa 'input'
#   macOS:  launchd (LaunchAgents) + uprawnienie „Input Monitoring”
set -euo pipefail

: "${BRAIN_HOST:?brak BRAIN_HOST}"
: "${BRAIN_BIN:?brak BRAIN_BIN}"
DEVICE="${BRAIN_DEVICE:-$(hostname -s)}"
LOGS_URL="http://${BRAIN_HOST}:4318/v1/logs"
METRICS_URL="http://${BRAIN_HOST}:4318/v1/metrics"

BIN_DIR="${HOME}/.local/bin"
DATA_DIR="${HOME}/.local/share/rust-keylogger"
DB_PATH="${DATA_DIR}/keylog.db"
CFG_DIR="${HOME}/.config/rust-keylogger"
BLACKLIST="${CFG_DIR}/blacklist.txt"

OS="$(uname -s)"
case "$(uname -m)" in
	x86_64|amd64) ARCH=amd64 ;;
	aarch64|arm64) ARCH=arm64 ;;
	*) echo "BŁĄD: nieobsługiwana architektura $(uname -m) — dostępne są amd64 i arm64." >&2; exit 1 ;;
esac

command -v python3 >/dev/null 2>&1 || {
	echo "BŁĄD: brak python3 (potrzebny forwarder OTLP)." >&2
	echo "      macOS: uruchom 'xcode-select --install'. Linux: doinstaluj pakiet python3." >&2
	exit 1
}

mkdir -p "${BIN_DIR}" "${DATA_DIR}" "${CFG_DIR}"
install -m 0755 "${BRAIN_BIN}/keystroke-otlp-forwarder.py" "${BIN_DIR}/keystroke-otlp-forwarder.py"
# Blacklista MUSI istnieć po instalacji: bez niej keylogger zapisuje wszystko,
# a błąd `cat: .../blacklist.txt: No such file` sugeruje, że instalacja padła.
if [ ! -f "${BLACKLIST}" ]; then
	if [ -f "${BRAIN_BIN}/blacklist.example.txt" ]; then
		install -m 0644 "${BRAIN_BIN}/blacklist.example.txt" "${BLACKLIST}"
		echo "   blacklist: ${BLACKLIST} (z blacklist.example.txt)"
	else
		cat > "${BLACKLIST}" <<'BLACKLIST_EOF'
# Wzorce tytułów okien, w których NIE zapisujemy klawiszy — jedna fraza na linię.
# Dopisuj własne (np. nazwę menedżera haseł); reload co 30 s, bez restartu.
1Password
Bitwarden
KeePassXC
BLACKLIST_EOF
		echo "   blacklist: ${BLACKLIST} (domyślna, bundle bez przykładu)"
	fi
fi

# ---------------------------------------------------------------- macOS ------
install_darwin() {
	local src="${BRAIN_BIN}/keylogger-darwin-${ARCH}"
	if [ ! -f "${src}" ]; then
		echo "BŁĄD: bundle nie zawiera binarki dla darwin-${ARCH} (${src})." >&2
		if [ "${ARCH}" = "amd64" ]; then
			echo "      Mac z procesorem Intel — wydanie dla darwin-amd64 nie zostało opublikowane." >&2
		fi
		echo "      Zgłoś to operatorowi; nie kompiluj niczego sam." >&2
		exit 1
	fi

	echo "== keylogger: instalacja binarki (darwin-${ARCH}) i forwardera"
	install -m 0755 "${src}" "${BIN_DIR}/rust-keylogger"

	local plist_dir="${HOME}/Library/LaunchAgents"
	mkdir -p "${plist_dir}"

	# 1) Keylogger — CGEventTap, zapis do SQLite. KeepAlive, bo bez uprawnienia
	#    TCC proces kończy się błędem i musi sam wrócić po jego nadaniu.
	cat > "${plist_dir}/com.brain.keylogger.plist" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.brain.keylogger</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_DIR}/rust-keylogger</string>
    </array>
    <key>WorkingDirectory</key>
    <string>${DATA_DIR}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>KEYLOGGER_DB_PATH</key>
        <string>${DB_PATH}</string>
        <key>KEYLOGGER_BLACKLIST_PATH</key>
        <string>${BLACKLIST}</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${DATA_DIR}/keylogger.log</string>
    <key>StandardErrorPath</key>
    <string>${DATA_DIR}/keylogger.err</string>
</dict>
</plist>
PLIST_EOF

	# 2) Forwarder — SQLite → OTLP ingest (logi + metryki CPM).
	cat > "${plist_dir}/com.brain.keystroke-forwarder.plist" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.brain.keystroke-forwarder</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/python3</string>
        <string>${BIN_DIR}/keystroke-otlp-forwarder.py</string>
    </array>
    <key>WorkingDirectory</key>
    <string>${DATA_DIR}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>KEYLOGGER_DB_PATH</key>
        <string>${DB_PATH}</string>
        <key>OTLP_LOGS_URL</key>
        <string>${LOGS_URL}</string>
        <key>OTLP_METRICS_URL</key>
        <string>${METRICS_URL}</string>
        <key>HOST_NAME</key>
        <string>${DEVICE}</string>
        <key>PYTHONUNBUFFERED</key>
        <string>1</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${DATA_DIR}/forwarder.log</string>
    <key>StandardErrorPath</key>
    <string>${DATA_DIR}/forwarder.err</string>
</dict>
</plist>
PLIST_EOF

	if [ "${BRAIN_NO_START:-0}" = "1" ]; then
		echo "   (--no-start: plisty zapisane w ${plist_dir}, nie wczytane)"
		return 0
	fi

	# Stary agent tej samej maszyny (np. wcześniejsza instalacja pod inną etykietą)
	# trzyma blokadę /tmp/rust-keylogger-rdev.lock — druga kopia nic nie zapisze.
	local other
	other="$(launchctl list 2>/dev/null | awk '$3 ~ /keylogger/ && $3 != "com.brain.keylogger" {print $3}')"
	if [ -n "${other}" ]; then
		echo "   UWAGA: działa już inny agent klawiatury (${other})." >&2
		echo "   Zatrzymaj go, żeby nie dublować zbierania: launchctl bootout gui/$(id -u)/${other}" >&2
	fi

	for label in com.brain.keylogger com.brain.keystroke-forwarder; do
		launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
		launchctl bootstrap "gui/$(id -u)" "${plist_dir}/${label}.plist" 2>/dev/null \
			|| launchctl load -w "${plist_dir}/${label}.plist"
	done

	# Sprawdź, czy keylogger faktycznie wystartował — bez TCC proces pada od razu.
	sleep 2
	local pid
	pid="$(launchctl list 2>/dev/null | awk '$3 == "com.brain.keylogger" {print $1}')"
	if [ -z "${pid}" ] || [ "${pid}" = "-" ]; then
		cat >&2 <<MSG

⚠️  Keylogger wystartował, ale od razu się zatrzymał — brakuje uprawnienia macOS.
    System Settings → Privacy & Security → Input Monitoring → „+”:
    Finderze wciśnij ⌘⇧G, wklej ścieżkę i przeciągnij plik na listę:

        ${BIN_DIR}/rust-keylogger

    Potem uruchom ponownie:

        launchctl kickstart -k gui/$(id -u)/com.brain.keylogger

    Diagnostyka: tail -20 ${DATA_DIR}/keylogger.err

MSG
	else
		echo "   keylogger PID ${pid} · cel OTLP: ${LOGS_URL}"
		echo "   sprawdź po chwili: sqlite3 ${DB_PATH} 'select count(*) from keystrokes'"
	fi
	echo "   forwarder: launchctl list | grep com.brain.keystroke-forwarder"
	echo "   blacklist okien z hasłami: ${BLACKLIST}"
}

# ---------------------------------------------------------------- Linux ------
install_linux() {
	local src="${BRAIN_BIN}/keylogger-linux-${ARCH}"
	if [ ! -f "${src}" ]; then
		echo "BŁĄD: bundle nie zawiera binarki dla linux-${ARCH} (${src})." >&2
		echo "      Zgłoś to operatorowi — build dla tej architektury nie został wydany." >&2
		exit 1
	fi

	echo "== keylogger: instalacja binarki (linux-${ARCH}) i forwardera"
	install -m 0755 "${src}" "${BIN_DIR}/brain-keylogger"

	local unit_dir="${HOME}/.config/systemd/user"
	mkdir -p "${unit_dir}"

	cat > "${unit_dir}/brain-keylogger.service" <<UNIT_EOF
[Unit]
Description=Brain OS Keylogger (evdev → SQLite)

[Service]
Type=simple
ExecStart=${BIN_DIR}/brain-keylogger
Environment=KEYLOGGER_DB_PATH=${DB_PATH}
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
UNIT_EOF

	cat > "${unit_dir}/brain-keystroke-forwarder.service" <<UNIT_EOF
[Unit]
Description=Brain OS Keystroke OTLP Forwarder (SQLite → OTLP)
After=brain-keylogger.service
Wants=brain-keylogger.service

[Service]
Type=simple
ExecStart=${BIN_DIR}/keystroke-otlp-forwarder.py
Environment=KEYLOGGER_DB_PATH=${DB_PATH}
Environment=OTLP_LOGS_URL=${LOGS_URL}
Environment=OTLP_METRICS_URL=${METRICS_URL}
Environment=HOST_NAME=${DEVICE}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
UNIT_EOF

	systemctl --user daemon-reload

	if id -nG "${USER}" | tr ' ' '\n' | grep -qx input; then
		if [ "${BRAIN_NO_START:-0}" = "1" ]; then
			echo "   (--no-start: unity zainstalowane, nie włączone)"
		else
			systemctl --user enable --now brain-keylogger.service
			systemctl --user enable --now brain-keystroke-forwarder.service
			echo "   obie usługi aktywne (systemctl --user status brain-keylogger)"
		fi
	else
		cat >&2 <<MSG

⚠️  Twoje konto nie jest w grupie 'input', więc proces nie może czytać klawiatury.
    Wykonaj raz i wyloguj się / zaloguj ponownie:

        sudo usermod -aG input ${USER}

    Potem dokończ:

        systemctl --user enable --now brain-keylogger brain-keystroke-forwarder

MSG
	fi

	echo "   cel OTLP: ${LOGS_URL} · baza: ${DB_PATH}"
	echo "   blacklist okien z hasłami: ${BLACKLIST}"
}

case "${OS}" in
	Darwin) install_darwin ;;
	Linux)  install_linux ;;
	*) echo "BŁĄD: nieobsługiwany system ${OS} — kolektor klawiatury jest na Linux i macOS." >&2; exit 1 ;;
esac
