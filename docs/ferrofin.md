# The Ferrofin package

Ferrofin is a Jellyfin-compatible media server: same HTTP API, same database
format, same password hashes, so Jellyfin clients connect unchanged. It is a
single Rust binary, which is why it can be a QPKG at all.

This is the one package here whose **transcoding is not local**. See
[ffmpeg](#ffmpeg-why-there-is-no-ffmpeg-in-the-package) — it is the whole
reason the package looks the way it does.

## What ships

| File | What it is |
|---|---|
| `ferrofin` | the server, **built from source**, static musl, x86_64 |
| `web/` | the jellyfin-web client, lifted from upstream's image, served at `/web` |
| `ffmpeg-over-ip-client` | impersonates **ffmpeg**, forwards over TCP |
| `ffprobe` | the *same* binary under the name the client dispatches on — see below |
| `ferrofin.conf` | port, data directory, ffmpeg server, admin password |
| `LICENSE`, `THIRD-PARTY-NOTICES.txt` | upstream GPL-3.0 text and its notices |
| `LICENSE.ffmpeg-over-ip`, `LICENSE.ffmpeg-over-ip-fio` | the client's split licence |

There is **no ffmpeg in the package**, deliberately.

## Why the server is built, not downloaded

Ferrofin publishes a release tarball, and it cannot be used: its binary needs
**GLIBC 2.34** and QTS runs **glibc 2.21**. Measured, not assumed:

```sh
$ objdump -T ferrofin-server | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -3
GLIBC_2.32
GLIBC_2.33
GLIBC_2.34
```

So the source at the pinned tag is compiled against **musl** instead
(`docs/qpkg-service-packaging.md` §3.4), which removes the constraint rather
than working around it: the binary has no dynamic interpreter and no libc
dependency at all.

The tree does compile C in five places — `aws-lc-sys`, `libwebp-sys`,
`turbojpeg` (via upstream's `scripts/libjpeg-turbo.sh`), `libsqlite3-sys` and
`ring` — so the build needs a musl C toolchain, `cmake` and `nasm`. None of
those libraries ships; they are linked in.

`scripts/fetch-ferrofin.sh` **compiles** the payload. It pins the commit
(`1ba06b35c5c7`), asserts the checkout landed there, asserts the commit is
tagged `v1.6.3`, and asserts the result is static. That is the verification a
checksum file would have given for the compiled part.

## ffmpeg: why there is no ffmpeg in the package

Three dead ends, each measured:

- the release tarball ships **no** ffmpeg at all;
- jellyfin-ffmpeg's `portable_linux64-gpl.tar.xz` (just `ffmpeg` + `ffprobe`)
  needs **GLIBC 2.28** — too new;
- building ffmpeg and its codec stack statically against musl is a second
  substantial project, and `docs/qpkg-service-packaging.md` §2.2 warns that a
  service whose only missing piece is a big media library becomes a packaging
  exercise for *that library*.

Instead the package uses [ffmpeg-over-ip](https://github.com/steelbrain/ffmpeg-over-ip).
Its client **impersonates ffmpeg**: ferrofin is pointed at it through
`FERROFIN_FFMPEG_PATH`, and `FERROFIN_FFPROBE_PATH` takes the same binary,
because ferrofin accepts explicit paths rather than looking names up on `$PATH`.
The client forwards every invocation over TCP to a server that runs ffmpeg, and
that server's patched ffmpeg **tunnels file I/O back to the client** — so the
media stays on the NAS and the GPU box never stores it.

**It ships twice, under two names.** The client chooses its role from its
argv[0] basename — anything containing `ffprobe` acts as ffprobe, everything
else acts as ffmpeg (`cmd/client/main.go`) — and the server then runs
`ffmpegPath` or `ffprobePath` to match. So a single binary named
`ffmpeg-over-ip-client` would answer ferrofin's *ffprobe* calls with ffmpeg
output, and ferrofin parses ffprobe's JSON. The package therefore ships the same
static binary as `ffmpeg-over-ip-client` **and** as `ffprobe`, and the service
script refuses to start if either name is missing. The harness asserts both
names carry the right dispatch.

The client is a static Go binary (no cgo, no interpreter, no `GLIBC_*`), so it
carries no glibc constraint either. Its zip checksum is verified against the
release's own `SHA256SUMS`.

Upstream's own Dockerfile explains why *jellyfin*-ffmpeg specifically, and the
same reasons apply to whatever runs on the far side: SIMD single-pass
`tonemapx`, a current libx264, and `--enable-chromaprint`, which is what Intro
Skipper fingerprints with.

### What an absent server costs

Ferrofin treats a missing ffmpeg as **degraded, not fatal** — "Absent ffmpeg
only disables transcode" (`docs/CONFIG.md`). So with `FFMPEG_SERVER` empty the
package starts and serves **direct play**, and loses:

- transcoding of every kind;
- ffprobe-based scan metadata (durations, resolutions, stream lists);
- trickplay thumbnails, chapters, Intro Skipper.

The service script logs that warning at start. It does not refuse to start: a
media server that will not come up because a second box is down is worse than
one that plays what it can.

### The secret is a root credential

The wire protocol is **not encrypted** — command lines and media bytes cross in
the clear. Two consequences worth stating plainly:

- Keep `FFMPEG_SERVER` on a trusted LAN, or tunnel it (SSH/VPN). Upstream says
  the same.
- Anyone holding `FFMPEG_SECRET` can run ffmpeg on the server with any
  arguments, **and can pose as the server to this client**, reading, writing or
  deleting any file the ferrofin process can reach. QTS runs this service script
  as **root**, so that is root file access on the NAS. Generate it with
  `openssl rand -hex 32` and treat it like any other root credential.

The script refuses to start when `FFMPEG_SERVER` is set and `FFMPEG_SECRET` is
empty: the handshake cannot complete, and starting anyway would look healthy
while transcoding nothing.

## Configuration, ports and state

Port **8096** — ferrofin's own default, and free on this NAS (5000 is the QTS
portal; 5050, 5244, 9898 and 8081 are taken).

`ferrofin.conf` (listed in `QPKG_CONFIG`, so it survives an upgrade):

| Key | Default | Meaning |
|---|---|---|
| `PORT` | `8096` | HTTP port |
| `HOST` | `0.0.0.0` | bind address |
| `DATA_DIR` | *derived* | database, metadata, cache, transcode segments |
| `FFMPEG_SERVER` | empty | `host:port` of the ffmpeg-over-ip server |
| `FFMPEG_SECRET` | empty | handshake secret |
| `ADMIN_PASSWORD` | empty | seeds the admin password on a fresh database |

### Where the database lives, and why

`DATA_DIR` defaults to `$(dirname "$QPKG_ROOT")/Ferrofin-data` — a **sibling** of
the install directory, not a child. The generated uninstaller empties
`$QPKG_ROOT/data` with `rsync --delete` + `rm -rf`, so anything under it dies on
uninstall. Only logs, the pid file and temp files are under there; the library's
database is not.

This matters more than for the other packages: Ferrofin's migrations are
**one-way**. An older release may not open a database a newer one migrated, so
the database is not rebuildable state — it is the library.

### First start: the passwordless admin

Left empty, `ADMIN_PASSWORD` makes ferrofin seed an `admin` user **with no
password**, exactly as Jellyfin does, and log a warning. Until the `/web` wizard
sets one, anyone who can reach the server signs in as that administrator. Set
the password, or finish the wizard immediately, before exposing the port beyond
the LAN.

### Adopting a Jellyfin database

Pointing `DATA_DIR` at an existing Jellyfin install **rewrites its database in
place** and is not reversible into Jellyfin. Back the whole data directory up
first. Upstream's own warning is the authoritative one — read
[Migrating from Jellyfin](https://github.com/mangoleaf/ferrofin#migrating-from-jellyfin)
before doing it.

## Verification

`scripts/test-ferrofin.sh` drives the real service script in a fake root with
stubbed QTS helpers, twice (normal `PATH`, and a thin `PATH` with no `setsid`),
plus edge cases. It asserts what is specific here:

- both binaries are **statically linked** and carry **no dynamic interpreter**;
- the web client shipped and is **actually served** at `/web`;
- the database lands in `DATA_DIR`, and **not** under `$QPKG_ROOT/data`;
- an empty `FFMPEG_SERVER` **degrades with a warning** and the service still
  starts;
- a missing secret, a missing client and an unusable data directory all **fail
  loudly**;
- the seeded admin authenticates with the configured password, and a wrong one
  is refused;
- no downloader in the payload, and nothing downloaded at run time.

**Not covered, and unverified:** anything needing a real ffmpeg-over-ip server —
an actual transcode, hardware acceleration, `tonemapx`, chromaprint — and library
scanning against real media. Those need the GPU box and a library, not a fake
root. The degraded path is what the harness can exercise; the transcoding path
is not.

## Build

```sh
scripts/fetch-ferrofin.sh     # COMPILES the payload; see the script header
scripts/build-qpkg.sh ferrofin
scripts/test-ferrofin.sh      # the real gate
```

Host requirements: rustup with the `x86_64-unknown-linux-musl` target, a musl C
toolchain, `cmake`, `nasm`, and `podman` (to lift the web client out of
`ghcr.io/mangoleaf/ferrofin:v1.6.3`). The script names each one and how to get
it if missing.