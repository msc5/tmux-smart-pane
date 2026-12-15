#!/usr/bin/env bash
# Generates row listings consumed by jump-session.sh and jump-pane.sh
# Each row: <sort_key>|<pane_id>|<display>
#
# Usage:
#   jump-list.sh sessions   — one row per session (default)
#   jump-list.sh panes      — one row per pane, sorted by @last_seen recency
#   jump-list.sh all [1]    — every session; 1 = use cached remote sessions
#
# Used by jump-session.sh to update the open picker as each host answers
# (state is shared through $TMSP_REFRESH_DIR):
#   jump-list.sh refresh      — query every SSH host, updating the cache
#   jump-list.sh next         — wait for more hosts to answer, then list all
#   jump-list.sh load-action  — fzf action to run once a list has loaded
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Shared tmux format for all session-listing paths (local, socket, SSH).
TMSP_SESSION_FMT="#{session_last_attached}|#{session_created}|#{session_name}|#{session_windows}|#{session_attached_list}|#{pane_current_command}|#{pane_id}|#{@last_seen}"

# Reads '|'-delimited session rows from stdin; emits sort_key|id|display rows.
# Args: now  host_label  id_prefix  id_field (pane_id|session_name)
#   id_field="pane_id"       — use $p_id  (local sessions, forwarded socket)
#   id_field="session_name"  — use $s_name (SSH remotes; connect-remote.sh needs session name)
_format_session_rows() {
    local now="$1" host_label="$2" id_prefix="$3" id_field="${4:-pane_id}" color="$5"
    while IFS='|' read -r s_last s_created s_name s_windows s_clients p_cmd p_id p_last_seen; do
        local ref="${p_last_seen:-0}"
        (( ref == 0 )) && ref="${s_last:-0}"
        (( ref == 0 )) && ref="$s_created"
        (( ref < 0 )) && ref=0

        local id
        [[ "$id_field" == "session_name" ]] && id="${id_prefix}${s_name}" || id="${id_prefix}${p_id}"

        local age_secs=$((now - ref))
        (( age_secs < 0 )) && age_secs=0
        local uptime_secs=$((now - s_created))
        (( uptime_secs < 0 )) && uptime_secs=0

        local win_label="$s_windows window"
        (( s_windows != 1 )) && win_label="$s_windows windows"

        printf "%010d|%s|${color}%-20.20s  %-20s  %-11s  %-30s  %-26.26s  %-26.26s  %-30s\e[0m\n" \
            "$ref" "$id" "$s_name" "$host_label" "$win_label" "$p_cmd" \
            "up $(_humanize_seconds "$uptime_secs")" \
            "active $(_humanize_seconds "$age_secs") ago" \
            "${s_clients//,/, }"
    done
}

_jump_list_all() {
    (
        _jump_list_sessions
        _jump_list_remote_sessions $1
        _jump_list_tmuxinator_sessions
    ) |
    sort -r -n -t'|' -k1,1 |
    cut -d'|' -f2-
}

_jump_list_sessions() {
    local now
    now="$(date +%s)"

    tmux list-panes -a -f "#{&&:#{window_active},#{pane_active}}" \
        -F "$TMSP_SESSION_FMT" |
    _format_session_rows "$now" "" "" "pane_id" "" |
    sort -r -n -t'|' -k1,1
}

# Name of the local machine when inside a managed SSH session, else empty.
_local_host() {
    [[ -n "${TMSP_LOCAL_SOCKET:-}" ]] || return 0
    basename "$TMSP_LOCAL_SOCKET" | sed -E 's/-([0-9]+-)?tmux\.sock$//'
}

# SSH hosts to query: everything configured except this machine and, in a
# managed session, the local machine (listed via the forwarded socket instead).
_remote_hosts() {
    local host this_host local_host
    this_host=$(hostname)
    local_host=$(_local_host)
    for host in $(_get_ssh_hosts); do
        if [[ "$host" == "$this_host" || "$host" == "$local_host" ]]; then
            _log debug "skipping $host: this machine or reached via forwarded socket"
            continue
        fi
        echo "$host"
    done
}

_jump_list_remote_sessions() {
    local now
    now="$(date +%s)"

    # Inside a managed SSH session: read the local machine's sessions directly
    # from the forwarded socket (fast, no SSH). Other configured hosts are
    # still listed below.
    if [[ -n "${TMSP_LOCAL_SOCKET:-}" ]]; then
        local local_host
        local_host=$(_local_host)

        # On macOS, tmux -S <forwarded-socket> hangs when stdout is a pipe but
        # exits normally when stdout is a regular file. Capture to a temp file
        # first to avoid the hang.
        local _socket_tmp
        _socket_tmp=$(mktemp)
        tmux -S "$TMSP_LOCAL_SOCKET" list-panes -a \
            -f "#{&&:#{window_active},#{pane_active}}" \
            -F "$TMSP_SESSION_FMT" \
            2>>"$TMSP_ERR" > "$_socket_tmp"
        _log debug "forwarded socket $TMSP_LOCAL_SOCKET ($local_host): exit $?, $(wc -l < "$_socket_tmp" | tr -d ' ') sessions"
        _format_session_rows "$now" "<- $local_host" "local:" "pane_id" "\e[0;32m" < "$_socket_tmp"
        rm -f "$_socket_tmp"
    fi

    # Without the cached flag, query every host first.
    local cached="${1:-0}"
    (( cached )) || _refresh_remote_sessions

    local host label color
    for host in $(_remote_hosts); do
        [[ -s "$REMOTE_SESSIONS_CACHE_DIR/$host.rows" ]] || continue
        if [[ -e "$REMOTE_SESSIONS_CACHE_DIR/$host.down" ]]; then
            label="(down) $host" color="\e[2m"
        elif (( cached )) && [[ ! -e "${TMSP_REFRESH_DIR:-}/done.$host" ]]; then
            # Not heard from yet since the picker opened.
            label="...$host" color="\e[0;33m"
        else
            label="-> $host" color="\e[0;33m"
        fi
        _format_session_rows "$now" "$label" "remote:$host:" "session_name" "$color" \
            < "$REMOTE_SESSIONS_CACHE_DIR/$host.rows"
    done
}

# Query one host and update its cache files: <host>.rows holds its sessions in
# TMSP_SESSION_FMT, and <host>.down exists while the host is unreachable (the
# last known rows are kept, and shown dimmed).
_refresh_host() {
    local host="$1" start=$SECONDS tmp ssh_pid watchdog_pid rc=0
    tmp=$(mktemp "$REMOTE_SESSIONS_CACHE_DIR/.tmp.XXXXXX") || return 0

    ssh "${TMSP_SSH_LOG_OPTS[@]}" \
        -o ConnectTimeout=3 \
        -o BatchMode=yes \
        "$host" \
        "tmux list-panes -a -f '#{&&:#{window_active},#{pane_active}}' \
         -F '$TMSP_SESSION_FMT'" \
        < /dev/null > "$tmp" 2>>"$TMSP_ERR" &
    ssh_pid=$!

    # ConnectTimeout doesn't apply when reusing a ControlMaster connection, so
    # a master whose network has gone away would hang; enforce a hard limit.
    ( sleep "$TMSP_HOST_DEADLINE"; kill "$ssh_pid" ) < /dev/null &> /dev/null &
    watchdog_pid=$!
    wait "$ssh_pid" || rc=$?
    kill "$watchdog_pid" 2>/dev/null || true

    # 255 = ssh itself failed (unreachable, auth), 128+ = killed at the deadline.
    # Anything else came from the remote command; 1 usually = no tmux server.
    if (( rc >= 128 )); then
        rm -f "$tmp"
        : > "$REMOTE_SESSIONS_CACHE_DIR/$host.down"
    else
        mv -f "$tmp" "$REMOTE_SESSIONS_CACHE_DIR/$host.rows"
        rm -f "$REMOTE_SESSIONS_CACHE_DIR/$host.down"
    fi

    if (( rc == 0 )); then
        _log debug "ssh $host: ok ($((SECONDS - start))s)"
    else
        _log info "ssh $host: exit $rc ($((SECONDS - start))s)"
    fi
}

# Query all hosts in parallel. Each host's cache is updated as soon as it
# answers, so a slow or dead host never holds up the others.
_refresh_remote_sessions() {
    local host run_dir="${TMSP_REFRESH_DIR:-}"
    mkdir -p "$REMOTE_SESSIONS_CACHE_DIR"
    # Temp files left by a refresh that was killed outright.
    find "$REMOTE_SESSIONS_CACHE_DIR" -maxdepth 1 -type f -name '.tmp.??????' \
        -mmin +5 -delete 2>>"$TMSP_ERR"

    _log info "refreshing remote sessions"
    for host in $(_remote_hosts); do
        (
            _refresh_host "$host"
            # The picker removes run_dir when it closes.
            [[ -d "$run_dir" ]] && : 2>/dev/null > "$run_dir/done.$host"
        ) &
    done
    wait
    [[ -d "$run_dir" ]] && : 2>/dev/null > "$run_dir/finished"
    return 0
}

_hosts_done()  { find "$TMSP_REFRESH_DIR" -name 'done.*' 2>/dev/null | wc -l | tr -d ' '; }
_hosts_shown() { cat "$TMSP_REFRESH_DIR/shown" 2>/dev/null || echo 0; }

# Block until a host has answered that the picker hasn't shown yet, then list
# everything.
_jump_list_next() {
    local shown count finished
    shown=$(_hosts_shown)
    while [[ -d "${TMSP_REFRESH_DIR:-}" ]]; do
        # Check `finished` before counting so no late host is missed.
        finished=0
        [[ -e "$TMSP_REFRESH_DIR/finished" ]] && finished=1
        count=$(_hosts_done)
        if (( finished || count > shown )); then
            echo "$count" > "$TMSP_REFRESH_DIR/shown"
            break
        fi
        sleep 0.1
    done
    _jump_list_all 1
}

# fzf fires `load` after every reload. Keep waiting while hosts are
# outstanding; print nothing once all of them have been shown.
_load_action() {
    [[ -d "${TMSP_REFRESH_DIR:-}" ]] || return 0
    if [[ -e "$TMSP_REFRESH_DIR/finished" ]] && (( $(_hosts_done) <= $(_hosts_shown) )); then
        return 0
    fi
    echo "reload-sync($PLUGIN_DIR/scripts/jump-list.sh next)"
}

_jump_list_tmuxinator_sessions() {
    local enabled
    enabled=$(tmux show-option -gqv "@smart-pane-tmuxinator" 2>/dev/null)
    [[ "$enabled" != "on" ]] && return 0

    command -v tmuxinator &>/dev/null || return 0

    local open_sessions
    open_sessions=$(tmux list-sessions -F "#S" 2>/dev/null || true)

    tmuxinator list -n 2>/dev/null | tail -n +2 | awk '{print $1}' | \
    while IFS= read -r name; do
        printf '%s\n' "$open_sessions" | grep -qx "$name" && continue
        printf "%010d|tmuxinator:%s|\e[2m%-20.20s  (tmuxinator)\e[0m\n" \
            "0" "$name" "$name"
    done
}

_jump_list_panes() {
    local this_pane_id now
    this_pane_id="$(tmux display-message -p "#{pane_id}")"
    now="$(date +%s)"

    local fg_cmd_file
    fg_cmd_file="$(mktemp)"
    trap 'rm -f "$fg_cmd_file"' EXIT
    _tmux_fg_cmd_lines > "$fg_cmd_file"

    tmux list-panes -a -F "#{session_name}|#{window_index}|#{window_name}|#{pane_index}|#{pane_current_command}|#{pane_tty}|#{pane_id}|#{@last_seen}" |
    while IFS=$'|' read -r s_name w_index w_name p_index p_cmd p_tty p_id last_seen; do

        # Skip active pane
        (( $1 )) && [[ "$p_id" == "$this_pane_id" ]] && continue

        tty_short="${p_tty##*/}"
        p_proc=$(awk -F'\t' -v tty="$tty_short" '$1 == tty { print $2; exit }' "$fg_cmd_file")
        p_proc="${p_proc:-$p_cmd}"

        raw_age=99999999
        age="never"
        if [[ -n "${last_seen:-}" ]]; then
            raw_age=$((now - last_seen))
            (( raw_age < 0 )) && raw_age=0
            age="$(_humanize_seconds "$raw_age") ago"
        fi

        sort_key="${last_seen:-0}"

        printf "%010d|%s|%-15.15s  %-15.15s  %3d:%-3d  %-20s  %.55s\n" \
            "$sort_key" "$p_id" "$s_name" "$w_name" "$w_index" "$p_index" "$age" "$p_proc"
    done |
    sort -r -n -t'|' -k1,1 |
    cut -d'|' -f2-
}


case "${1:-sessions}" in
    "all")                    _jump_list_all "$2" ;;
    "sessions")               _jump_list_sessions ;;
    "remote_sessions")        _jump_list_remote_sessions "$2" ;;
    "refresh")                _refresh_remote_sessions ;;
    "next")                   _jump_list_next ;;
    "load-action")            _load_action ;;
    "tmuxinator_sessions")    _jump_list_tmuxinator_sessions ;;
    "panes")                  _jump_list_panes "$2" ;;
    *)                        _jump_list_sessions ;;
esac
