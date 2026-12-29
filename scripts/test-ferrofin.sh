#!/usr/bin/env bash
# Verify a built Ferrofin .qpkg WITHOUT a NAS.
#
#   scripts/test-ferrofin.sh [path/to/pkg.qpkg]
#
# Three phases, mirroring scripts/test-tunewright.sh:
#   1. structure  -- decompress the archives inside the .qpkg and check members,
#                    modes, and that the payload is present
#   2. runtime    -- plant the payload in a fake root with stubbed QTS helpers
#                    (/sbin/getcfg, /sbin/write_log) and drive the real service
#                    script through start -> readiness -> the app's own HTTP
#                    surface -> status -> rotate -> stop
#   3. detach     -- run phase 2 twice: once normally, once with a PATH that has
#                    no setsid, to exercise the QTS fallback chain
#
# The assertions that are specific to Ferrofin:
#   * BOTH binaries are STATICALLY linked. The server is built against musl
#     because the NAS runs glibc 2.21 and the upstream release needs 2.34; the
#     ffmpeg-over-ip client is static for the same reason.
#   * The jellyfin-web client is shipped and actually served at /web. Without
#     it the server runs API-only: no dashboard, no setup wizard.
#   * The database is NOT written under $QPKG_ROOT/data. That tree is emptied on
#     uninstall, so the library's database must live in DATA_DIR, a sibling of
#     the install directory.
#   * An empty FFMPEG_SERVER degrades, it does not fail: ferrofin keeps serving
#     direct play and only loses transcoding. The service must still start and
#     the warning must be logged.
#   * FFMPEG_SERVER set with an empty secret is a hard failure — the handshake
#     cannot succeed, and starting anyway would look healthy and transcode
#     nothing.
#   * nothing is downloaded at run time: the payload contains no downloader.
#
# NOT covered here, and stated as unverified: anything that needs a real
# ffmpeg-over-ip server (an actual transcode), library scanning against real
# media, and hardware acceleration. Those need the GPU box and a library.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QPKG="${1:-}"
if [ -z "$QPKG" ]; then
    QPKG=$(ls -1t "$REPO_ROOT"/packages/ferrofin/build/*.qpkg 2>/dev/null | head -1)
fi
[ -f "$QPKG" ] || { echo "no .qpkg found; run scripts/build-qpkg.sh ferrofin first" >&2; exit 1; }

# Deliberately NOT $PORT: the environment of a build host often has PORT set
# to something else (a dev server), and inheriting it would point the test
# at a foreign service. 8097 is deliberately not 8096: never fight a live
# instance.
TEST_PORT=${TEST_PORT:-8097}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

pass=0; fail=0
ok(){ printf '  \033[32mPASS\033[0m %s\n' "$*"; pass=$((pass+1)); }
no(){ printf '  \033[31mFAIL\033[0m %s\n' "$*"; fail=$((fail+1)); }
chk(){ if [ "$2" = "$3" ]; then ok "$1 ($3)"; else no "$1: got '$2' want '$3'"; fi; }

echo "== package: $QPKG"
echo "   $(stat -c%s "$QPKG") bytes"

# ---------------------------------------------------------------- phase 1
echo
echo "== 1. structure"
python3 - "$QPKG" "$W/payload" <<'PY'
import sys, zlib, io, tarfile, os
pkg, dest = sys.argv[1], sys.argv[2]
d = open(pkg, 'rb').read()
offs, i = [], 0
while True:
    j = d.find(b'\x1f\x8b\x08', i)
    if j < 0: break
    offs.append(j); i = j + 1
for off in offs:
    try:
        o = zlib.decompressobj(16 + zlib.MAX_WBITS)
        out = o.decompress(d[off:]) + o.flush()
        if not o.eof: continue
        tf = tarfile.open(fileobj=io.BytesIO(out))
        if './ferrofin' in tf.getnames():
            os.makedirs(dest, exist_ok=True)
            tf.extractall(dest, filter='tar')
            for m in sorted(tf.getmembers(), key=lambda x: x.name):
                if not m.isdir() and not m.name.startswith('./web/'):
                    print(f"   {m.name:32s} {m.size:>10d}  {oct(m.mode)}")
            print(f"   ./web/                              {sum(1 for m in tf.getmembers() if m.name.startswith('./web/') and not m.isdir())} files")
            sys.exit(0)
    except Exception:
        continue
sys.exit("could not locate the data archive inside the package")
PY
[ $? -eq 0 ] || { no "extract data archive"; exit 1; }

R="$W/payload"
[ -x "$R/ferrofin" ] && ok "server binary is executable" || no "server binary not executable"
[ -x "$R/ffmpeg-over-ip-client" ] && ok "ffmpeg-over-ip client is executable" || no "ffmpeg-over-ip client not executable"
[ -x "$R/ffprobe" ] && ok "ffprobe client is executable" || no "ffprobe client not executable"
# The client dispatches on its argv[0] basename: "ffprobe" in the name means
# ffprobe, anything else means ffmpeg. Both roles must ship under the right
# names, or ferrofin's ffprobe calls get ffmpeg output and scan probing breaks.
case "$(basename "$R/ffprobe")" in
    *ffprobe*) ok "ffprobe name dispatches as ffprobe" ;;
    *)         no "ffprobe name does not contain 'ffprobe'" ;;
esac
case "$(basename "$R/ffmpeg-over-ip-client")" in
    *ffprobe*) no "ffmpeg client name contains 'ffprobe'" ;;
    *)         ok "ffmpeg client name does not contain 'ffprobe'" ;;
esac
# The service script is shipped 0644 and made executable by pkg_post_install on
# the NAS (qbuild does not carry the exec bit), so only presence is asserted
# here — the chmod lives in package_routines.
[ -f "$R/ferrofin.sh" ] && ok "service script present" || no "service script missing"
[ -f "$R/ferrofin.conf" ] && ok "ferrofin.conf present" || no "ferrofin.conf missing"
[ -f "$R/LICENSE" ] && ok "upstream LICENSE present" || no "upstream LICENSE missing"
[ -f "$R/SOURCE.txt" ] && ok "SOURCE.txt present" || no "SOURCE.txt missing"
grep -q '^version:' "$R/SOURCE.txt" 2>/dev/null && ok "SOURCE.txt states a version" || no "SOURCE.txt has no version"
# The ffmpeg-over-ip client is a separate upstream project with its own split
# licence; both halves must ship beside the payload they belong to.
[ -f "$R/LICENSE.ffmpeg-over-ip" ] && ok "ffmpeg-over-ip LICENSE present" || no "ffmpeg-over-ip LICENSE missing"
[ -f "$R/LICENSE.ffmpeg-over-ip-fio" ] && ok "ffmpeg-over-ip fio/ licence present" || no "ffmpeg-over-ip fio/ licence missing"
[ -f "$R/THIRD-PARTY-NOTICES.txt" ] && ok "third-party notices present" || no "third-party notices missing"
for g in .qpkg_icon.gif .qpkg_icon_80.gif .qpkg_icon_gray.gif; do
    if [ -f "$R/$g" ]; then ok "icon $g"; else no "icon $g missing"; fi
done

# The web client is part of the payload: without it the server is API-only.
[ -f "$R/web/index.html" ] && ok "web client index.html shipped" || no "web client index.html missing"
n_web=$(find "$R/web" -type f 2>/dev/null | wc -l)
[ "$n_web" -gt 200 ] && ok "web client assets shipped ($n_web files)" || no "web client assets missing ($n_web files)"

# The whole point of the musl build: these must be static, or the NAS
# (glibc 2.21) cannot load them.
if command -v file >/dev/null 2>&1; then
    chk "ferrofin is statically linked" "$(file -b "$R/ferrofin" | grep -c 'statically linked')" "1"
    chk "ffmpeg-over-ip-client is statically linked" "$(file -b "$R/ffmpeg-over-ip-client" | grep -c 'statically linked')" "1"
    chk "ffprobe is statically linked" "$(file -b "$R/ffprobe" | grep -c 'statically linked')" "1"
fi
# ...and neither may carry a dynamic loader at all.
if command -v readelf >/dev/null 2>&1; then
    chk "server has no dynamic interpreter" "$(readelf -l "$R/ferrofin" 2>/dev/null | grep -c 'interpreter')" "0"
    chk "client has no dynamic interpreter" "$(readelf -l "$R/ffmpeg-over-ip-client" 2>/dev/null | grep -c 'interpreter')" "0"
    chk "ffprobe has no dynamic interpreter" "$(readelf -l "$R/ffprobe" 2>/dev/null | grep -c 'interpreter')" "0"
fi
# No ffmpeg is shipped: that is the point of ffmpeg-over-ip.
[ -e "$R/ffmpeg" ] && no "an ffmpeg binary is shipped (should be delegated)" || ok "no ffmpeg shipped"

# Nothing in the payload may download anything at run time.
found_dl=""
for f in curl wget aria2c fetch nc python python3 perl busybox; do
    [ -e "$R/$f" ] && found_dl="$found_dl $f"
done
[ -z "$found_dl" ] && ok "no downloader in the payload" || no "payload contains:$found_dl"

# ---------------------------------------------------------------- phase 2/3
run_phase(){ # $1=label  $2=PATH to use
    local label=$1 path=$2
    local root="$W/root.$label"
    local bin="$W/bin.$label"
    local data="$W/data.$label"
    rm -rf "$root" "$data"; mkdir -p "$root/data" "$bin" "$data"
    cp "$R"/ferrofin "$R"/ffmpeg-over-ip-client "$R"/ffprobe "$R"/ferrofin.sh "$R"/ferrofin.conf "$root/"
    cp -a "$R/web" "$root/web"

    # Point the app at a data directory OUTSIDE the package (the shipped
    # default derives one, but an explicit path makes the assertion exact), and
    # seed an admin password so the auth check has something to check.
    sed -i "s#^DATA_DIR=.*#DATA_DIR=\"$data\"#" "$root/ferrofin.conf"
    sed -i "s#^PORT=.*#PORT=\"$TEST_PORT\"#" "$root/ferrofin.conf"
    sed -i "s#^ADMIN_PASSWORD=.*#ADMIN_PASSWORD=\"Ferrofin-Test-Pw-1\"#" "$root/ferrofin.conf"
    # FFMPEG_SERVER stays empty: the degraded path is the one that must work
    # without a GPU box, and it is what the harness can actually exercise.

    cat > "$bin/getcfg" <<EOF
#!/bin/sh
case "\$2" in
  Install_Path) echo "$root" ;;
  Enable)       echo "TRUE" ;;
  Web_Port)     echo "$TEST_PORT" ;;
esac
EOF
    printf '#!/bin/sh\nexit 0\n' > "$bin/write_log"
    chmod +x "$bin/getcfg" "$bin/write_log"

    sed -e "s#/sbin/getcfg#$bin/getcfg#g" -e "s#/sbin/write_log#$bin/write_log#g" \
        "$root/ferrofin.sh" > "$bin/svc.sh"
    chmod +x "$bin/svc.sh"

    echo
    echo "== 2. runtime ($label)"
    PATH="$path" "$bin/svc.sh" start >"$bin/start.out" 2>&1
    chk "start exit" "$?" "0"
    grep -q 'detach method' "$bin/start.out" && ok "reports detach method: $(sed -n 's/.*detach method: //p' "$bin/start.out" | tail -1)" \
        || no "no detach method logged"
    # The degraded path must be announced, not silent: no transcoding and no
    # scan probes is a real loss of function and the admin has to be told.
    grep -q 'FFMPEG_SERVER is empty' "$bin/start.out" \
        && ok "warned that transcoding is disabled" \
        || no "no warning about the empty FFMPEG_SERVER"
    # The socket wait must actually find the port. A mismatched variable name
    # here silently degrades into a 15 second stall on every start.
    grep -q "listening on port $TEST_PORT" "$bin/start.out" \
        && ok "waited for the listen socket" \
        || no "did not report the listen socket on port $TEST_PORT"

    # The app's own HTTP surface. /System/Info/Public is the smoke test the
    # upstream README names; it needs no authentication.
    chk "GET /System/Info/Public" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/System/Info/Public")" "200"
    # The body must be parseable JSON, not a bare 200 from something else.
    chk "public info is JSON" \
        "$(curl -s -m 10 "http://127.0.0.1:$TEST_PORT/System/Info/Public" \
            | python3 -c 'import json,sys; json.load(sys.stdin); print("json")' 2>/dev/null)" "json"
    # The web client is served by the same binary, at /web.
    chk "GET /web/" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/web/")" "200"
    chk "GET /web/ is HTML" "$(curl -s -m 10 "http://127.0.0.1:$TEST_PORT/web/" | grep -ci '<html')" "1"

    local pid; pid=$(cat "$root/data/ferrofin.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then ok "pid alive ($pid)"; else no "pid not alive"; fi

    # The database must live in DATA_DIR, outside the package: uninstall empties
    # $QPKG_ROOT/data, and the library's database cannot be disposable.
    [ -d "$data" ] && ok "data directory created outside the package" || no "data directory missing"
    if [ -n "$pid" ] && [ -r "/proc/$pid/environ" ]; then
        local env; env=$(tr '\0' '\n' < "/proc/$pid/environ")
        chk "FERROFIN_DATA_DIR is the configured data dir" \
            "$(echo "$env" | sed -n 's/^FERROFIN_DATA_DIR=//p')" "$data"
        chk "FERROFIN_WEB_DIR is inside the package" \
            "$(echo "$env" | sed -n 's/^FERROFIN_WEB_DIR=//p' | cut -c1-${#root})" "$root"
        chk "FERROFIN_FFMPEG_PATH is unset (no ffmpeg configured)" \
            "$(echo "$env" | grep -c '^FERROFIN_FFMPEG_PATH=')" "0"
        local tmpdir; tmpdir=$(echo "$env" | sed -n 's/^TMPDIR=//p')
        chk "TMPDIR is set" "$([ -n "$tmpdir" ] && echo set || echo unset)" "set"
        # Compare against the system temp dir by value: the fake root lives
        # under /tmp here, so a path-prefix test would be meaningless.
        chk "TMPDIR is not the system temp dir" \
            "$([ "$tmpdir" != "/tmp" ] && [ "$tmpdir" != "${TMPDIR:-}" ] && echo yes || echo no)" "yes"
    else
        no "could not read /proc/$pid/environ"
    fi

    # Nothing disposable may hold the database.
    if find "$root/data" -name '*.db' -o -name 'ferrofin.db' 2>/dev/null | grep -q .; then
        no "database written under \$QPKG_ROOT/data (wiped on uninstall)"
    else
        ok "no database under \$QPKG_ROOT/data"
    fi
    # ...and the real one is where it was told to be.
    if [ -n "$pid" ]; then
        sleep 2
        find "$data" -maxdepth 2 -name '*.db' 2>/dev/null | grep -q . \
            && ok "database created in DATA_DIR" || no "no database in DATA_DIR"
    fi

    # The seeded admin must be reachable with the configured password.
    # Jellyfin's AuthenticateByName wants the PascalCase body (Username + Pw,
    # not password) AND a MediaBrowser Authorization header: without the
    # header the request is a 400 before the credentials are even looked at.
    local auth_hdr='Authorization: MediaBrowser Client="test", Device="test", DeviceId="test", Version="1.0"'
    local auth
    auth=$(curl -s -m 10 -X POST -H 'Content-Type: application/json' -H "$auth_hdr" \
        -d '{"Username":"admin","Pw":"Ferrofin-Test-Pw-1"}' \
        "http://127.0.0.1:$TEST_PORT/Users/AuthenticateByName")
    chk "admin authenticates with the configured password" \
        "$(echo "$auth" | grep -c 'AccessToken')" "1"
    # ...and a wrong password is refused.
    chk "wrong password is refused" \
        "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "$auth_hdr" \
            -d '{"Username":"admin","Pw":"wrong"}' \
            "http://127.0.0.1:$TEST_PORT/Users/AuthenticateByName")" "401"

    # Nothing may be downloaded at run time.
    if grep -qi 'downloading\|downloaded' "$root/data/log/ferrofin.log" 2>/dev/null; then
        no "the app tried to download something"
    else
        ok "no download attempted"
    fi

    PATH="$path" "$bin/svc.sh" status >/dev/null 2>&1 && ok "status reports running" || no "status says not running"

    # rotate: pad past the 10 MB ceiling, expect a rotation; then expect no second one
    head -c 11000000 /dev/zero | tr '\0' 'x' >> "$root/data/log/ferrofin.log"
    PATH="$path" "$bin/svc.sh" rotate >/dev/null 2>&1
    chk "rotate emptied live log" "$(stat -c%s "$root/data/log/ferrofin.log")" "0"
    [ -s "$root/data/log/ferrofin.log.1" ] && ok "rotate kept previous log as .1" || no "no .1 after rotate"
    PATH="$path" "$bin/svc.sh" rotate >/dev/null 2>&1
    [ -f "$root/data/log/ferrofin.log.2" ] && no "rotate fired below the ceiling" || ok "rotate is size-gated"

    PATH="$path" "$bin/svc.sh" stop >/dev/null 2>&1
    sleep 1
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then no "still alive after stop"; else ok "stopped cleanly"; fi
    [ -f "$root/data/ferrofin.pid" ] && no "pid file left behind" || ok "pid file removed"
    local after; after=$(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/System/Info/Public" 2>/dev/null)
    # curl prints 000 and exits non-zero on a closed port; don't append another
    [ -n "$after" ] || after=000
    chk "port released" "$after" "000"
}

# ------------------------------------------------- edge cases: ffmpeg wiring
# Two configurations the degraded path above does not cover: a client that is
# missing must fail loudly, and a server address with no secret can never
# complete the handshake, so starting anyway would look healthy and transcode
# nothing.
edge_cases(){
    local root="$W/root.edge"
    local bin="$W/bin.edge"
    local data="$W/data.edge"
    rm -rf "$root" "$data"; mkdir -p "$root/data" "$bin" "$data"
    cp "$R"/ferrofin "$R"/ferrofin.sh "$R"/ferrofin.conf "$root/"
    cp -a "$R/web" "$root/web"

    cat > "$bin/getcfg" <<EOF
#!/bin/sh
case "\$2" in
  Install_Path) echo "$root" ;;
  Enable)       echo "TRUE" ;;
  Web_Port)     echo "$TEST_PORT" ;;
esac
EOF
    printf '#!/bin/sh\nexit 0\n' > "$bin/write_log"
    chmod +x "$bin/getcfg" "$bin/write_log"
    sed -e "s#/sbin/getcfg#$bin/getcfg#g" -e "s#/sbin/write_log#$bin/write_log#g" \
        "$root/ferrofin.sh" > "$bin/svc.sh"
    chmod +x "$bin/svc.sh"

    echo
    echo "== 2. runtime (edge cases)"

    sed -i "s#^DATA_DIR=.*#DATA_DIR=\"$data\"#" "$root/ferrofin.conf"
    sed -i "s#^PORT=.*#PORT=\"$TEST_PORT\"#" "$root/ferrofin.conf"

    # A data directory that cannot exist is a hard failure, not a silent empty
    # library.
    sed -i "s#^DATA_DIR=.*#DATA_DIR=\"/proc/ferrofin-nope/data\"#" "$root/ferrofin.conf"
    "$bin/svc.sh" start >"$bin/start1.out" 2>&1
    chk "start with an unusable data dir fails" "$([ $? -ne 0 ] && echo nonzero || echo zero)" "nonzero"
    grep -q 'data directory does not exist' "$bin/start1.out" \
        && ok "the failure names the data directory" || no "no clear error about the data directory"
    [ -f "$root/data/ferrofin.pid" ] && no "pid file left behind after a failed start" \
        || ok "no pid file after a failed start"

    # A configured ffmpeg server with no secret: the handshake cannot succeed.
    # 127.0.0.1:1 is deliberately a closed local port, so a client that does try
    # to connect gets ECONNREFUSED at once rather than a routing timeout.
    sed -i "s#^DATA_DIR=.*#DATA_DIR=\"$data\"#" "$root/ferrofin.conf"
    sed -i "s#^FFMPEG_SERVER=.*#FFMPEG_SERVER=\"127.0.0.1:1\"#" "$root/ferrofin.conf"
    sed -i "s#^FFMPEG_SECRET=.*#FFMPEG_SECRET=\"\"#" "$root/ferrofin.conf"
    "$bin/svc.sh" start >"$bin/start2.out" 2>&1
    chk "start with no ffmpeg secret fails" "$([ $? -ne 0 ] && echo nonzero || echo zero)" "nonzero"
    grep -q 'FFMPEG_SECRET is empty' "$bin/start2.out" \
        && ok "the failure names the missing secret" || no "no clear error about the secret"

    # A configured server whose client binary is missing must fail rather than
    # start without transcoding silently.
    cp "$R"/ffmpeg-over-ip-client "$root/"
    sed -i "s#^FFMPEG_SECRET=.*#FFMPEG_SECRET=\"0123456789abcdef\"#" "$root/ferrofin.conf"
    rm -f "$root/ffmpeg-over-ip-client"
    "$bin/svc.sh" start >"$bin/start3.out" 2>&1
    chk "start with a missing client fails" "$([ $? -ne 0 ] && echo nonzero || echo zero)" "nonzero"
    grep -q 'client missing' "$bin/start3.out" \
        && ok "the failure names the missing client" || no "no clear error about the client"

    # Both roles present: the service starts (it never dials the server at start;
    # ferrofin only reaches it when something actually transcodes).
    cp "$R"/ffmpeg-over-ip-client "$R"/ffprobe "$root/"
    "$bin/svc.sh" start >"$bin/start4.out" 2>&1
    chk "start with both client names present" "$?" "0"
    grep -q "transcoding via ffmpeg-over-ip at 127.0.0.1:1" "$bin/start4.out" \
        && ok "logs the configured transcode server" || no "no log of the transcode server"
    # The client reads FFMPEG_OVER_IP_CLIENT_*, not SERVER_* (that pair is the
    # GPU daemon's). Exporting the wrong pair leaves the client with no config
    # at all, and it fails at transcode time with "no config file found".
    local pid4; pid4=$(cat "$root/data/ferrofin.pid" 2>/dev/null)
    if [ -n "$pid4" ] && [ -r "/proc/$pid4/environ" ]; then
        local env4; env4=$(tr '\0' '\n' < "/proc/$pid4/environ")
        chk "client gets FFMPEG_OVER_IP_CLIENT_ADDRESS" \
            "$(echo "$env4" | sed -n 's/^FFMPEG_OVER_IP_CLIENT_ADDRESS=//p')" "127.0.0.1:1"
        chk "client gets FFMPEG_OVER_IP_CLIENT_AUTH_SECRET" \
            "$(echo "$env4" | sed -n 's/^FFMPEG_OVER_IP_CLIENT_AUTH_SECRET=//p')" "0123456789abcdef"
        chk "no FFMPEG_OVER_IP_SERVER_* env leaked" \
            "$(echo "$env4" | grep -c '^FFMPEG_OVER_IP_SERVER_')" "0"
    else
        no "could not read /proc/$pid4/environ"
    fi
    "$bin/svc.sh" stop >/dev/null 2>&1

    # ...and the ffprobe name is required too: without it ferrofin's probe calls
    # would be answered by the ffmpeg role.
    rm -f "$root/ffprobe"
    "$bin/svc.sh" start >"$bin/start5.out" 2>&1
    chk "start with a missing ffprobe fails" "$([ $? -ne 0 ] && echo nonzero || echo zero)" "nonzero"
    grep -q 'ffprobe client missing' "$bin/start5.out" \
        && ok "the failure names the missing ffprobe" || no "no clear error about ffprobe"
}

# normal environment (setsid usually present)
run_phase setsid "$PATH"

# Thin PATH with no setsid on it. This is the regression test for the real bug:
# the script must still find setsid by absolute path. The trap-hup branch is only
# reachable on a host that genuinely lacks setsid, so it cannot be forced here.
np="$W/nopath"; mkdir -p "$np"
for b in sh cat sleep grep kill tail mv wc mkdir sync rm ls sed tr cut awk netstat curl head stat find; do
    p=$(command -v "$b" 2>/dev/null) && ln -sf "$p" "$np/$b"
done
run_phase thin-path "$np"

edge_cases

echo
echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1