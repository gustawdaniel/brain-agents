#!/usr/bin/env bash
# Brain OS — instalator kolektorów telemetrii stacji.
#
# Nie wymaga repozytorium, kompilacji ani Dockera: pobiera gotowy bundle
# (skrypty Pythona + prebuilt binarki) z serwera Brain OS w Twoim tailnecie.
#
#   curl -fsSL http://<host>/agents/install.sh -o /tmp/brain-install.sh
#   bash /tmp/brain-install.sh window-tracker --server <host>
#
# Komponenty: window-tracker | keylogger | browser | atuin | all
# Platformy:  Linux (systemd) i macOS (launchd). Klawiatura na macOS wymaga
#             uprawnienia Input Monitoring — instalator podaje dokładną ścieżkę.
# Opcje:
#   --server <host>     host Twojego serwera (wymagane), np. brain
#   --device <nazwa>    nazwa urządzenia w danych (domyślnie hostname)
#   --password <hasło>  hasło ClickHouse dla historii WWW (brain_ingest)
#   --no-start          zainstaluj, ale nie uruchamiaj usług
#   -h, --help          ta pomoc
set -euo pipefail

SERVER=""
COMPONENTS=()
DEVICE="$(hostname -s 2>/dev/null || echo device)"
CH_PASSWORD=""
NO_START=0

usage() {
	sed -n '2,/^set -euo/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
	case "$1" in
		window-tracker|keylogger|browser|atuin|all) COMPONENTS+=("$1"); shift ;;
		--server) SERVER="${2:-}"; shift 2 ;;
		--server=*) SERVER="${1#*=}"; shift ;;
		--device) DEVICE="${2:-}"; shift 2 ;;
		--device=*) DEVICE="${1#*=}"; shift ;;
		--password) CH_PASSWORD="${2:-}"; shift 2 ;;
		--password=*) CH_PASSWORD="${1#*=}"; shift ;;
		--no-start) NO_START=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Nieznany argument: $1" >&2; usage >&2; exit 1 ;;
	esac
done

if [ ${#COMPONENTS[@]} -eq 0 ]; then
	echo "BŁĄD: podaj komponent: window-tracker | keylogger | browser | atuin | all" >&2
	usage >&2
	exit 1
fi
if [ -z "$SERVER" ]; then
	echo "BŁĄD: podaj --server <host>, np. --server brain (nazwa z Twojego tailnetu)" >&2
	exit 1
fi

# Tolerancyjnie: ktoś poda http://brain/, wyciągamy sam host.
SERVER="${SERVER#http://}"
SERVER="${SERVER#https://}"
SERVER="${SERVER%/}"
SERVER="${SERVER%%/*}"
BASE="http://${SERVER}/agents"
# `--server` może zawierać port (przydatne w testach), ale kolektory mają stałe
# porty (4318 OTLP, 8123 ClickHouse) — do nich bierzemy sam host.
BRAIN_HOST="${SERVER%%:*}"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

echo "== pobieranie bundle z ${BASE}/bundle.tar.gz"
curl -fsSL "${BASE}/bundle.tar.gz" -o "${TMP}/bundle.tar.gz"
tar -xzf "${TMP}/bundle.tar.gz" -C "${TMP}"
ROOT="${TMP}/bundle"
[ -d "${ROOT}/lib" ] || { echo "BŁĄD: bundle nie zawiera lib/ — uszkodzony plik?" >&2; exit 1; }

export BRAIN_SERVER="$SERVER"
export BRAIN_HOST="$BRAIN_HOST"
export BRAIN_DEVICE="$DEVICE"
export BRAIN_CH_PASSWORD="$CH_PASSWORD"
export BRAIN_NO_START="$NO_START"
export BRAIN_BIN="${ROOT}/bin"

run_component() {
	# Nazwa komponentu ≠ nazwa pliku (browser → install-browser-sync.sh).
	local script
	case "$1" in
		window-tracker) script=install-window-tracker.sh ;;
		keylogger)      script=install-keylogger.sh ;;
		browser)        script=install-browser-sync.sh ;;
		atuin)          script=install-atuin.sh ;;
		*) echo "BŁĄD: nieznany komponent $1" >&2; exit 1 ;;
	esac
	bash "${ROOT}/lib/${script}"
}

for component in "${COMPONENTS[@]}"; do
	if [ "$component" = "all" ]; then
		# keylogger sam sprawdzi, czy system go obsługuje (tylko Linux).
		run_component window-tracker
		run_component keylogger
		run_component browser
		run_component atuin
	else
		run_component "$component"
	fi
done

echo
echo "✅ Gotowe. Dashboardy: http://${SERVER}/tracker/ · http://${SERVER}/keylogger/ · http://${SERVER}/network/"
