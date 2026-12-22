#!/usr/bin/env bash
# Measures round-trip time to a connected remote and publishes it there as the
# global tmux option @smart-pane-ping (whole milliseconds; unset if unavailable).
# Started in the background by connect-remote.sh, which kills it when SSH exits.
# Args: host token   (token: unique string the remote uses to find our loop)
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

host="$1"
token="$2"
parent=$PPID
reply_timeout=10

interval=$(tmux show-option -gqv "@smart-pane-ping-interval" 2>/dev/null)
interval="${interval:-5}"
if [[ ! "$interval" =~ ^[1-9][0-9]*$ ]]; then
    _log debug "ping disabled (@smart-pane-ping-interval=$interval)"
    exit 0
fi
if [[ -z "${EPOCHREALTIME:-}" ]]; then
    _log info "ping unavailable: needs bash 5+ (running $BASH_VERSION)"
    exit 0
fi

# Only ever ride on the main connection: without a ControlMaster, probing would
# mean a second login. Allow time for a passphrase or 2FA prompt.
connected=0
for (( i = 0; i < 60; i++ )); do
    kill -0 "$parent" 2>/dev/null || exit 0
    if ssh -O check "$host" 2>/dev/null; then connected=1; break; fi
    sleep 1
done
if (( ! connected )); then
    _log info "ping unavailable: no ControlMaster connection to $host"
    exit 0
fi

# Remote half: "p N" echoes N (nothing is forked, so only the network is timed),
# "s MS" publishes. EOF means the connection went away, so clear the value.
# It exits without pkill because connect-remote.sh needs that to stop it: an open
# channel would keep a ControlMaster without ControlPersist from exiting.
# shellcheck disable=SC2016
remote_loop='
command -v pkill >/dev/null 2>&1 || exit 0
while read -r op v; do
    case $op in
        p) echo "$v" ;;
        s) tmux set-option -g @smart-pane-ping "$v" >/dev/null 2>&1 ;;
    esac
done
tmux set-option -gu @smart-pane-ping >/dev/null 2>&1
'
coproc PROBE {
    exec ssh "${TMSP_SSH_LOG_OPTS[@]}" -T -o BatchMode=yes -o ControlMaster=no \
        "$host" "sh -c '$remote_loop' tmsp-ping $(printf %q "$token")" 2>>"$TMSP_ERR"
}
probe_pid=$PROBE_PID
trap 'kill "$probe_pid" 2>/dev/null || true' EXIT
trap 'exit 0' TERM HUP INT
trap '' PIPE
# Bash unsets PROBE when the coproc exits, so keep our own descriptors.
{ exec {from_remote}<&"${PROBE[0]}" {to_remote}>&"${PROBE[1]}"; } 2>/dev/null || exit 0

# Wait up to $2 seconds for reply $1, discarding late replies to earlier pings.
# Returns 0 on a match, 1 on timeout, 2 if the channel closed.
_await() {
    local reply rc
    while true; do
        rc=0
        read -r -t "$2" reply <&"$from_remote" || rc=$?
        (( rc > 128 )) && return 1
        (( rc != 0 )) && return 2
        [[ "$reply" == "$1" ]] && return 0
    done
}

_log debug "measuring ping to $host every ${interval}s"
seq=0
while kill -0 "$parent" 2>/dev/null; do
    seq=$((seq + 1))
    # Strip the decimal separator (locale-dependent) to get microseconds.
    start=${EPOCHREALTIME//[^0-9]/}
    echo "p $seq" 2>/dev/null >&"$to_remote" || break
    rc=0
    _await "$seq" "$reply_timeout" || rc=$?
    if (( rc == 0 )); then
        ms=$(( (${EPOCHREALTIME//[^0-9]/} - start + 500) / 1000 ))
        # tmux treats "0" as false, which would hide a sub-millisecond ping.
        if (( ms < 1 )); then ms=1; fi
        echo "s $ms" 2>/dev/null >&"$to_remote" || break
    elif (( rc == 2 )); then
        break
    else
        _log debug "ping to $host timed out after ${reply_timeout}s"
    fi
    # Pause on the channel instead of sleeping, so we notice at once if it closes.
    rc=0
    _await none "$interval" || rc=$?
    if (( rc == 2 )); then break; fi
done
_log debug "ping channel to $host closed"
