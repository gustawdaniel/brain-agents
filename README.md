# 📦 Instalatory kolektorów dla klienta (`/agents/`)

Klient nie ma dostępu do repo (jest prywatne), więc **nie może nic kompilować ani
klonować**. Ten katalog buduje gotowy bundle, który każda instalacja serwuje sama
pod `http://<host>/agents/`.

```
apps/agents/
├── build-bundle.sh          # składa bundle.tar.gz (w CI: .github/workflows/caddy.yml)
├── atuin-otlp-forwarder.py  # demon OTLP forwardera historii shella (czysty Python stdlib)
└── bundle/
    ├── install.sh           # pobiera bundle z serwera i woła wybrany instalator
    └── lib/
        ├── install-window-tracker.sh   # systemd (Linux) / launchd (macOS)
        ├── install-keylogger.sh        # evdev (Linux) / CGEventTap (macOS)
        ├── install-browser-sync.sh     # systemd timer / launchd StartInterval
        └── install-atuin.sh            # OTLP forwarder SQLite -> ClickHouse (Linux / macOS)
```

## Jak to działa

1. CI buduje binarki keyloggera: `linux-amd64`/`linux-arm64` w kontenerach
   `rust:1-alpine` pod QEMU (evdev) oraz `darwin-arm64`/`darwin-amd64` natywnie
   na runnerze macOS (CGEventTap przez `rdev`). Potem składa bundle.
2. Bundle trafia do obrazu `brain-caddy` (`COPY agents-dist/ /srv/agents/`)
   i jest serwowany przez Caddy pod `/agents/`.
3. Klient robi jedno:

```bash
curl -fsSL http://<host>/agents/install.sh -o /tmp/brain-agents.sh
bash /tmp/brain-agents.sh all --server <host>
```

## Zasady

- **Zero kompilacji po stronie klienta.** Pythońskie kolektory to skrypty z biblioteki
  standardowej; keylogger to prebuilt binarka. `make install` w repo zostaje tylko
  dla rozwoju.
- **Idempotencja.** Ponowne uruchomienie instalatora nadpisuje pliki i jednostki,
  potem restartuje usługi.
- **Fail loudly.** Brak `python3`, brak binarki dla architektury, brak hasła
  ClickHouse — instalator kończy się czytelnym błędem, nie cichym sukcesem.
- **Hasło w plikach 0600.** `~/.config/brain/browser-sync.env` (Linux) i plist
  launchd (macOS) zawierają hasło `brain_ingest`, więc instalator ustawia im `0600`.

## Ręczny build (dev)

```bash
# standardowy build bundle (automatycznie dociąga oficjalne binarki z release gustawdaniel/key-logger)
bash apps/agents/build-bundle.sh /tmp/agents-dist

# opcjonalnie: z lokalnie skompilowanymi binarkami (np. po zmianach w kodzie Rust)
mkdir -p prebuilt

# Linux (evdev) — po jednym runie na architekturę
for arch in amd64 arm64; do
  docker run --rm --platform "linux/${arch}" \
    -v "$PWD/apps/key-logger/rust-keylogger-xinput2:/src" -w /src rust:1-alpine \
    sh -c 'apk add --no-cache build-base >/dev/null && cargo build --release'
  cp apps/key-logger/rust-keylogger-xinput2/target/release/rust-keylogger \
     "prebuilt/keylogger-linux-${arch}"
done

# macOS (CGEventTap) — tylko na Macu; amd64 to cross-compile z Apple Silicon
(cd apps/key-logger/rust-keylogger-rdev && \
  rustup target add aarch64-apple-darwin x86_64-apple-darwin && \
  cargo build --release --locked --target aarch64-apple-darwin && \
  cargo build --release --locked --target x86_64-apple-darwin)
cp apps/key-logger/rust-keylogger-rdev/target/aarch64-apple-darwin/release/rust-keylogger-rdev \
   prebuilt/keylogger-darwin-arm64
cp apps/key-logger/rust-keylogger-rdev/target/x86_64-apple-darwin/release/rust-keylogger-rdev \
   prebuilt/keylogger-darwin-amd64

bash apps/agents/build-bundle.sh /tmp/agents-dist prebuilt

# lokalny test instalatora (serwuje /agents tak jak Caddy)
ln -s /tmp/agents-dist /tmp/www/agents && (cd /tmp/www && python3 -m http.server 8899)
HOME=/tmp/fakehome bash /tmp/www/agents/install.sh window-tracker --server 127.0.0.1:8899 --no-start
```

## Klawiatura: dwie binarki, jeden interfejs

| Platforma | Binarka w bundle | Źródło | Uprawnienia |
|---|---|---|---|
| Linux | `keylogger-linux-{amd64,arm64}` | `rust-keylogger-xinput2` (evdev) | grupa `input` |
| macOS | `keylogger-darwin-{arm64,amd64}` | `rust-keylogger-rdev` (CGEventTap) | **Input Monitoring** (TCC) |

Instalator wykrywa system i architekturę sam. Na macOS zapisuje dwa plisty w
`~/Library/LaunchAgents` (`com.brain.keylogger`, `com.brain.keystroke-forwarder`),
ładuje je przez `launchctl bootstrap` i **sprawdza po 2 s, czy proces żyje** — bez
zgody TCC keylogger od razu pada, więc instalator od razu drukuje instrukcję
(Settings → Privacy & Security → Input Monitoring, plik `~/.local/bin/rust-keylogger`).
Po nadaniu zgody: `launchctl kickstart -k gui/$(id -u)/com.brain.keylogger`.

Uwaga przy aktualizacjach: nowa binarka ma inny podpis ad-hoc, więc macOS może
unieważnić zgodę — po podmianie binarki sprawdź listę Input Monitoring.

## Znany dług

- **Mac z procesorem Intel**: binarka `darwin-amd64` powstaje przez
  cross-compile na runnerze arm64; jeśli wydanie jej nie zawiera, instalator
  kończy się błędem (nie udaje sukcesu).
- **Wayland**: binarka to crate `rust-keylogger-xinput2`, który od 2025 czyta
  `evdev` (`src/evdev_logger.rs`) i zapisuje SQLite — działa pod Waylandem, ale
  nazwa katalogu/crate'a jest historyczna.
