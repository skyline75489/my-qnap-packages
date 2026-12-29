# Ferrofin QPKG

A Jellyfin-compatible media server as a native QTS package: one Rust binary,
no container runtime, no ffmpeg on the NAS.

The full reasoning — why the server is compiled rather than downloaded, why
there is no ffmpeg in the package, and what an absent transcode server costs —
is in [`docs/ferrofin.md`](../../docs/ferrofin.md). This file is what is inside
the package and how its service script behaves.

## Inside

```
ferrofin                   the server (static musl, built from source at v1.6.3)
web/                      jellyfin-web client, served at /web
ffmpeg-over-ip-client     impersonates ffmpeg; forwards over TCP
ffprobe                   the same binary, under the name the client dispatches on
ferrofin.conf             port, data dir, ffmpeg server, admin password
ferrofin.sh               the service script QTS runs
LICENSE                   upstream GPL-3.0 text
THIRD-PARTY-NOTICES.txt   upstream's notices for its bundled crates and C libs
LICENSE.ffmpeg-over-ip    the client's MIT licence
LICENSE.ffmpeg-over-ip-fio the client's fio/ layer and ffmpeg patches (GPL-3.0)
SOURCE.txt                the exact upstream commit this was built from
icons/                    App Center icons
```

`data/` is created imperatively in `pkg_install()` and never shipped, so an
upgrade leaves it alone. It holds only logs, the pid file and temp files.

## The service script

`ferrofin.sh` is called by QTS as `start|stop|restart|status|remove` and by cron
as `rotate`.

- **The `Enable` check comes first.** QTS still runs the script at boot when the
  package is disabled, and without the check a disabled service gets restarted.
- **It detaches without trusting `PATH`.** QTS has no `systemd`, no `nohup`, and
  often no `setsid` on `PATH`, so it probes absolute paths for `setsid`, then
  `/bin/busybox setsid`, then falls back to `sh -c` with `trap '' HUP`. The
  harness runs twice, the second time with a `PATH` holding no `setsid`, because
  that bug cost three round trips on a real NAS.
- **It waits for the listen socket**, not just for a pid. Between fork and exec
  the pid exists but the socket is not bound, and a client connecting in that
  window gets `ECONNREFUSED` — indistinguishable from "not running".
- **`rotate` is size-gated.** The log has no built-in rotation and a NAS runs
  for months, so a rotation tied to service start would never bound anything.
  A daily cron job rotates only past 10 MB.

## Configuration

`ferrofin.conf` is listed in `QPKG_CONFIG`, so QTS keeps a locally modified copy
across an upgrade (`.qdkorig`/`.qdksave`) and replaces a pristine one.

| Key | Default | Notes |
|---|---|---|
| `PORT` | `8096` | ferrofin's own default; free of the other packages' ports |
| `HOST` | `0.0.0.0` | bind address |
| `DATA_DIR` | derived | **must not** be under `$QPKG_ROOT/data` |
| `FFMPEG_SERVER` | empty | `host:port` of the ffmpeg-over-ip server |
| `FFMPEG_SECRET` | empty | required when `FFMPEG_SERVER` is set |
| `ADMIN_PASSWORD` | empty | empty seeds a **passwordless** admin |

Two defaults are deliberate and worth knowing before changing them:

- **`DATA_DIR` defaults to a sibling of the install directory.** Uninstall
  empties `$QPKG_ROOT/data`, and Ferrofin's database migrations are one-way —
  the database is the library, not rebuildable state.
- **An empty `FFMPEG_SERVER` degrades rather than fails.** Ferrofin treats a
  missing ffmpeg as non-fatal, so direct play keeps working and only transcoding
  and ffprobe-based scan metadata are lost. The script logs the warning.

## First start

With no `ADMIN_PASSWORD`, ferrofin seeds an `admin` user **with no password**, as
Jellyfin does, and logs a warning. Until the `/web` wizard sets one, anyone who
can reach the server signs in as that administrator. Open
`http://<nas>:8096/web` and finish the wizard before exposing the port beyond
the LAN.

## Verify

```sh
scripts/fetch-ferrofin.sh     # compiles the payload
scripts/build-qpkg.sh ferrofin
scripts/test-ferrofin.sh      # the real gate
```

The harness asserts both binaries are static, that the web client is really
served, that the database lands outside the package, and that the degraded and
failure paths behave. It does **not** cover an actual transcode — that needs the
GPU box and a library, and is stated as unverified in `docs/ferrofin.md`.