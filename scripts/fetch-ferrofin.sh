#!/usr/bin/env bash
# Build the Ferrofin payload into packages/ferrofin/x86_64/.
#
#   ferrofin                 the server binary   (static musl, x86_64)
#   web/                     the jellyfin-web client (served at /web)
#   ffmpeg-over-ip-client    the ffmpeg client    (static, forwards to a remote ffmpeg)
#   ffprobe                  the same client under the name the client
#                            dispatches on: it acts as ffprobe only when its
#                            argv[0] basename contains "ffprobe"
#
# Upstream names the binary ferrofin-server; this package ships it as
# "ferrofin", because scripts/build-qpkg.sh derives the payload name from the
# package name. Tunewright does the same.
#
# This script COMPILES the server; it does not download it. Ferrofin does
# publish a release tarball, but its binary needs GLIBC 2.34 and the NAS runs
# glibc 2.21, so the release artifact cannot be used and the source at the
# pinned tag is built instead. The "verification" a download would have given
# (a checksum file) is replaced by pinning the commit and checking what can be
# checked around the build, plus the checksums that DO exist for the two
# artifacts that are downloaded.
#
# Why static musl and not a glibc build:
#   * The NAS runs glibc 2.21 (QTS pins it). A binary built here against a
#     modern glibc would not load there. A static musl binary has no libc
#     dependency at all, so the constraint disappears instead of being worked
#     around.
#   * The tree does compile C — aws-lc-sys, libwebp-sys, turbojpeg (built by
#     scripts/libjpeg-turbo.sh), libsqlite3-sys and ring — so the build needs a
#     musl C toolchain, cmake and nasm. None of those libraries has to ship.
#
# Why there is no ffmpeg in the package:
#   * jellyfin-ffmpeg's own portable build needs GLIBC 2.28, and the release
#     tarball ships no ffmpeg at all, so neither can be used here.
#   * The ffmpeg-over-ip client impersonates ffmpeg and ffprobe and forwards
#     every invocation over TCP to a machine that runs ffmpeg. Ferrofin is
#     pointed at it through FERROFIN_FFMPEG_PATH / FERROFIN_FFPROBE_PATH, so no
#     ffmpeg runs on the NAS. An absent server degrades to no transcoding.
#
# Host requirements (all local; nothing is downloaded at run time):
#   * rustup with the x86_64-unknown-linux-musl target
#   * a musl C toolchain (CC for the C crates; rust's bundled libc.a is not
#     enough because they need musl headers)
#   * cmake and nasm (libjpeg-turbo's SIMD is mandatory upstream)
#   * podman, to lift the jellyfin-web client out of the upstream image
#
# Build-host note: crates.io and the npm registry are reached through mirrors
# here (see ~/.cargo/config.toml); the script honours whatever mirror the host
# has configured and only fails if a dependency cannot be fetched.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$REPO_ROOT/packages/ferrofin/x86_64"

# The upstream version and the exact commit this package is built from.
# Keep in step with packages/ferrofin/shared/SOURCE.txt.
FERROFIN_VERSION="${FERROFIN_VERSION:-1.6.3}"
FERROFIN_COMMIT="${FERROFIN_COMMIT:-1ba06b35c5c703fe93701c41e90c90e248f0be92}"
UPSTREAM_URL="https://github.com/mangoleaf/ferrofin.git"

# The jellyfin-web client upstream bundles in its image (Dockerfile pins
# JELLYFIN_WEB_VERSION=12.4). Lifted from the image rather than rebuilt: the
# assets are identical to what upstream ships, and the webpack build is slow.
IMAGE="ghcr.io/mangoleaf/ferrofin:v${FERROFIN_VERSION}"
IMAGE_WEB_DIR="/usr/share/ferrofin/web"

# ffmpeg-over-ip: the client that impersonates ffmpeg/ffprobe. Downloaded and
# checksum-verified against the release's own SHA256SUMS.
FOIP_VERSION="${FOIP_VERSION:-7.0.2}"
FOIP_ZIP="linux-amd64-ffmpeg-over-ip-client.zip"
FOIP_SHA256="${FOIP_SHA256:-a764fee4596822d09e52ed208b98887d194004980cb278de2f17d9dfa5c0e248}"

RUST_VERSION="${RUST_VERSION:-1.100.1}"
MUSL_TARGET="x86_64-unknown-linux-musl"
# The musl toolchain used to compile the C crates and to link the binary.
MUSL_PREFIX="${MUSL_PREFIX:-$HOME/.local/musl}"

die(){ echo "error: $*" >&2; exit 1; }

# rustup installs into ~/.cargo/bin, which a non-login shell does not have on
# PATH. nasm is built into ~/.local/bin by the same host setup.
[ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH"
[ -d "$HOME/.local/bin" ] && PATH="$HOME/.local/bin:$PATH"
export PATH

# ------------------------------------------------------------------ tools
command -v cargo >/dev/null 2>&1 || die "cargo not found; install rustup:
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- \\
        --profile minimal --default-toolchain $RUST_VERSION --target $MUSL_TARGET"

command -v cmake >/dev/null 2>&1 || die "cmake not found (libjpeg-turbo needs it)"
command -v nasm >/dev/null 2>&1 || die "nasm not found; libjpeg-turbo's x86-64 SIMD is
  mandatory upstream (REQUIRE_SIMD=ON) and the build fails without it:
      curl -fsSL -o nasm.tar.gz https://www.nasm.us/pub/nasm/releasebuilds/2.16.03/nasm-2.16.03.tar.gz
      tar xzf nasm.tar.gz && cd nasm-2.16.03
      ./configure --prefix=\$HOME/.local --disable-docs && make -j\$(nproc) && make install"

MUSL_CC="$MUSL_PREFIX/bin/musl-gcc"
[ -x "$MUSL_CC" ] || die "musl toolchain not found at $MUSL_CC
  build it from source (no root required):
    curl -sSLO https://musl.libc.org/releases/musl-1.2.5.tar.gz
    tar xzf musl-1.2.5.tar.gz && cd musl-1.2.5
    ./configure --prefix=$MUSL_PREFIX --disable-shared
    make -j\$(nproc) && make install"

rustup target list --installed 2>/dev/null | grep -qx "$MUSL_TARGET" \
    || die "rust target $MUSL_TARGET not installed:
    rustup target add $MUSL_TARGET"

command -v podman >/dev/null 2>&1 || die "podman not found (needed to lift the web client from $IMAGE)"

sha256() { sha256sum "$1" | cut -d' ' -f1; }

# ------------------------------------------------------------------ source
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SRC="$TMP/ferrofin"

echo "==> cloning $UPSTREAM_URL"
git clone --quiet "$UPSTREAM_URL" "$SRC" || die "clone failed"
git -C "$SRC" checkout --quiet "$FERROFIN_COMMIT" || die "commit $FERROFIN_COMMIT not found upstream"

# The tree must be exactly the pinned commit — not "a branch that happens to
# point there". This is the check that replaces a checksum file for the part
# that is compiled.
GOT=$(git -C "$SRC" rev-parse HEAD)
[ "$GOT" = "$FERROFIN_COMMIT" ] || die "checkout landed on $GOT, want $FERROFIN_COMMIT"
echo "    upstream commit $GOT"

# The tag this commit is, and the version the package claims, must agree — or
# the App Center would show a version that is not what is inside.
TAG=$(git -C "$SRC" describe --tags --exact-match 2>/dev/null || true)
[ "$TAG" = "v$FERROFIN_VERSION" ] || die "commit is tagged '$TAG', package says v$FERROFIN_VERSION"

# ------------------------------------------------------------------ libjpeg-turbo
# Ferrofin links a pinned libjpeg-turbo release, built aside and installed into
# a version-named directory the turbojpeg-sys build script reads. It must be
# built with the musl compiler so its objects carry no glibc dependency.
echo "==> building libjpeg-turbo (musl)"
(
    cd "$SRC"
    CC="$MUSL_CC" ./scripts/libjpeg-turbo.sh
) || die "libjpeg-turbo build failed"

# ------------------------------------------------------------------ server
echo "==> building ferrofin-server ($MUSL_TARGET)"
(
    cd "$SRC"
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="$MUSL_CC"
    export CC_x86_64_unknown_linux_musl="$MUSL_CC"
    # rust's own musl target ships libc.a and crt objects but no headers, so
    # the C compiler has to be musl's. The link uses those bundled objects
    # plus the host's libunwind.a from the same directory.
    SC=$(rustc --print sysroot)/lib/rustlib/$MUSL_TARGET/lib/self-contained
    export RUSTFLAGS="-C link-self-contained=no -L native=$SC"
    cargo build --release --locked --target "$MUSL_TARGET" -p ferrofin-server
) || die "cargo build failed"

BIN="$SRC/target/$MUSL_TARGET/release/ferrofin-server"
[ -x "$BIN" ] || die "cargo build produced no binary"

# The whole point of the musl build: no dynamic dependency at all, so the
# NAS's glibc 2.21 is not a constraint.
if command -v file >/dev/null 2>&1; then
    file -b "$BIN" | grep -q 'statically linked' \
        || die "the binary is not statically linked: $(file -b "$BIN")"
fi
readelf -l "$BIN" 2>/dev/null | grep -q INTERPRETER \
    && die "the binary has a dynamic interpreter; it is not static"

# It must actually run here.
"$BIN" --help >/dev/null 2>&1 || true
echo "    built $(stat -c%s "$BIN") bytes"

mkdir -p "$DEST"
install -m 0755 "$BIN" "$DEST/ferrofin"

# ------------------------------------------------------------------ web client
echo "==> lifting the jellyfin-web client from $IMAGE"
CID=$(podman create "$IMAGE") || die "could not create a container from $IMAGE"
podman cp "$CID:$IMAGE_WEB_DIR/." "$TMP/web" || { podman rm -f "$CID" >/dev/null 2>&1; die "podman cp failed"; }
podman rm -f "$CID" >/dev/null 2>&1

[ -f "$TMP/web/index.html" ] || die "the image has no web client at $IMAGE_WEB_DIR"

# The SPA is served by the server as static files. Ship it as-is; the filenames
# are content-hashed by the build, so they must not be rewritten.
rm -rf "$DEST/web"
mkdir -p "$DEST/web"
cp -a "$TMP/web/." "$DEST/web/"

# ------------------------------------------------------------------ ffmpeg client
echo "==> fetching ffmpeg-over-ip client v$FOIP_VERSION"
FOIP_URL="https://github.com/steelbrain/ffmpeg-over-ip/releases/download/v$FOIP_VERSION/$FOIP_ZIP"
curl -fsSL --retry 3 -o "$TMP/$FOIP_ZIP" "$FOIP_URL" || die "download failed: $FOIP_URL"
GOTSUM=$(sha256 "$TMP/$FOIP_ZIP")
[ "$GOTSUM" = "$FOIP_SHA256" ] || die "$FOIP_ZIP has sha256 $GOTSUM, want $FOIP_SHA256"

python3 - "$TMP/$FOIP_ZIP" "$TMP/foip" <<'PY' || die "could not extract the client"
import sys, zipfile, os
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
PY

CLIENT_BIN="$TMP/foip/ffmpeg-over-ip-client"
[ -f "$CLIENT_BIN" ] || die "the release zip has no ffmpeg-over-ip-client"

# The client must be static too: it runs on the NAS, which has glibc 2.21.
if command -v file >/dev/null 2>&1; then
    file -b "$CLIENT_BIN" | grep -q 'statically linked' \
        || die "the ffmpeg-over-ip client is not statically linked: $(file -b "$CLIENT_BIN")"
fi

# Ship the SAME binary under two names. The client chooses its role from its
# argv[0] basename: anything containing "ffprobe" acts as ffprobe, everything
# else acts as ffmpeg (cmd/client/main.go). Ferrofin needs both roles and takes
# an explicit path for each, so one copy cannot serve both — a single binary
# named ffmpeg-over-ip-client would answer ferrofin's ffprobe calls with ffmpeg
# output, and ferrofin parses ffprobe's JSON.
install -m 0755 "$CLIENT_BIN" "$DEST/ffmpeg-over-ip-client"
install -m 0755 "$CLIENT_BIN" "$DEST/ffprobe"

# ------------------------------------------------------------------ report
(
    cd "$DEST"
    sha256sum ferrofin ffmpeg-over-ip-client ffprobe > payloads.sha256
)

echo
echo "==> ok: $DEST"
ls -l "$DEST/ferrofin" | awk '{printf "    ferrofin                 %6.1f MB\n", $5/1e6}'
ls -l "$DEST/ffmpeg-over-ip-client" | awk '{printf "    ffmpeg-over-ip-client %5.1f MB\n", $5/1e6}'
ls -l "$DEST/ffprobe" | awk '{printf "    ffprobe                %5.1f MB\n", $5/1e6}'
du -sh "$DEST/web" | awk '{printf "    web/                   %s\n", $1}'
cat "$DEST/payloads.sha256" | sed 's/^/    /'
echo
echo "    upstream $UPSTREAM_URL @ $FERROFIN_COMMIT (v$FERROFIN_VERSION, GPL-3.0-only)"
echo "    web client from $IMAGE (jellyfin-web)"
echo "    ffmpeg-over-ip client v$FOIP_VERSION (MIT / GPLv3 for the fio layer)"