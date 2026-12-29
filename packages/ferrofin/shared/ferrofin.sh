#!/bin/sh
######################################################################
# Ferrofin QPKG service script.
#
# Called by QTS as: start | stop | restart | status | remove
# Called by cron as: rotate
#
# Notes that shaped this script:
#   * ferrofin runs in the FOREGROUND and never daemonizes, so
#     start) backgrounds it and records a pid.
#   * Paths are absolute and resolved at run time, so the package keeps
#     working across a volume migration.
#   * The Enable check is mandatory: QTS still runs this script at boot
#     even when the app is disabled, and without the check a disabled
#     service gets restarted.
#   * The database is NOT under $QPKG_ROOT/data: that directory is wiped on
#     uninstall (rsync --delete + rm -rf), and the database is the library.
#     Only logs, the pid file and temp files live there.
#   * There is no ffmpeg on this NAS. Ferrofin is pointed at the
#     ffmpeg-over-ip client, which forwards every ffmpeg/ffprobe invocation
#     over TCP to a machine that does run it. An empty FFMPEG_SERVER means no
#     transcoding: ferrofin treats that as degraded and keeps serving.
######################################################################

CONF=/etc/config/qpkg.conf
QPKG_NAME="Ferrofin"

QPKG_ROOT=$(/sbin/getcfg "$QPKG_NAME" Install_Path -f "$CONF")

BIN="$QPKG_ROOT/ferrofin"
WEB="$QPKG_ROOT/web"
CLIENT="$QPKG_ROOT/ffmpeg-over-ip-client"
PROBE="$QPKG_ROOT/ffprobe"
APPCFG="$QPKG_ROOT/ferrofin.conf"
DATA="$QPKG_ROOT/data"
LOGDIR="$DATA/log"
LOG="$LOGDIR/ferrofin.log"
PIDF="$DATA/ferrofin.pid"

# The port QTS knows about. ferrofin.conf may override it; the App Center's
# "Web UI" link uses the QTS value, so the two are read from the same place.
PORT=$(/sbin/getcfg "$QPKG_NAME" Web_Port -d 8096 -f "$CONF")

# 10 MB ceiling; the daily cron job only rotates when this is exceeded.
LOGSZ_MAX=10485760
# Files kept: ferrofin.log, ferrofin.log.1, ferrofin.log.2
LOG_KEEP=2

log_msg(){
    echo "[$QPKG_NAME] $*"
    /sbin/write_log "[$QPKG_NAME] $*" 4 2>/dev/null
}

err_msg(){
    echo "[$QPKG_NAME] ERROR: $*" >&2
    /sbin/write_log "[$QPKG_NAME] ERROR: $*" 1 2>/dev/null
}

# Read a KEY="value" line out of the app config. A missing or malformed
# line yields the supplied default, so a broken config never stops the
# package from starting with sane values.
cfg_get(){
    _key="$1"; _def="$2"; _val=""
    if [ -f "$APPCFG" ]; then
        _val=$(sed -n "s/^[[:space:]]*${_key}[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*\$/\1/p" "$APPCFG" 2>/dev/null | tail -1)
    fi
    if [ -n "$_val" ]; then
        echo "$_val"
    else
        echo "$_def"
    fi
}

is_running(){
    [ -f "$PIDF" ] || return 1
    _pid=$(cat "$PIDF" 2>/dev/null)
    [ -n "$_pid" ] || return 1
    kill -0 "$_pid" 2>/dev/null || return 1
    # guard against a recycled pid belonging to something else
    grep -q "ferrofin" "/proc/$_pid/cmdline" 2>/dev/null || return 1
    return 0
}

do_start(){
    ENABLED=$(/sbin/getcfg "$QPKG_NAME" Enable -u -d FALSE -f "$CONF")
    if [ "$ENABLED" != "TRUE" ]; then
        echo "$QPKG_NAME is disabled."
        exit 1
    fi

    if is_running; then
        log_msg "already running (pid $(cat "$PIDF"))"
        exit 0
    fi

    if [ ! -x "$BIN" ]; then
        err_msg "binary missing or not executable: $BIN"
        exit 1
    fi

    # The web client is served from disk. Without it ferrofin runs
    # API-only: no dashboard, no setup wizard, so a native client cannot be
    # finished setting up. Refuse rather than start half-working.
    if [ ! -f "$WEB/index.html" ]; then
        err_msg "web client missing: $WEB/index.html"
        exit 1
    fi

    PORT=$(cfg_get PORT "$PORT")
    HOST=$(cfg_get HOST "0.0.0.0")
    DATA_DIR=$(cfg_get DATA_DIR "")
    FFMPEG_SERVER=$(cfg_get FFMPEG_SERVER "")
    FFMPEG_SECRET=$(cfg_get FFMPEG_SECRET "")
    ADMIN_PASSWORD=$(cfg_get ADMIN_PASSWORD "")

    # An empty DATA_DIR means the packaged default: a sibling of the install
    # directory, so the database survives an uninstall that empties
    # $QPKG_ROOT/data.
    [ -n "$DATA_DIR" ] || DATA_DIR="$(dirname "$QPKG_ROOT")/Ferrofin-data"

    if [ ! -d "$DATA_DIR" ]; then
        if mkdir -p "$DATA_DIR" 2>/dev/null; then
            log_msg "created the data directory $DATA_DIR"
        else
            err_msg "data directory does not exist and cannot be created: $DATA_DIR"
            err_msg "edit $APPCFG (DATA_DIR) and restart"
            exit 1
        fi
    fi

    mkdir -p "$LOGDIR" "$DATA/tmp" || {
        err_msg "cannot create $DATA"
        exit 1
    }

    # Preserve the previous run's log across restarts. This is NOT the size
    # bound (that is the cron 'rotate' action); it exists so a post-crash
    # log survives the restart that follows it.
    [ -s "$LOG" ] && mv -f "$LOG" "$LOG.1"

    log_msg "starting $BIN on port $PORT (data: $DATA_DIR)"

    # Configuration for the app. Every path is absolute.
    FERROFIN_DATA_DIR="$DATA_DIR"
    FERROFIN_WEB_DIR="$WEB"
    FERROFIN_BIND_ADDR="$HOST"
    FERROFIN_PORT="$PORT"
    # Human-readable stdout: this log is read by a person, not a pipeline.
    # (ferrofin's own file log under $DATA_DIR/log is always plain text.)
    FERROFIN_LOG_FORMAT="text"
    # QTS's /tmp is a small tmpfs. Transcode segments and scratch writes go
    # to the volume instead.
    TMPDIR="$DATA/tmp"
    export FERROFIN_DATA_DIR FERROFIN_WEB_DIR FERROFIN_BIND_ADDR FERROFIN_PORT
    export FERROFIN_LOG_FORMAT TMPDIR

    if [ -n "$ADMIN_PASSWORD" ]; then
        FERROFIN_ADMIN_PASSWORD="$ADMIN_PASSWORD"
        export FERROFIN_ADMIN_PASSWORD
    else
        # A fresh database seeds an admin with NO password. Say so once, at
        # the moment it matters, rather than leaving it to be discovered.
        log_msg "WARNING: no ADMIN_PASSWORD set — the seeded admin has no password until the /web wizard sets one"
    fi

    # ffmpeg lives on another machine. Point ferrofin at the ffmpeg-over-ip
    # client for BOTH binaries: it impersonates ffmpeg and ffprobe alike, and
    # ferrofin takes explicit paths, so one binary serves both.
    if [ -n "$FFMPEG_SERVER" ]; then
        # Config validation first: this is independent of files on disk, and
        # an empty secret can never complete the handshake.
        if [ -z "$FFMPEG_SECRET" ]; then
            err_msg "FFMPEG_SERVER is set but FFMPEG_SECRET is empty — the handshake will fail"
            exit 1
        fi
        if [ ! -x "$CLIENT" ]; then
            err_msg "ffmpeg-over-ip client missing or not executable: $CLIENT"
            exit 1
        fi
        # The client picks its role from its argv[0] basename: it acts as
        # ffprobe only when that name contains "ffprobe". Ferrofin needs both
        # roles, so both names have to be shipped — see fetch-ferrofin.sh.
        if [ ! -x "$PROBE" ]; then
            err_msg "ffprobe client missing or not executable: $PROBE"
            exit 1
        fi
        FERROFIN_FFMPEG_PATH="$CLIENT"
        FERROFIN_FFPROBE_PATH="$PROBE"
        export FERROFIN_FFMPEG_PATH FERROFIN_FFPROBE_PATH
        # The client reads its own settings from these, not from a config
        # file, so the service script is the whole configuration layer.
        # CLIENT_*, not SERVER_*: the two roles read different names, and the
        # SERVER_* pair is what the GPU box's daemon reads.
        FFMPEG_OVER_IP_CLIENT_ADDRESS="$FFMPEG_SERVER"
        FFMPEG_OVER_IP_CLIENT_AUTH_SECRET="$FFMPEG_SECRET"
        export FFMPEG_OVER_IP_CLIENT_ADDRESS FFMPEG_OVER_IP_CLIENT_AUTH_SECRET
        log_msg "transcoding via ffmpeg-over-ip at $FFMPEG_SERVER"
    else
        # Degraded, and deliberately so: ferrofin keeps serving direct play
        # and only loses transcoding and ffprobe-based scan metadata.
        log_msg "WARNING: FFMPEG_SERVER is empty — no transcoding, and library scans cannot probe media files"
    fi

    cd "$QPKG_ROOT" || { err_msg "cannot cd to $QPKG_ROOT"; exit 1; }

    # Detach without trusting PATH or assuming nohup exists.
    #
    # QTS has no systemd and often no setsid on PATH, so probe fixed
    # locations first rather than trusting `command -v`. This NAS reported
    # "nohup: command not found" before, which means a PATH-only probe is
    # not enough.
    _SETSID=""
    for _c in /usr/bin/setsid /bin/setsid /usr/sbin/setsid /sbin/setsid /usr/local/bin/setsid; do
        if [ -x "$_c" ]; then _SETSID="$_c"; break; fi
    done
    if [ -z "$_SETSID" ] && command -v setsid >/dev/null 2>&1; then
        _SETSID=$(command -v setsid)
    fi

    if [ -n "$_SETSID" ]; then
        _DETACH="setsid($_SETSID)"
        "$_SETSID" /bin/sh -c 'echo $$ > "$1"; trap "" HUP; exec "$2"' \
            ferrofindetach "$PIDF" "$BIN" </dev/null >>"$LOG" 2>&1 &
    elif [ -x /bin/busybox ] && /bin/busybox setsid true >/dev/null 2>&1; then
        _DETACH="busybox-setsid"
        /bin/busybox setsid /bin/sh -c 'echo $$ > "$1"; trap "" HUP; exec "$2"' \
            ferrofindetach "$PIDF" "$BIN" </dev/null >>"$LOG" 2>&1 &
    else
        # Last resort. trap "" HUP is exactly what nohup does, but it does NOT
        # create a new session — if QTS kills this process group, the server
        # dies with it. Record enough context to diagnose that if it happens.
        _DETACH="trap-hup"
        log_msg "no setsid found; PATH=$PATH"
        /bin/sh -c 'echo $$ > "$1"; trap "" HUP; exec "$2"' \
            ferrofindetach "$PIDF" "$BIN" </dev/null >>"$LOG" 2>&1 &
    fi
    log_msg "detach method: $_DETACH"

    # Do not judge liveness on the first instant: between fork and exec the pid
    # exists but its /proc cmdline is still the shell, so a naive check reports
    # failure on a perfectly healthy start. Wait for the pid file, and tell
    # "still starting" apart from "died".
    _n=0
    _dead=0
    while [ "$_n" -lt 20 ]; do
        is_running && break
        if [ -s "$PIDF" ]; then
            _pid=$(cat "$PIDF" 2>/dev/null)
            if [ -n "$_pid" ] && ! kill -0 "$_pid" 2>/dev/null; then
                _dead=1
                break
            fi
        fi
        sleep 1
        _n=$((_n + 1))
    done

    if ! is_running; then
        if [ "$_dead" -eq 1 ]; then
            err_msg "ferrofin exited during startup; see $LOG"
        else
            err_msg "ferrofin did not become ready within 20s"
        fi
        tail -n 20 "$LOG" 2>/dev/null
        rm -f "$PIDF"
        exit 1
    fi

    # A live pid is not the same as a bound socket. QTS returns from `start`
    # and immediately offers the UI, and a client that connects in that window
    # gets ECONNREFUSED — indistinguishable from "not running". Wait for the
    # listen socket, bounded.
    if command -v netstat >/dev/null 2>&1; then
        _n=0
        while [ "$_n" -lt 15 ]; do
            if netstat -tln 2>/dev/null | grep -q "[:.]${PORT} "; then
                log_msg "listening on port $PORT"
                _n=-1
                break
            fi
            sleep 1
            _n=$((_n + 1))
        done
        [ "$_n" -eq 15 ] && log_msg "pid is up but port $PORT is not listening yet"
    fi

    log_msg "started (pid $(cat "$PIDF"))"
}

do_stop(){
    if ! is_running; then
        log_msg "not running"
        rm -f "$PIDF"
        exit 0
    fi
    _pid=$(cat "$PIDF")
    log_msg "stopping pid $_pid"

    # SIGTERM first: the server drains open sessions before it exits, so a
    # request in flight is not cut off mid-write.
    kill -TERM "$_pid" 2>/dev/null

    _n=0
    while [ "$_n" -lt 30 ]; do
        kill -0 "$_pid" 2>/dev/null || break
        sleep 1
        _n=$((_n + 1))
    done

    if kill -0 "$_pid" 2>/dev/null; then
        err_msg "did not exit gracefully within 30s, sending SIGKILL"
        kill -9 "$_pid" 2>/dev/null
    fi

    rm -f "$PIDF"
    sync
    log_msg "stopped"
}

do_status(){
    if is_running; then
        echo "$QPKG_NAME is running (pid $(cat "$PIDF"), port $PORT)"
        exit 0
    fi
    echo "$QPKG_NAME is not running"
    exit 1
}

# Cron-driven size cap. Rotates only when the file has actually grown past the
# ceiling, so it is a safety net rather than a scheduled disturbance.
do_rotate(){
    [ -f "$LOG" ] || exit 0
    SIZE=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    [ "$SIZE" -gt "$LOGSZ_MAX" ] || exit 0

    _i=$LOG_KEEP
    while [ $_i -gt 1 ]; do
        _prev=$((_i - 1))
        [ -f "$LOG.$_prev" ] && mv -f "$LOG.$_prev" "$LOG.$_i"
        _i=$_prev
    done
    mv -f "$LOG" "$LOG.1"
    : > "$LOG"
    log_msg "rotated log ($SIZE bytes)"
}

case "$1" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) do_stop; do_start ;;
    status)  do_status ;;
    rotate)  do_rotate ;;
    remove)  do_stop ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|rotate|remove}"
        exit 1
        ;;
esac

exit 0