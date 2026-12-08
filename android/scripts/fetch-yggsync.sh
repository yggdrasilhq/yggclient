#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

# Fetch a yggsync release binary, verify it against the release SHA256SUMS,
# check that it runs, and only then replace the installed copy atomically.
# VERSION may be a tag (v0.4.3) or "latest".

VERSION="${1:-${YGGSYNC_VERSION:-latest}}"
OUT="${OUT:-$HOME/.local/bin/yggsync}"
YGGSYNC_REPO="${YGGSYNC_REPO:-https://github.com/yggdrasilhq/yggsync}"
ASSET="${YGGSYNC_ASSET:-yggsync-android-arm64}"

log(){ printf "[%s] %s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

if [[ "$VERSION" == "latest" ]]; then
  VERSION="$(curl -sI --max-time 30 "${YGGSYNC_REPO%/}/releases/latest" \
    | tr -d '\r' | awk -F/ 'tolower($1) ~ /^location:/ {print $NF}')"
  [[ -n "$VERSION" ]] || { log "could not resolve the latest release"; exit 1; }
fi
BASE="${YGGSYNC_REPO%/}/releases/download/${VERSION}"

mkdir -p "$(dirname "$OUT")"
tmp="${OUT}.download"
sums="${OUT}.sha256sums"
trap 'rm -f "$tmp" "$sums"' EXIT

log "Downloading yggsync ${VERSION} (${ASSET})"
curl -L --fail --silent --show-error --max-time 300 "$BASE/$ASSET" -o "$tmp"
curl -L --fail --silent --show-error --max-time 60 "$BASE/SHA256SUMS" -o "$sums"

want="$(awk -v a="$ASSET" '$2 ~ ("(^|/)" a "$") {print $1}' "$sums")"
got="$(sha256sum "$tmp" | awk '{print $1}')"
if [[ -z "$want" || "$want" != "$got" ]]; then
  log "checksum mismatch for ${ASSET} ${VERSION}; keeping the installed binary"
  exit 1
fi
chmod +x "$tmp"
if ! "$tmp" -version >/dev/null 2>&1; then
  log "downloaded binary does not run; keeping the installed binary"
  exit 1
fi
[[ -x "$OUT" ]] && cp -p "$OUT" "${OUT}.prev"
mv "$tmp" "$OUT"
log "Installed yggsync ${VERSION} to $OUT (previous copy kept as ${OUT}.prev)"
