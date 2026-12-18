#!/usr/bin/env bash
# claude-desktop on Arch — one-shot installer / updater.
#
# Fetches the latest official Claude Desktop .deb straight from Anthropic's
# apt repo, verifies it, and lays it down as an isolated, rootless install in
# your home folder. Then applies the Arch-specific adaptation the Debian
# package can't do itself: the pacman dependencies and the compatibility
# symlinks (firmware + virtiofsd) that the app probes for at Debian paths,
# for both amd64 and arm64 — i.e. it makes the .deb behave like a native
# Arch install, Cowork
# included. sudo is used only for those system steps, and only when something
# is actually missing (it prompts for your password then).
#
# Quick install (reads the latest from GitHub):
#   curl -fsSL https://raw.githubusercontent.com/vcostin/claude-desktop-archinstall/main/install.sh | bash
# Pass flags through a pipe with `bash -s --`:
#   curl -fsSL .../install.sh | bash -s -- --force
#
# Usage:
#   ./install.sh              # install or update to the latest
#   ./install.sh --force      # reinstall even if already current
#   ./install.sh --no-cowork  # skip QEMU/virtiofsd Arch adaptation
#   ./install.sh --dir PATH   # install dir (default ~/Apps/claude-desktop)
#   ./install.sh --name ID    # install id for parallel installs (default: dir basename)
#   ./install.sh --deb FILE   # use a local .deb instead of downloading
#   ./install.sh --insecure-skip-verify  # skip GPG signature check (discouraged)
#   ./install.sh --check      # verify repo signature only, then exit (no install)
set -euo pipefail

# ---------------------------------------------------------------- config ----
APP="$HOME/Apps/claude-desktop"
REPO="https://downloads.claude.ai/claude-desktop/apt/stable"
# CPU architecture, mapped to the Debian names the repo serves (amd64, arm64).
case "$(uname -m)" in
  x86_64|amd64)  ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "unsupported CPU architecture: $(uname -m) (repo serves amd64 and arm64)" >&2; exit 1 ;;
esac
VERIFY=1
# Accepted apt-repo signing key fingerprints ("Claude Code Release Signing"),
# space-separated. Verification passes if the Release file is signed by the PRIMARY of
# ANY of these — so during a key rotation you can list old+new together (and
# paste the new armored key into anthropic_keys below) and installs keep working
# through the changeover. The pinned keys are genuine independently: the same
# key ships inside the official .deb's postinst and Anthropic's published
# archive keyring.
PINNED_FPS="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
# Where this script lives upstream, so a `curl | bash` run can drop a copy of
# itself next to the app for future updates.
SELF_URL="https://raw.githubusercontent.com/vcostin/claude-desktop-archinstall/main/install.sh"
DO_COWORK=1
FORCE=0
LOCAL_DEB=""
CHECK_ONLY=0
NAME=""   # install id override (--name); default is the install dir's basename

# ----------------------------------------------------------------- args -----
while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1 ;;
    --no-cowork) DO_COWORK=0 ;;
    --dir) APP="$2"; shift ;;
    --deb) LOCAL_DEB="$2"; shift ;;
    --name) NAME="$2"; shift ;;
    --insecure-skip-verify) VERIFY=0 ;;
    --check) CHECK_ONLY=1 ;;
    -h|--help) sed -n '2,30p' "$0" 2>/dev/null || echo "see https://github.com/vcostin/claude-desktop-archinstall"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

# Install identity — distinguishes parallel installs. Defaults to the install
# dir's basename, so the default ~/Apps/claude-desktop keeps id "claude-desktop"
# and behaves exactly as before. All user-level integration (CLI command,
# .desktop, icon) is named after it. The "primary" install (id claude-desktop)
# owns the shared claude:// URL handler + MIME definitions; a secondary install
# gets a menu entry and CLI command but doesn't claim or remove those.
ID="${NAME:-$(basename "$APP")}"
if [ "$ID" = "claude-desktop" ]; then
  PRIMARY=1; LABEL="Claude"
else
  PRIMARY=0; LABEL="Claude ($ID)"
fi

# --------------------------------------------------------------- helpers ----
c_blue=$'\033[1;34m'; c_grn=$'\033[1;32m'; c_yel=$'\033[1;33m'; c_red=$'\033[1;31m'; c_off=$'\033[0m'
log()  { printf '%s==>%s %s\n' "$c_blue" "$c_off" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '%s  !%s %s\n' "$c_yel" "$c_off" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "required tool missing: $1"; }

# Run a command as root, caching credentials so the password is asked once.
ROOT_PRIMED=0
as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; return; fi
  need sudo
  if [ "$ROOT_PRIMED" -eq 0 ]; then
    log "A system step needs root — enter your sudo password if prompted."
    sudo -v || die "sudo authentication failed"
    ROOT_PRIMED=1
  fi
  sudo "$@"
}

# version_le A B  -> true if A <= B (numeric, dot-separated; uses sort -V)
version_le() { [ "$1" = "$2" ] || [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

# True if $1 is a non-empty fingerprint listed in $PINNED_FPS (the allowlist).
fpr_allowed() { [ -n "$1" ] || return 1; case " $PINNED_FPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# Always needed. Extraction tools (ar/bsdtar/xz) are checked only when we
# actually unpack a .deb, so --check and verify-only runs don't require them.
for t in curl sha256sum sort awk; do need "$t"; done

# --------------------------------------------- pinned signing key(s) --------
# Anthropic "Claude Code Release Signing" public key(s), pinned in-script so
# trust does not depend on fetching a key over the network. To add a key during
# a rotation: append its armored block below the existing one AND add its
# primary fingerprint to PINNED_FPS above (gpg imports every block in the
# stream, and verification accepts any allow-listed primary).
anthropic_keys() {
cat <<'KEY_EOF'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mQINBGnK73ABEACnbytJXkjweYrwIr0aLEFRlH+C0nF44KxFc7gQmJ6PjSPMGZAD
dxZcaixU7zZl8WxEpVO0wLmIH8cf2zGOdyuZg1Yaugk1vHb2b8WBhAGCQJdPgB8W
XquedepEYtk56uP/gCoTjJDUZluEGBHnlnuujSJ4orxEdhSykEoAUfJZGEILPpMd
bphFt/Sn+Eb/TxM5jpKPdwnv8AShNF/1mZU1fWTQq9tRKJUakZj04gdaDFElQXak
CtTij+GT6yoYCARSHwGO+PC/Pr6q4tc+D7LRjxSBvUWDoFSmlqb/PJ1hj9D/7I2O
e4XXniAPWMR56KvxHlzOzrNQdJujbJdSkCwh1ZijkSd3y8ayW5WYUTGdRab99NUw
agzlabe/VVF6kzJ0Scn5q3PihB2Y9Bwo0CKnkYk7a7KT77EWv0Kkq+VHmOtqX3a2
hhX+b6a6ve9rzJ1qZYGj+obv/C3Sx1LzUjAfqVy7RJDf2uAoP5t2g8u/TkSpUxhM
VEjZBkSxYZhMyzQM6t8IgkUfnSrIPTHixbDWARZ4beMOBjxyPZK1nP7OOrNR3TkK
JtwLMQAabURCDnL0PjS0iwBTU4jtumBD1XSULyWuoTvMljrpQr1nV1oDyOt0OLqa
KA2McWtd9PdXhC8y2EIg7TmrTlJLfHYbdmkiCYj4J49Q8HWkN/6WE+RTUwARAQAB
tD5BbnRocm9waWMgQ2xhdWRlIENvZGUgUmVsZWFzZSBTaWduaW5nIDxzZWN1cml0
eUBhbnRocm9waWMuY29tPokCUQQTAQoAOxYhBDHd3iTd+rZ59C170rqpKf8afsrO
BQJpyu9wAhsPBQsJCAcCAiICBhUKCQgLAgQWAgMBAh4HAheAAAoJELqpKf8afsrO
l5IP/2I8X1dFy5xYczWB/coIxGjuzS/V6ByZGZZEJsbr04pmuHiFUykJqPGWGQ6q
U0YF5iEwvEkaagS5m7DzhSEf3FM3Cgafax/6d70tar9Vr1D+w6uPfxetu7u/WYJp
aolIsdh5fTrBh9zSM1Njl8FM8wG8CwZQjS33Oa7d8cwRkgdUWbt6LXgz+cTQNuBn
BgW6Ks7oZFI25dfu0ojDR+aDFJg4+4wZoyDLPvJz1SIrJ5WFGs67zsx9SfS3yZnf
XKmBe+f0dUy+GJ2nFZrXFf99+c0dPEHYO8DCeAHZizjkFrdYtUHdDU0YDYEGkLJa
bE+pgcpkHf5EvsZzHsyDbl95W/eh7pcXMbwkN+W4CBYUE9X4uHhqzWaC5yAVRWUA
1BJ9V4LjZfHPLEJt0I3TxzXiEg9/BVeaTYq9RjaxIFo9Nfk158HqJY6SA5jslBlx
Gv/No8u+xVcze2UJyGVfEIUfm92+0UAIkny3+5cuVV0ICzJxXlXj0CnLM9Lt50wE
p3suVwuBEviCbZ08eAH1Ht8gbBdSsiOkIU8CX3v/scwHHx5q0+NBL6xLrQObg13a
tRXBlKObfElkPN3lTUbUnJOW4U8uSjH8VRP+AujKWMDFe7x0zCs+iYY1mTOvbrTS
9n3CmZUmbynZ+E/QWNENpW/pDNZdWFy43PASmML5FHu4m9Sn
=oqMI
-----END PGP PUBLIC KEY BLOCK-----
KEY_EOF
}

# Fetch the package index and verify it chains from the pinned key:
#   pinned key → InRelease or Release.gpg (GPG signature) → Release → SHA256(Packages).
# Leaves a trusted $TMP/Packages behind. From there each .deb carries its own
# SHA256 in the (now-verified) index, completing the chain to the download.
fetch_verified_index() {
  if [ "$VERIFY" -eq 0 ]; then
    warn "signature verification DISABLED (--insecure-skip-verify) — not recommended"
    curl -fsSL "$REPO/dists/stable/main/binary-$ARCH/Packages" -o "$TMP/Packages" \
      || die "could not fetch package index"
    return
  fi
  need gpg
  log "Verifying repository signature against pinned Anthropic key(s): $PINNED_FPS …"
  export GNUPGHOME="$TMP/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
  anthropic_keys | gpg --batch --quiet --import 2>/dev/null || die "failed to import pinned key(s)"
  # Prefer the inline-signed InRelease; fall back to Release + detached
  # Release.gpg if it is absent (404) or does not verify (in Dec 2026 Anthropic
  # shipped first no InRelease, then one with a malformed signature). This is
  # not a weaker path: the detached signature must pass the same pinned-key
  # checks below, and the Release text we parse is exactly what the accepted
  # signature covers. Any other fetch error aborts.
  local inrel_code use_detached=0
  inrel_code="$(curl -sSL -w '%{http_code}' "$REPO/dists/stable/InRelease" -o "$TMP/InRelease" 2>/dev/null || true)"
  if [ "$inrel_code" = "200" ]; then
    if ! gpg --batch --status-fd 3 --output "$TMP/Release" --decrypt "$TMP/InRelease" 3>"$TMP/gpgstatus" 2>/dev/null; then
      warn "InRelease signature did not verify — trying the detached Release.gpg signature"
      rm -f "$TMP/Release" "$TMP/gpgstatus"   # drop the unverified output
      use_detached=1
    fi
  elif [ "$inrel_code" = "404" ]; then
    use_detached=1
  else
    die "could not fetch InRelease (HTTP ${inrel_code:-error})"
  fi
  if [ "$use_detached" -eq 1 ]; then
    curl -fsSL "$REPO/dists/stable/Release" -o "$TMP/Release" \
      || die "could not fetch Release"
    curl -fsSL "$REPO/dists/stable/Release.gpg" -o "$TMP/Release.gpg" \
      || die "could not fetch Release.gpg (detached signature)"
    gpg --batch --status-fd 3 --verify "$TMP/Release.gpg" "$TMP/Release" 3>"$TMP/gpgstatus" 2>/dev/null \
      || die "Release signature verification FAILED"
  fi
  # Judge each signature on its own (status lines are grouped by NEWSIG). A
  # signature counts only if it is a clean GOODSIG — gpg exits 0 even for an
  # expired or revoked key (EXPKEYSIG/REVKEYSIG) or an expired signature
  # (EXPSIG), so the exit code alone isn't enough — AND its VALIDSIG names an
  # allow-listed primary. VALIDSIG's LAST field is the primary fingerprint (the
  # first is the signing subkey), so routine subkey rotation keeps verifying;
  # $PINNED_FPS lets old+new primaries coexist during a rotation, and a
  # dual-signed Release passes as long as one signature is clean and pinned.
  # (Revocation is only known if it is part of the pinned key block — nothing
  # is fetched from keyservers.)
  local sigs primary_fpr="" sig_state sig_fpr
  sigs="$(awk '
    function flush() { if (seen) print (bad ? "bad" : (good ? "good" : "none")), (fpr == "" ? "-" : fpr); seen = good = bad = 0; fpr = "" }
    $1 != "[GNUPG:]" { next }
    $2 == "NEWSIG"   { flush(); seen = 1; next }
    $2 == "GOODSIG"  { seen = 1; good = 1 }
    $2 ~ /^(EXPKEYSIG|REVKEYSIG|EXPSIG|BADSIG|ERRSIG)$/ { seen = 1; bad = 1 }
    $2 == "VALIDSIG" { seen = 1; fpr = $NF }
    END { flush() }
  ' "$TMP/gpgstatus")"
  while read -r sig_state sig_fpr; do
    if [ "$sig_state" = good ] && fpr_allowed "$sig_fpr"; then primary_fpr="$sig_fpr"; break; fi
  done <<< "$sigs"
  if [ -z "$primary_fpr" ]; then
    if grep -qE '^\[GNUPG:\] (EXPKEYSIG|REVKEYSIG|EXPSIG) ' "$TMP/gpgstatus"; then
      die "repository signature uses an expired or revoked key ($(grep -oE '(EXPKEYSIG|REVKEYSIG|EXPSIG)' "$TMP/gpgstatus" | sort -u | paste -sd' ' -)) — refusing to proceed"
    fi
    die "Release is not signed by a pinned Anthropic key (got '$(awk '$2=="VALIDSIG"{print $NF}' "$TMP/gpgstatus" | paste -sd' ' -)'; allowed: $PINNED_FPS) — refusing to proceed"
  fi
  ok "repository signature valid (signed by Anthropic)"
  local want
  want=$(awk '/^SHA256:/{f=1;next} /^[^ ]/{f=0} f && $3=="main/binary-'"$ARCH"'/Packages"{print $1}' "$TMP/Release" | head -1)
  [ -n "$want" ] || die "signed Release has no SHA256 for binary-$ARCH/Packages"
  curl -fsSL "$REPO/dists/stable/main/binary-$ARCH/Packages" -o "$TMP/Packages" || die "could not fetch Packages"
  echo "$want  $TMP/Packages" | sha256sum -c - >/dev/null 2>&1 \
    || die "package index hash does not match the signed Release — refusing to proceed"
  ok "package index verified against signed Release"
}

# --------------------------------------------- resolve the latest release ---
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# --check: run only the signature/index verification and exit. Used by the CI
# "key canary" to detect if Anthropic ever rotates their primary signing key.
if [ "$CHECK_ONLY" -eq 1 ]; then
  fetch_verified_index
  ok "verification OK — live repo is signed by the pinned key and the index is intact"
  exit 0
fi

if [ -n "$LOCAL_DEB" ]; then
  [ -f "$LOCAL_DEB" ] || die "no such file: $LOCAL_DEB"
  DEB="$LOCAL_DEB"
  LATEST="$(basename "$LOCAL_DEB" | sed -n 's/.*_\([0-9.]*\)_.*/\1/p')"
  log "Using local package: $DEB (version ${LATEST:-unknown})"
  warn "a local --deb is NOT signature-verified (no signed index for an arbitrary file)"
else
  log "Querying official repo for the latest version…"
  fetch_verified_index
  # Flatten stanzas to: version<TAB>filename<TAB>sha256, then pick the newest.
  awk '
    /^Version:/  {v=$2}
    /^Filename:/ {f=$2}
    /^SHA256:/   {s=$2}
    /^[[:space:]]*$/ { if(v){print v"\t"f"\t"s}; v=f=s="" }
    END { if(v){print v"\t"f"\t"s} }
  ' "$TMP/Packages" | sort -t$'\t' -k1,1 -V | tail -1 > "$TMP/latest"
  LATEST="$(cut -f1 "$TMP/latest")"
  FILE="$(cut -f2 "$TMP/latest")"
  SHA="$(cut -f3 "$TMP/latest")"
  if [ -z "$LATEST" ] || [ -z "$FILE" ]; then die "could not parse latest version from repo"; fi
  ok "Latest available: $LATEST"
fi

# ------------------------------------------- compare with what's installed --
# The deb version lives only in the package's control metadata, not the
# payload (the payload's `version` file is Electron's, and package.json carries
# an unrelated internal number). So we record what we install in our own marker.
INSTALLED="$(cat "$APP/.deb-version" 2>/dev/null || echo "")"
if [ -n "$INSTALLED" ]; then
  log "Currently installed: $INSTALLED"
else
  log "No existing install found at $APP — fresh install."
fi

ICONSRC=""
if [ -z "$LOCAL_DEB" ] && [ -n "$INSTALLED" ] && [ "$FORCE" -eq 0 ] && version_le "$LATEST" "$INSTALLED"; then
  ok "Already up to date ($INSTALLED). Nothing to download."
  # still (re)apply integration + Arch adaptation below in case something's missing
else
  # ----------------------------------------------------------- download -----
  if [ -z "$LOCAL_DEB" ]; then
    DEB="$TMP/claude-desktop_${LATEST}_$ARCH.deb"
    log "Downloading $LATEST …"
    curl -fL --progress-bar "$REPO/$FILE" -o "$DEB" || die "download failed"
    if [ -n "${SHA:-}" ]; then
      log "Verifying SHA256…"
      if echo "$SHA  $DEB" | sha256sum -c - >/dev/null 2>&1; then
        if [ "$VERIFY" -eq 1 ]; then
          ok "package verified — SHA256 chains to Anthropic's signature"
        else
          ok "checksum verified (index was not signature-checked)"
        fi
      else
        die "checksum mismatch — refusing to install"
      fi
    fi
  fi

  # ------------------------------------------------------------ extract -----
  log "Extracting package…"
  for t in ar bsdtar xz; do need "$t"; done
  ( cd "$TMP" && ar x "$DEB" )
  mkdir -p "$TMP/data"
  bsdtar -xf "$TMP"/data.tar.* -C "$TMP/data"
  SRC="$TMP/data/usr/lib/claude-desktop"
  [ -d "$SRC" ] || die "unexpected package layout ($SRC missing)"

  # --------------------------------------------- lay down payload in $APP ---
  log "Installing payload into $APP …"
  mkdir -p "$APP"
  # Replace payload but keep our own helper scripts + version marker.
  find "$APP" -mindepth 1 -maxdepth 1 \
    ! -name launch.sh ! -name uninstall.sh ! -name install.sh \
    ! -name .deb-version ! -name .install-id \
    -exec rm -rf {} + 2>/dev/null || true
  cp -a "$SRC/." "$APP/"
  echo "$LATEST" > "$APP/.deb-version"
  ok "payload installed (version $LATEST, Electron $(cat "$APP/version" 2>/dev/null || echo '?'))"

  ICONSRC="$TMP/data/usr/share/icons/hicolor"
fi

# ------------------------------------------------- write helper scripts -----
# Ensure $APP exists regardless of how we got here (fresh install already
# created it; an up-to-date run relies on it pre-existing — this makes the
# section self-sufficient). mkdir -p creates ~/Apps and any missing parents.
mkdir -p "$APP"
# Record the install id so uninstall.sh removes the right (id-named) integration.
echo "$ID" > "$APP/.install-id"

# launch.sh (relocatable launcher)
cat > "$APP/launch.sh" <<'LAUNCH_EOF'
#!/usr/bin/env bash
# Launcher for the self-contained, isolated Claude Desktop install.
# Resolves its own location and execs the bundled Electron binary. The
# Chromium sandbox uses unprivileged user namespaces (Arch default), so no
# setuid root helper is needed.
#
# This file is rewritten on every update — don't edit it. Put your own flags in
# the file below: one argument per line, so write values as --flag=value.
# Lines starting with # are comments. The file:
#   ${XDG_CONFIG_HOME:-~/.config}/<install-id>-flags.conf
# e.g. ~/.config/claude-desktop-flags.conf. If user namespaces ever get
# disabled and the app refuses to start, add --no-sandbox there.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ID="$(cat "$HERE/.install-id" 2>/dev/null || basename "$HERE")"
EXTRA_FLAGS=()

FLAGS_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/$ID-flags.conf"
if [ -r "$FLAGS_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    # Only whole-line comments: a # inside a value (--js-flags=…#…) is kept.
    case "$line" in ''|'#'*) continue ;; esac
    EXTRA_FLAGS+=("$line")
  done < "$FLAGS_FILE"
fi

# Keyring: Electron only picks a secret store by itself on GNOME-family and
# KDE desktops. Elsewhere (Hyprland, Sway, i3, …) it falls back to a plain-text
# store, so sign-in doesn't persist in your keyring. Ask for the Secret Service
# (gnome-keyring, KeePassXC, …) there — unless a --password-store flag was given.
# This is decided from the desktop alone, never from what's running right now,
# so the store can't flip between launches (which would look like a sign-out).
want_store=1
for f in "${EXTRA_FLAGS[@]}" "$@"; do
  case "$f" in --password-store=*) want_store=0 ;; esac
done
# Mirrors Chromium's desktop detection (base/nix/xdg_util.cc).
known_de=0
case ":${XDG_CURRENT_DESKTOP:-}:" in
  *:GNOME:*|*:Unity:*|*:XFCE:*|*:Pantheon:*|*:Deepin:*|*:X-Cinnamon:*|*:UKUI:*|*:KDE:*)
    known_de=1; want_store=0 ;;
  *:LXQt:*) known_de=1 ;;
esac
# If XDG_CURRENT_DESKTOP is unset or unknown (e.g. startx), Chromium falls back
# to DESKTOP_SESSION, then to KDE_FULL_SESSION being set at all, and picks
# KWallet on KDE; don't override that.
if [ "$known_de" -eq 0 ]; then
  case "${DESKTOP_SESSION:-}" in
    kde|kde4|kde-plasma) want_store=0 ;;
  esac
  if [ -n "${KDE_FULL_SESSION+set}" ]; then want_store=0; fi
fi
if [ "$want_store" -eq 1 ]; then
  EXTRA_FLAGS+=(--password-store=gnome-libsecret)
fi

exec "$HERE/claude-desktop" "${EXTRA_FLAGS[@]}" "$@"
LAUNCH_EOF
chmod +x "$APP/launch.sh"

# uninstall.sh
cat > "$APP/uninstall.sh" <<'UNINSTALL_EOF'
#!/usr/bin/env bash
# Uninstall the isolated Claude Desktop install.
#   ./uninstall.sh            # remove app + integration, keep settings
#   ./uninstall.sh --purge    # also delete ~/.config/Claude
#   ./uninstall.sh --yes      # don't prompt before deleting the app directory
set -euo pipefail
APP="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PURGE=0; ASSUME_YES=0
for arg in "$@"; do case "$arg" in
  --purge) PURGE=1 ;; --yes|-y) ASSUME_YES=1 ;;
  *) echo "Unknown option: $arg" >&2; exit 2 ;;
esac; done

# Integration is named after this install's id (recorded at install time).
id="$(cat "$APP/.install-id" 2>/dev/null || basename "$APP")"
echo "Removing desktop integration for '$id'..."
rm -fv "$HOME/.local/bin/$id"
rm -fv "$HOME/.local/share/applications/$id.desktop"
for sz in 16x16 32x32 48x48 128x128 256x256; do
  rm -fv "$HOME/.local/share/icons/hicolor/$sz/apps/$id.png"
done
# The shared claude:// MIME definitions belong to the primary install only, so
# a secondary uninstall must not remove them.
if [ "$id" = "claude-desktop" ]; then
  rm -fv "$HOME/.local/share/mime/packages/com.anthropic.Claude.xml"
  # The app's own menu entry (left by a system package); only the
  # app-generated file is removed, never one a user wrote.
  app_entry="${XDG_DATA_HOME:-$HOME/.local/share}/applications/com.anthropic.Claude.desktop"
  if [ -f "$app_entry" ] && grep -qx 'X-Claude-Generated=true' "$app_entry"; then
    rm -fv "$app_entry"
    # A custom XDG_DATA_HOME isn't covered by the refresh below.
    if [ "$(dirname "$app_entry")" != "$HOME/.local/share/applications" ]; then
      update-desktop-database "$(dirname "$app_entry")" 2>/dev/null || true
    fi
  fi
fi
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
update-mime-database "$HOME/.local/share/mime" 2>/dev/null || true
gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true

if [ "$PURGE" -eq 1 ]; then
  echo "Purging user data..."; rm -rfv "$HOME/.config/Claude"
else
  echo "Keeping user data at ~/.config/Claude (use --purge to remove it)."
fi

# Root-owned Arch adaptation shims live outside this directory; remind only.
for shim in /usr/bin/virtiofsd /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/AAVMF/AAVMF_CODE.fd; do
  if [ -L "$shim" ] && readlink "$shim" | grep -q -e "$APP" -e "edk2"; then
    echo "NOTE: Arch shim remains (remove with: sudo rm $shim): $shim"
  fi
done

echo
echo "About to delete the application directory:"
echo "  $APP"
if [ "$ASSUME_YES" -ne 1 ]; then
  printf "Proceed? [y/N] "; read -r reply
  case "$reply" in y|Y|yes|YES) ;; *) echo "Left app directory in place."; exit 0 ;; esac
fi
cd "$HOME"; rm -rf "$APP"
echo "Done. Claude Desktop removed."
UNINSTALL_EOF
chmod +x "$APP/uninstall.sh"

# Drop a copy of this script next to the app for future updates, and refresh
# it whenever it differs from the version that's running now. Works both when
# run from a file and when piped from curl (then $0 isn't a real file, so
# fetch the canonical copy from the URL instead).
rm -f "$APP/update-claude-desktop.sh"   # migrate from the pre-repo name
DEST="$APP/install.sh"
# Resolve where we're running from. When piped (`curl | bash`) this is "bash",
# not a real script file, so only treat it as our source if it's an actual
# file whose first line is our shebang — otherwise fetch the canonical copy.
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
is_installer() { [ -s "$1" ] && IFS= read -r _l < "$1" && [ "$_l" = "#!/usr/bin/env bash" ]; }
SRC=""
if [ -n "$SELF" ] && [ -f "$SELF" ] && is_installer "$SELF"; then
  if [ "$SELF" != "$DEST" ]; then SRC="$SELF"; fi   # running the copy itself: nothing to do
elif curl -fsSL "$SELF_URL" -o "$TMP/install.sh" 2>/dev/null && is_installer "$TMP/install.sh"; then
  SRC="$TMP/install.sh"
elif [ ! -f "$DEST" ]; then
  warn "could not fetch a local copy of install.sh"
fi
# Only touch the copy when its contents actually changed.
if [ -n "$SRC" ] && ! cmp -s "$SRC" "$DEST"; then
  cp -f "$SRC" "$DEST.new" && mv -f "$DEST.new" "$DEST"
fi
if [ -f "$DEST" ]; then chmod +x "$DEST"; fi

# -------------------------------------------- user-level desktop wiring -----
# Everything here is named after $ID so parallel installs don't collide. The
# primary install (id claude-desktop) additionally owns the shared claude://
# handler and MIME definitions; a secondary install skips those.
log "Wiring up menu entry, CLI command and icons (id: $ID)…"
mkdir -p "$HOME/.local/bin"
ln -sf "$APP/launch.sh" "$HOME/.local/bin/$ID"

# icons: prefer the just-extracted set, else the single bundled icon
for sz in 16x16 32x32 48x48 128x128 256x256; do
  src="$ICONSRC/$sz/apps/claude-desktop.png"
  [ -f "$src" ] || src="$APP/resources/icon.png"
  dst="$HOME/.local/share/icons/hicolor/$sz/apps"
  mkdir -p "$dst"; if [ -f "$src" ]; then cp -f "$src" "$dst/$ID.png"; fi
done

mkdir -p "$HOME/.local/share/applications"
{
  cat <<EOF
[Desktop Entry]
Name=$LABEL
Comment=Desktop application for Claude.ai
GenericName=AI Assistant
Keywords=AI;Chat;Assistant;Claude;Code;LLM;
Exec=$APP/launch.sh %U
Icon=$ID
Type=Application
StartupNotify=true
StartupWMClass=com.anthropic.Claude
SingleMainWindow=true
Categories=Utility;Development;
EOF
  # Only the primary advertises the shared file-type/URL associations.
  if [ "$PRIMARY" -eq 1 ]; then
    echo "MimeType=x-scheme-handler/claude;application/vnd.anthropic.mcpb;application/vnd.anthropic.skill;"
  fi
  cat <<EOF
Actions=NewChat;NewCode;ContinueLast;NeedsInput;

[Desktop Action NewChat]
Name=New Chat
Exec=$APP/launch.sh "claude://claude.ai/new?surface=chat&source=desktop_action"

[Desktop Action NewCode]
Name=New Claude Code Session
Exec=$APP/launch.sh "claude://code/new?source=desktop_action"

[Desktop Action ContinueLast]
Name=Continue Last Claude Code Session
Exec=$APP/launch.sh "claude://code/continue?session=last&source=desktop_action"

[Desktop Action NeedsInput]
Name=Sessions Waiting for You
Exec=$APP/launch.sh "claude://code/needs-input?source=desktop_action"
EOF
} > "$HOME/.local/share/applications/$ID.desktop"

# A system-wide Claude package (AUR, CachyOS, .deb) makes the app write a copy
# of its menu entry to the user's applications folder (marked
# X-Claude-Generated=true). Removing that package leaves the copy behind,
# pointing at a program that's gone, so launchers like rofi hide it or show a
# duplicate. Remove it; ours has the same actions. Only the app-generated file
# is touched, never one a user wrote. (With a system package still installed,
# the app just writes it again.)
app_entry="${XDG_DATA_HOME:-$HOME/.local/share}/applications/com.anthropic.Claude.desktop"
if [ "$PRIMARY" -eq 1 ] && [ -f "$app_entry" ] && grep -qx 'X-Claude-Generated=true' "$app_entry"; then
  rm -f "$app_entry"
  # A custom XDG_DATA_HOME isn't covered by the refresh below.
  if [ "$(dirname "$app_entry")" != "$HOME/.local/share/applications" ]; then
    update-desktop-database "$(dirname "$app_entry")" 2>/dev/null || true
  fi
  ok "removed the app's own menu entry (replaced by $ID.desktop)"
fi

if [ "$PRIMARY" -eq 1 ] && [ -f "$APP/resources/linux-mime/com.anthropic.Claude.xml" ]; then
  mkdir -p "$HOME/.local/share/mime/packages"
  cp -f "$APP/resources/linux-mime/com.anthropic.Claude.xml" "$HOME/.local/share/mime/packages/"
fi
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
update-mime-database "$HOME/.local/share/mime" 2>/dev/null || true
gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true
if [ "$PRIMARY" -eq 1 ]; then
  xdg-mime default "$ID.desktop" x-scheme-handler/claude 2>/dev/null || true
fi
ok "desktop integration ready (id: $ID)"

# --------------------------------- Arch adaptation (Cowork): pkgs + shims ---
if [ "$DO_COWORK" -eq 1 ]; then
  log "Applying Arch adaptation for Cowork (QEMU micro-VM)…"
  # Cowork's detection probes Debian paths that differ by CPU architecture:
  # amd64 uses OVMF + qemu-system-x86_64, arm64 uses AAVMF + qemu-system-aarch64.
  # The firmware target is resolved from candidate paths (edk2 layouts vary),
  # so we don't bet on one path, and a miss only warns — never breaks install.
  if [ "$ARCH" = "arm64" ]; then
    qemu_pkg="qemu-system-aarch64"; qemu_bin="qemu-system-aarch64"; fw_pkg="edk2-aarch64"
    fw_link="/usr/share/AAVMF/AAVMF_CODE.fd"
    fw_candidates=(/usr/share/edk2/aarch64/QEMU_CODE.fd /usr/share/edk2-armvirt/aarch64/QEMU_CODE.fd /usr/share/AAVMF/AAVMF_CODE.fd)
  else
    qemu_pkg="qemu-system-x86"; qemu_bin="qemu-system-x86_64"; fw_pkg="edk2-ovmf"
    fw_link="/usr/share/OVMF/OVMF_CODE_4M.fd"
    fw_candidates=(/usr/share/edk2/x64/OVMF_CODE.4m.fd)
  fi
  fw_target=""; for c in "${fw_candidates[@]}"; do [ -e "$c" ] && { fw_target="$c"; break; }; done

  if command -v pacman >/dev/null 2>&1; then
    missing_pkgs=()
    command -v "$qemu_bin" >/dev/null 2>&1 || missing_pkgs+=("$qemu_pkg")
    [ -n "$fw_target" ] || missing_pkgs+=("$fw_pkg")
    if [ "${#missing_pkgs[@]}" -gt 0 ]; then
      log "Installing packages: ${missing_pkgs[*]}"
      as_root pacman -S --needed --noconfirm "${missing_pkgs[@]}" \
        || warn "pacman install failed — install ${missing_pkgs[*]} manually for Cowork"
      fw_target=""; for c in "${fw_candidates[@]}"; do [ -e "$c" ] && { fw_target="$c"; break; }; done
    else
      ok "$qemu_pkg and $fw_pkg already present"
    fi
  else
    warn "pacman not found — skipping package install (Cowork needs qemu + firmware)"
  fi

  # Compatibility symlinks: firmware (per-arch) + the bundled virtiofsd.
  # -e follows symlinks, so a dangling link (target gone, e.g. app dir was
  # moved/reinstalled) reads as absent and gets recreated.
  shims=("$fw_link|$fw_target" "/usr/bin/virtiofsd|$APP/resources/virtiofsd")
  for entry in "${shims[@]}"; do
    link="${entry%%|*}"; target="${entry#*|}"
    if [ -e "$link" ]; then
      ok "shim already present: $link"
    elif [ -n "$target" ] && [ -e "$target" ]; then
      if [ -L "$link" ]; then log "Replacing stale shim: $link"; else log "Creating shim: $link -> $target"; fi
      as_root install -d "$(dirname "$link")"
      as_root ln -sf "$target" "$link"
      ok "shim created: $link"
    else
      warn "cannot create $link — target not found (${target:-none}); Cowork may need manual firmware setup on this arch"
    fi
  done
else
  log "Skipping Cowork Arch adaptation (--no-cowork)."
fi

echo
ok "Done. Installed version: $(cat "$APP/.deb-version" 2>/dev/null || echo '?')"
echo "    Launch from your app menu (\"Claude\") or run: claude-desktop"
# A new terminal picks up the CLI command automatically. An already-open shell
# caches its command table, so the just-created ~/.local/bin/claude-desktop
# symlink won't be found there until the table is refreshed — tell the user how.
case "${SHELL##*/}" in
  zsh)  rehint="rehash" ;;
  fish) rehint="(fish rescans automatically)" ;;
  *)    rehint="hash -r" ;;
esac
echo "    In your CURRENT shell, run '$rehint' first if the command isn't found yet."
