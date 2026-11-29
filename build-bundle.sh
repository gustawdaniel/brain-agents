#!/usr/bin/env bash
# Składa bundle.tar.gz dla instalatora klienta (`/agents/install.sh`).
#
# Wywoływane w CI (.github/workflows/caddy.yml) — bundle trafia do obrazu
# brain-caddy i jest serwowany pod http://<host>/agents/. Klient nie potrzebuje
# repo ani kompilatora: pobiera gotowe skrypty + prebuilt binarki.
#
# Użycie:  build-bundle.sh [katalog-wynikowy] [katalog-z-binarkami]
#   katalog-wynikowy   domyślnie apps/caddy/agents-dist (kopiowany do obrazu)
#   katalog-z-binarkami  keylogger-{linux,darwin}-{amd64,arm64}
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${1:-${ROOT}/apps/caddy/agents-dist}"
PREBUILT="${2:-}"

BUNDLE="${OUT}/bundle"
rm -rf "${OUT}"
mkdir -p "${BUNDLE}/bin" "${BUNDLE}/lib"

echo "== skrypty kolektorów"
install -m 0755 "${ROOT}/apps/window-tracker/service/window_tracker.py"        "${BUNDLE}/bin/window_tracker.py"
install -m 0644 "${ROOT}/apps/window-tracker/service/mac_window_helper.swift" "${BUNDLE}/bin/mac_window_helper.swift"
install -m 0755 "${ROOT}/apps/network-tracker/src/browser_sync.py"             "${BUNDLE}/bin/browser_sync.py"
install -m 0755 "${ROOT}/apps/key-logger/scripts/keystroke-otlp-forwarder.py"  "${BUNDLE}/bin/keystroke-otlp-forwarder.py"
install -m 0755 "${ROOT}/apps/agents/atuin-otlp-forwarder.py"                 "${BUNDLE}/bin/atuin-otlp-forwarder.py"
install -m 0644 "${ROOT}/apps/key-logger/blacklist.example.txt"                "${BUNDLE}/bin/blacklist.example.txt"

echo "== instalatory"
install -m 0755 "${ROOT}/apps/agents/bundle/install.sh" "${OUT}/install.sh"
cp -p "${ROOT}"/apps/agents/bundle/install.sh "${BUNDLE}/install.sh"
for lib in install-window-tracker.sh install-keylogger.sh install-browser-sync.sh install-atuin.sh; do
	install -m 0755 "${ROOT}/apps/agents/bundle/lib/${lib}" "${BUNDLE}/lib/${lib}"
done

echo "== prebuilt binarki keyloggera"
# Jeśli nie przekazano lokalnych binarek w ${PREBUILT}, pobieramy gotowe
# z publicznego release'u gustawdaniel/key-logger z GitHuba (darmowy hosting).
missing=()
for target in linux-amd64 linux-arm64 darwin-arm64 darwin-amd64; do
	src=""
	if [ -n "${PREBUILT}" ] && [ -f "${PREBUILT}/keylogger-${target}" ]; then
		src="${PREBUILT}/keylogger-${target}"
	else
		cache_dir="${ROOT}/.cache/keylogger-prebuilt"
		mkdir -p "${cache_dir}"
		cached_bin="${cache_dir}/keylogger-${target}"
		if [ ! -f "${cached_bin}" ]; then
			echo "   pobieram ${target} z publicznego wydania gustawdaniel/key-logger..."
			curl -fsSL "https://github.com/gustawdaniel/key-logger/releases/latest/download/keylogger-${target}" -o "${cached_bin}" 2>/dev/null || true
		fi
		if [ -f "${cached_bin}" ] && [ -s "${cached_bin}" ]; then
			src="${cached_bin}"
		fi
	fi

	if [ -n "${src}" ] && [ -f "${src}" ]; then
		install -m 0755 "${src}" "${BUNDLE}/bin/keylogger-${target}"
		echo "   ${target}: $(du -h "${src}" | cut -f1)"
	else
		missing+=("${target}")
	fi
done
if [ "${#missing[@]}" -gt 0 ]; then
	echo "   UWAGA: nie wydano: ${missing[*]} — instalator powie klientowi, że brak binarki" >&2
fi

VERSION="$(git -C "${ROOT}" rev-parse --short HEAD 2>/dev/null || echo dev)"
echo "${VERSION}" > "${BUNDLE}/VERSION"
printf 'bundle Brain OS %s\n' "${VERSION}" > "${OUT}/VERSION"

tar -czf "${OUT}/bundle.tar.gz" -C "${OUT}" bundle
echo "== gotowe: ${OUT}/bundle.tar.gz ($(du -h "${OUT}/bundle.tar.gz" | cut -f1), wersja ${VERSION})"
