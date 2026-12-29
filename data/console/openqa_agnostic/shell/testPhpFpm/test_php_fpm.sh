#!/bin/bash
#
# php-fpm functional and configuration test.
#
# TAP output; the only test library used is tap-producer.sh from
# https://github.com/manfredi/tap-producer-sh (vendored next to this script
# or pointed to by TAP_PRODUCER).
#
# Non-destructive: the packaged configuration is only read.  Every runtime
# check runs against a private FPM master under /tmp that is removed on exit.
# The packaged php-fpm.service is started only when systemd is PID 1 and only
# if it was not already running; it is stopped again on exit (service check).
#
# Notes:
# - FastCGI requests are built as raw FastCGI records in bash.  TCP goes
#   through bash /dev/tcp, the unix socket through `nc -U`.  No perl/python,
#   no cgi-fcgi, no web server is needed.
# - Distro agnostic: version directory (php8, php8.2, ...), pool layout and
#   listen target are discovered from the installed package.
#
# Usage:
#   ./php-fpm-functest.sh                     # TAP on stdout, diagnostics on stderr
#   PHP_FPM_TEST_HEADER=php_fpm.tap ./php-fpm-functest.sh   # prepend the openQA TAP header
#   TAP_PRODUCER=/path/to/tap-producer.sh ./php-fpm-functest.sh
#   PHP_FPM_DEBUG=1 ./php-fpm-functest.sh     # dump the raw FastCGI responses
#
# Requirements: bash, php-fpm, coreutils, grep, sed, and netcat (`nc -U`);
# the nc requirement is reported as a failing test, not silently skipped.

set -u

# --- work directory and cleanup -------------------------------------------
# The cleanup trap is installed before the library is sourced: tap-producer.sh
# chains an existing EXIT trap instead of replacing it, so both run.
B=$(mktemp -d /tmp/php-fpm-functest.XXXXXX) || exit 2
service_started=0
fpm_started=0

note() { printf '# %s\n' "$*" >&2; }
dump() { # FILE [LINES]
    local file=$1 lines=${2:-8}
    [ -s "$file" ] || return 0
    note "--- $file (last $lines lines) ---"
    tail -n "$lines" "$file" | sed 's/^/# /' >&2
}

# shellcheck disable=SC2329  # called from the EXIT trap
cleanup() {
    local pid
    if [ "$service_started" = 1 ]; then
        systemctl stop php-fpm >/dev/null 2>&1 || true
    fi
    if [ "$fpm_started" = 1 ] && [ -s "$B/fpm/php-fpm.pid" ]; then
        pid=$(cat "$B/fpm/php-fpm.pid" 2>/dev/null || true)
        if [ -n "$pid" ]; then
            kill -QUIT "$pid" 2>/dev/null || true
            for _ in {1..10}; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.2
            done
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -rf "$B"
}
trap cleanup EXIT

# --- library ---------------------------------------------------------------
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for lib in "${TAP_PRODUCER:-}" "$here/tap-producer.sh" "$here/../tap-producer.sh"; do
    if [ -n "$lib" ] && [ -r "$lib" ]; then
        # shellcheck source=/dev/null
        . "$lib"
        break
    fi
done
if [ -z "${TAP_PRODUCER_LOADED:-}" ]; then
    echo "php-fpm-functest: tap-producer.sh not found (set TAP_PRODUCER)" >&2
    exit 2
fi

# A leading "<name>.tap .." line is what openQA's TAP parser needs before it
# accepts test points; it is emitted from the shell, not by the library.
[ -n "${PHP_FPM_TEST_HEADER:-}" ] && printf '%s ..\n' "$PHP_FPM_TEST_HEADER"

# --- helpers ---------------------------------------------------------------
eq() { # DESC EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then
        ok 1 "$1 (= $3)"
    else
        ok 0 "$1 (expected '$2', got '$3')"
    fi
}

contains() { # DESC NEEDLE FILE
    if grep -qF -- "$2" "$3" 2>/dev/null; then
        ok 1 "$1"
    else
        ok 0 "$1 (missing '$2' in $(basename "$3"))"
        dump "$3"
    fi
}

not_contains() { # DESC NEEDLE FILE
    if grep -qF -- "$2" "$3" 2>/dev/null; then
        ok 0 "$1 (found '$2' in $(basename "$3"))"
        dump "$3"
    else
        ok 1 "$1"
    fi
}

matches() { # DESC REGEX FILE
    if grep -qE -- "$2" "$3" 2>/dev/null; then
        ok 1 "$1"
    else
        ok 0 "$1 (no match for /$2/ in $(basename "$3"))"
        dump "$3" 20
    fi
}

# --- FastCGI client (no external library) ---------------------------------
# Record header: version 1, type, request id 1, content length, padding, reserved.
# The format strings below are the wire format, not text: the \xNN escapes are
# the FastCGI framing bytes, so shellcheck's SC2059 does not apply.
# shellcheck disable=SC2059
fcgi_header() { # TYPE LENGTH
    printf "\\x01\\x$(printf '%02x' "$1")\\x00\\x01\\x$(printf '%02x' $(($2 >> 8)))\\x$(printf '%02x' $(($2 & 255)))\\x00\\x00"
}

# shellcheck disable=SC2059
fcgi_param() { # NAME VALUE  (both must fit the 1-byte length encoding)
    [ "${#1}" -lt 128 ] && [ "${#2}" -lt 128 ] || return 1
    printf "\\x$(printf '%02x' "${#1}")\\x$(printf '%02x' "${#2}")%s%s" "$1" "$2"
}

fcgi_build() { # TARGET NAME FILE QUERY OUTFILE
    local target=$1 name=$2 file=$3 query=${4-} out=$5 params=$B/req.params
    {
        fcgi_param GATEWAY_INTERFACE CGI/1.1 &&
            fcgi_param SERVER_PROTOCOL HTTP/1.1 &&
            fcgi_param REQUEST_METHOD GET &&
            fcgi_param QUERY_STRING "$query" &&
            fcgi_param REQUEST_URI "$name${query:+?$query}" &&
            fcgi_param SCRIPT_NAME "$name" &&
            fcgi_param SCRIPT_FILENAME "$file" &&
            fcgi_param DOCUMENT_ROOT "$B/docroot" &&
            fcgi_param SERVER_SOFTWARE php-fpm-functest &&
            fcgi_param REMOTE_ADDR 127.0.0.1 &&
            fcgi_param CONTENT_LENGTH 0
    } >"$params" || return 1

    {
        # BEGIN_REQUEST (role responder, no keep-alive)
        fcgi_header 1 8
        printf '\x00\x01\x00\x00\x00\x00\x00\x00'
        # PARAMS
        fcgi_header 4 "$(wc -c <"$params")"
        cat "$params"
        fcgi_header 4 0
        # STDIN, already complete for GET
        fcgi_header 5 0
    } >"$out" || return 1
}

fcgi_send() { # TARGET REQ RESP
    local target=$1 req=$2 resp=$3
    case $target in
        /*)
            command -v nc >/dev/null 2>&1 || return 3
            timeout 20 nc -U "$target" <"$req" >"$resp" 2>/dev/null
            ;;
        *:*)
            if command -v nc >/dev/null 2>&1; then
                timeout 20 nc -N "${target%:*}" "${target##*:}" <"$req" >"$resp" 2>/dev/null
            else
                timeout 20 bash -c 'exec 3<>/dev/tcp/"$1"/"$2"; cat "$3" >&3; cat <&3' \
                    _ "${target%:*}" "${target##*:}" "$req" >"$resp"
            fi
            ;;
        *) return 2 ;;
    esac
}

# Split a FastCGI response into STDOUT (headers + body) and STDERR bytes,
# dropping the 8-byte record headers.  Uses od/dd only.
fcgi_extract() { # RAW BODY ERR
    local raw=$1 body=$2 err=$3 total pos=0 t clen pad bytes
    : >"$body"
    : >"$err"
    total=$(wc -c <"$raw")
    while [ $((pos + 8)) -le "$total" ]; do
        read -r -a bytes <<<"$(od -An -tu1 -j "$pos" -N 8 "$raw" 2>/dev/null)"
        [ "${#bytes[@]}" -eq 8 ] || break
        t=${bytes[1]}
        clen=$((bytes[4] * 256 + bytes[5]))
        pad=${bytes[6]}
        if [ "$t" = 6 ] || [ "$t" = 7 ]; then
            dd if="$raw" bs=1 skip=$((pos + 8)) count="$clen" status=none \
                >>"$([ "$t" = 6 ] && echo "$body" || echo "$err")"
        fi
        pos=$((pos + 8 + clen + pad))
    done
}

# Performs one request and fills the global FCGI_BODY / FCGI_ERR files.
fcgi_call() { # TARGET NAME [FILE] [QUERY]
    local target=$1 name=$2 file=${3:-$2} query=${4-} base
    base=$(mktemp "$B/fcgi.XXXXXX") || return 1
    fcgi_build "$target" "$name" "$file" "$query" "$base.req" || return 4
    FCGI_BODY=$base.body
    FCGI_ERR=$base.err
    fcgi_send "$target" "$base.req" "$base.resp"
    fcgi_extract "$base.resp" "$FCGI_BODY" "$FCGI_ERR"
    if [ "${PHP_FPM_DEBUG:-0}" = 1 ]; then
        note "debug: $name via $target -> $(wc -c <"$base.resp") raw bytes"
        od -An -c "$base.resp" | head -n 12 | sed 's/^/# /' >&2
    fi
}

http_status() { # FILE -> CGI status, 200 when the response omits the header
    local line status=""
    [ -s "$1" ] || { echo ""; return; }
    while IFS= read -r line; do
        line=${line%$'\r'}
        case $line in
            Status:*) status=${line#Status: }; status=${status%%[!0-9]*}; break ;;
            "") break ;;
        esac
    done <"$1"
    echo "${status:-200}"
}

body() { # FILE -> response body without the CGI headers
    local line in_headers=1
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        if [ "$in_headers" = 1 ]; then
            [ -z "$line" ] && in_headers=0
            continue
        fi
        printf '%s\n' "$line"
    done <"$1"
}

# --- package and configuration discovery ----------------------------------
FPM_BIN=""
for cand in "${PHP_FPM_BIN:-}" php-fpm php-fpm8 /usr/sbin/php-fpm /usr/sbin/php-fpm8; do
    [ -n "$cand" ] || continue
    if command -v "$cand" >/dev/null 2>&1; then
        FPM_BIN=$(command -v "$cand")
        break
    fi
done

if [ -z "$FPM_BIN" ]; then
    ok 0 "php-fpm binary is installed"
    note "install php8-fpm (or the matching php*-fpm package) and re-run"
    tap_finish
    exit $?
fi
ok 1 "php-fpm binary is installed ($FPM_BIN)"

"$FPM_BIN" -v >"$B/fpm-v.txt" 2>&1
FPM_VERSION=$(sed -n 's/^PHP \([0-9][0-9.a-zA-Z-]*\) (fpm-fcgi).*/\1/p' "$B/fpm-v.txt" | head -n 1)
eq "php-fpm reports the FPM SAPI" "$(sed -n 's/^PHP [0-9.]* (\(fpm-fcgi\)).*/\1/p' "$B/fpm-v.txt" | head -n 1)" "fpm-fcgi"
ok "$([ -n "$FPM_VERSION" ] && echo 1 || echo 0)" "php-fpm reports a PHP version (${FPM_VERSION:-none})"

# Packaged global configuration and pool files.
fpm_conf=""
for cand in /etc/php*/fpm/php-fpm.conf /etc/php-fpm.conf; do
    [ -r "$cand" ] && { fpm_conf=$cand; break; }
done
pool_files=()
if [ -n "$fpm_conf" ]; then
    while IFS= read -r inc; do
        for f in $inc; do
            [ -r "$f" ] && pool_files+=("$f")
        done
    done < <(sed -n 's/^ *include *= *//p' "$fpm_conf")
fi
if [ "${#pool_files[@]}" -eq 0 ]; then
    for cand in /etc/php*/fpm/php-fpm.d/*.conf /etc/php-fpm.d/*.conf; do
        [ -r "$cand" ] && pool_files+=("$cand")
    done
fi

ok "$([ -n "$fpm_conf" ] && echo 1 || echo 0)" "packaged php-fpm.conf is present (${fpm_conf:-not found})"
ok "$([ "${#pool_files[@]}" -gt 0 ] && echo 1 || echo 0)" \
    "packaged pool configuration is present (${#pool_files[@]} file(s))"

if [ -n "$fpm_conf" ] && [ "$(id -u)" -ne 0 ]; then
    note "not root: php-fpm -t on the packaged configuration needs its log paths, skipped"
elif [ -n "$fpm_conf" ]; then
    if "$FPM_BIN" -t >"$B/fpm-t.txt" 2>&1; then
        ok 1 "packaged configuration passes php-fpm -t"
    else
        ok 0 "packaged configuration passes php-fpm -t"
        dump "$B/fpm-t.txt"
    fi
else
    ok 0 "packaged configuration passes php-fpm -t (no php-fpm.conf)"
fi

# Pool defaults: an unprivileged worker user and no public listen address.
pool_user_ok=1
listen_ok=1
listen_value=""
for f in "${pool_files[@]}"; do
    user=$(sed -n 's/^ *user *= *//p' "$f" | tail -n 1)
    [ -n "$user" ] && [ "$user" = root ] && pool_user_ok=0
    value=$(sed -n 's/^ *listen *= *//p' "$f" | tail -n 1)
    [ -z "$value" ] && continue
    listen_value=$value
    case $value in
        /*|127.*|localhost:*) ;;
        *) listen_ok=0 ;;
    esac
done
ok "$pool_user_ok" "packaged pool does not run workers as root"
ok "$listen_ok" "packaged pool listens on a socket or loopback only (${listen_value:-none})"

max_children=$(for f in "${pool_files[@]}"; do sed -n 's/^ *pm.max_children *= *//p' "$f"; done | tail -n 1)
ok "$([ -n "$max_children" ] && [ "$max_children" -gt 0 ] 2>/dev/null && echo 1 || echo 0)" \
    "packaged pool sets pm.max_children (${max_children:-unset})"

unit_found=""
for cand in /usr/lib/systemd/system/php*-fpm.service /usr/lib/systemd/system/php-fpm.service \
    /lib/systemd/system/php*-fpm.service; do
    [ -r "$cand" ] && { unit_found=$cand; break; }
done
if command -v systemctl >/dev/null 2>&1; then
    unit=$(systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null | awk '{print $1}' | head -n 1)
    [ -n "$unit" ] && unit_found="/usr/lib/systemd/system/$unit"
fi
ok "$([ -n "$unit_found" ] && echo 1 || echo 0)" \
    "php-fpm systemd unit is installed (${unit_found##*/})"

if ! command -v nc >/dev/null 2>&1; then
    ok 0 "netcat (nc) is available for FastCGI requests over the unix socket"
    note "install netcat-openbsd (SUSE) and re-run"
    tap_finish
    exit $?
fi
ok 1 "netcat (nc) is available for FastCGI requests over the unix socket"

# --- private FPM instance -------------------------------------------------
mkdir -p "$B/fpm" "$B/docroot"
chmod 755 "$B" "$B/fpm" "$B/docroot"

if [ "$(id -u)" -eq 0 ]; then
    if id wwwrun >/dev/null 2>&1; then
        pool_user=wwwrun
    else
        pool_user=nobody
    fi
    pool_group=$(id -gn "$pool_user" 2>/dev/null || echo "$pool_user")
    creds="user = $pool_user
group = $pool_group"
else
    pool_user=$(id -un)
    pool_group=$(id -gn)
    creds=""
fi

port=${PHP_FPM_TEST_PORT:-0}
if [ "$port" = 0 ]; then
    for p in {19100..19120}; do
        if ! (exec 3<>/dev/tcp/127.0.0.1/"$p") 2>/dev/null; then
            port=$p
            break
        fi
    done
fi

cat >"$B/fpm/php-fpm.conf" <<EOF
[global]
pid = $B/fpm/php-fpm.pid
error_log = $B/fpm/error.log
log_level = notice
daemonize = yes
process_control_timeout = 2s

[www]
$creds
listen = $B/fpm/php-fpm.sock
listen.mode = 0660
listen.backlog = 64
pm = dynamic
pm.max_children = 4
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
pm.max_requests = 200
pm.status_path = /status
ping.path = /ping
ping.response = pong
request_terminate_timeout = 2s
request_slowlog_timeout = 1s
slowlog = $B/fpm/slow.log
catch_workers_output = yes
security.limit_extensions = .php
php_admin_value[error_log] = $B/fpm/php-error.log
php_admin_flag[log_errors] = on
php_admin_value[memory_limit] = 128M

[tcp]
$creds
listen = 127.0.0.1:$port
pm = static
pm.max_children = 2
EOF

cat >"$B/docroot/index.php" <<'EOF'
<?php
header('X-FPM-Test: ' . getmypid());
echo "FPM_TOKEN=", bin2hex(random_bytes(8)), "\n";
echo "FPM_SAPI=", php_sapi_name(), "\n";
echo "FPM_VERSION=", phpversion(), "\n";
EOF
cat >"$B/docroot/slow.php" <<'EOF'
<?php
usleep(1500000);
echo "FPM_SLOW=done\n";
EOF
cat >"$B/docroot/runaway.php" <<'EOF'
<?php
sleep(30);
echo "FPM_RUNAWAY=never\n";
EOF
cat >"$B/docroot/evil.txt" <<'EOF'
<?php echo "FPM_EXTENSION_BYPASS=yes\n";
EOF
chmod 644 "$B/docroot"/*.php "$B/docroot"/evil.txt

if "$FPM_BIN" -y "$B/fpm/php-fpm.conf" -t >"$B/inst-t.txt" 2>&1; then
    ok 1 "generated configuration passes php-fpm -t"
else
    ok 0 "generated configuration passes php-fpm -t"
    dump "$B/inst-t.txt"
fi

"$FPM_BIN" -y "$B/fpm/php-fpm.conf" >>"$B/fpm/start.log" 2>&1 && fpm_started=1
master_pid=""
for _ in {1..25}; do
    if [ -s "$B/fpm/php-fpm.pid" ]; then
        master_pid=$(cat "$B/fpm/php-fpm.pid")
        kill -0 "$master_pid" 2>/dev/null && break
    fi
    sleep 0.2
done
ok "$([ -n "$master_pid" ] && kill -0 "$master_pid" 2>/dev/null && echo 1 || echo 0)" \
    "private FPM master starts (pid ${master_pid:-none})"
if [ -z "$master_pid" ]; then
    dump "$B/fpm/start.log"
    dump "$B/fpm/error.log" 20
    tap_finish
    exit $?
fi

sock=$B/fpm/php-fpm.sock
ok "$([ -S "$sock" ] && echo 1 || echo 0)" "pool creates its unix socket"
eq "unix socket mode" "660" "$(stat -c %a "$sock" 2>/dev/null)"

# --- FastCGI round trips --------------------------------------------------
fcgi_call "$sock" /index.php "$B/docroot/index.php"
eq "FastCGI request over the unix socket returns 200" "200" "$(http_status "$FCGI_BODY")"
body "$FCGI_BODY" >"$B/body.txt"
contains "worker answers with the fpm-fcgi SAPI" "FPM_SAPI=fpm-fcgi" "$B/body.txt"
eq "worker runs the requested PHP script" "16" \
    "$(sed -n 's/^FPM_TOKEN=//p' "$B/body.txt" | tr -d '\n' | wc -c | tr -d ' ')"
eq "worker PHP version matches php-fpm -v" "$FPM_VERSION" \
    "$(sed -n 's/^FPM_VERSION=//p' "$B/body.txt" | head -n 1)"
contains "worker adds the response header set by the script" "X-FPM-Test:" "$FCGI_BODY"

fcgi_call "127.0.0.1:$port" /index.php "$B/docroot/index.php"
eq "FastCGI request over TCP loopback returns 200" "200" "$(http_status "$FCGI_BODY")"
body "$FCGI_BODY" >"$B/body-tcp.txt"
contains "TCP pool executes PHP too" "FPM_SAPI=fpm-fcgi" "$B/body-tcp.txt"

# --- status, ping and process manager -------------------------------------
fcgi_call "$sock" /status "" 
body "$FCGI_BODY" >"$B/status.txt"
matches "status page reports the pool name" '^pool: +www$' "$B/status.txt"
matches "status page reports the dynamic process manager" '^process manager: +dynamic$' "$B/status.txt"
total=$(sed -n 's/^total processes: *//p' "$B/status.txt" | head -n 1)
ok "$([ "${total:-99}" -le 4 ] && echo 1 || echo 0)" \
    "pool never runs more workers than pm.max_children (${total:-?} of 4)"

fcgi_call "$sock" /ping ""
body "$FCGI_BODY" >"$B/ping.txt"
contains "ping.path answers with the configured pong" "pong" "$B/ping.txt"

# A request in flight must show up as an active process.
fcgi_call "$sock" /slow.php "$B/docroot/slow.php" >/dev/null 2>&1 &
slow_pid=$!
active=""
for _ in {1..20}; do
    fcgi_call "$sock" /status ""
    body "$FCGI_BODY" >"$B/status2.txt"
    active=$(sed -n 's/^active processes: *//p' "$B/status2.txt" | head -n 1)
    [ "${active:-0}" -ge 1 ] && break
    sleep 0.1
done
ok "$([ "${active:-0}" -ge 1 ] && echo 1 || echo 0)" \
    "status page shows an active worker during a request (${active:-0})"
wait "$slow_pid"

# --- worker isolation and request limits ----------------------------------
fcgi_call "$sock" /index.php "$B/docroot/evil.txt"
body "$FCGI_BODY" >"$B/evil.txt"
eq "security.limit_extensions refuses a non-PHP script" "403" "$(http_status "$FCGI_BODY")"
contains "non-PHP script is not executed" "Access denied" "$B/evil.txt"
not_contains "refused script did not run its body" "FPM_EXTENSION_BYPASS" "$B/evil.txt"

fcgi_call "$sock" /missing.php "$B/docroot/missing.php"
eq "missing script returns 404" "404" "$(http_status "$FCGI_BODY")"
body "$FCGI_BODY" >"$B/missing.txt"
contains "missing script says File not found" "File not found" "$B/missing.txt"

t0=$(date +%s)
fcgi_call "$sock" /runaway.php "$B/docroot/runaway.php"
t1=$(date +%s)
ok "$([ $((t1 - t0)) -le 6 ] && echo 1 || echo 0)" \
    "request_terminate_timeout cuts the runaway request off ($((t1 - t0))s)"
if grep -qF "execution timed out" "$B/fpm/error.log" 2>/dev/null; then
    ok 1 "error log records the terminated request"
else
    ok 0 "error log records the terminated request"
    dump "$B/fpm/error.log" 12
fi

# Slow request must be logged by the slowlog.
fcgi_call "$sock" /slow.php "$B/docroot/slow.php"
if [ -s "$B/fpm/slow.log" ]; then
    ok 1 "request_slowlog_timeout writes the slowlog"
    contains "slowlog names the slow script" "slow.php" "$B/fpm/slow.log"
else
    ok 0 "request_slowlog_timeout writes the slowlog"
fi

# Saturating pm.max_children must be reported, not silently queued forever.
for _ in {1..8}; do
    fcgi_call "$sock" /slow.php "$B/docroot/slow.php" >/dev/null 2>&1 &
done
wait
fcgi_call "$sock" /status ""
body "$FCGI_BODY" >"$B/status3.txt"
reached=$(sed -n 's/^max children reached: *//p' "$B/status3.txt" | head -n 1)
if [ "${reached:-0}" -gt 0 ] 2>/dev/null; then
    ok 1 "reaching pm.max_children is reported ($reached time(s))"
else
    ok 0 "reaching pm.max_children is reported (counter ${reached:-unset})"
    dump "$B/status3.txt" 6
    dump "$B/fpm/error.log" 20
fi

# --- packaged service -----------------------------------------------------
if [ "$(ps -p 1 -o comm= 2>/dev/null)" = systemd ] && command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active php-fpm >/dev/null 2>&1; then
        svc_state=active
    else
        svc_state=inactive
    fi
    if systemctl start php-fpm >/dev/null 2>&1; then
        [ "$svc_state" = inactive ] && service_started=1
        ok 1 "packaged php-fpm.service starts"
        target=""
        case $listen_value in
            /*) target=$listen_value ;;
            *:*) target=127.0.0.1:${listen_value##*:} ;;
        esac
        if [ -n "$target" ]; then
            for _ in {1..20}; do
                if [ -S "$target" ]; then break; fi
                case $target in
                    *:*)
                        if (exec 3<>"/dev/tcp/${target%:*}/${target##*:}") 2>/dev/null; then
                            break
                        fi
                        ;;
                esac
                sleep 0.2
            done
            fcgi_call "$target" /index.php "$B/docroot/index.php" >/dev/null 2>&1
            body "$FCGI_BODY" >"$B/body-svc.txt"
            contains "packaged service executes PHP through its default pool" "FPM_SAPI=fpm-fcgi" "$B/body-svc.txt"
        else
            ok 0 "packaged service has a usable listen target (${listen_value:-none})"
        fi
    else
        ok 0 "packaged php-fpm.service starts"
        systemctl status php-fpm --no-pager -l 2>&1 | tail -n 10 | sed 's/^/# /' >&2
    fi
fi

# --- shutdown -------------------------------------------------------------
kill -QUIT "$master_pid" 2>/dev/null
stopped=0
for _ in {1..25}; do
    if ! kill -0 "$master_pid" 2>/dev/null; then
        stopped=1
        break
    fi
    sleep 0.2
done
if [ "$stopped" = 1 ]; then
    fpm_started=0
    ok 1 "SIGQUIT stops the master cleanly"
    ok "$([ ! -S "$sock" ] && echo 1 || echo 0)" "socket is removed on shutdown"
else
    ok 0 "SIGQUIT stops the master cleanly"
fi

note "php-fpm $FPM_VERSION tested from $FPM_BIN; logs left in the TAP diagnostics above"
tap_finish
exit $?
