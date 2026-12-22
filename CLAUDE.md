# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A tmux plugin (bash) that provides fzf-powered pane swapping and a session/pane jump picker with first-class remote session support. No build system, no test suite — changes are tested by reloading tmux.

## Development workflow

Reload the plugin after changes:
```
tmux source ~/.config/tmux/tmux.conf   # or your tmux.conf path
```

Test a script directly (must be run inside a tmux session):
```bash
bash scripts/jump-list.sh sessions
bash scripts/jump-list.sh panes
```

Requirements: tmux 3.2+, fzf, bash 4+ (macOS ships bash 3 — use `/opt/homebrew/bin/bash`).

## Architecture

**Entry point** — `tmux-smart-pane.tmux`  
Sets up the `pane-focus-in` hook (writes `@last_seen` unix timestamp as a pane option), reads config options, and registers all keybindings. Also configures the pass-through lock mode (`M-=` by default) that disables the outer prefix so keystrokes flow to a nested tmux session.

**`scripts/helpers.sh`** — sourced by all other scripts, never executed directly.  
Sets `PLUGIN_DIR` (canonical path to the plugin root) and shared variables (`SMART_PANE_CACHE`, `REMOTE_SESSIONS_CACHE_DIR`). Also applies the `@smart-pane-cache-path` tmux option override at source time.  
Key functions:
- `_humanize_seconds` — formats a duration for display
- `_tmux_fg_cmd_lines` — single `ps` pass to map `tty → foreground command` for all panes
- `_touch_remote_session` — bumps a cached remote session's recency

**Logging** — also set up in `helpers.sh`. The level comes from `@smart-pane-log-level` (`off|error|info|debug|trace`). It is read once per process tree and exported as `TMSP_LOG_LEVEL`, so child scripts and fzf previews skip the tmux lookup. Use `_log <level> <msg>` to write to `SMART_PANE_LOG` (`debug.log` under the base path). For diagnostics that matter, redirect stderr to `2>>"$TMSP_ERR"` instead of `2>/dev/null`; `TMSP_ERR` is `/dev/null` unless the level is debug or higher. Pass `"${TMSP_SSH_LOG_OPTS[@]}"` to `ssh` (adds `-E`, and `-v` at trace). At debug the scripts set an ERR trap with errtrace. Because of that, don't write bare `(( expr ))` statements that can evaluate to 0; use `x=$(( ... ))` or a condition instead. At trace, `set -x` writes to the log through `BASH_XTRACEFD`.

**`scripts/debug-report.sh`** — collects versions, options, keybindings, SSH config and a probe of each host, cache state, and the tail of the log. It runs from `prefix + :smart-pane-report` (a `command-alias` registered in `tmux-smart-pane.tmux`) or directly from a shell.

**`scripts/connect-remote.sh`** — runs outside tmux (in the bare terminal after `detach-client -E`).  
Args: `host sess saved-session`. Establishes an SSH session to the remote, sets `TMSP_MANAGED=1` in the remote tmux environment (so that `prefix + s` on the remote detaches rather than opening fzf), waits for the SSH session to exit, updates the remote-session recency cache, then re-attaches by exec-ing `jump-session.sh --standalone`.

**`TMSP_MANAGED` signal** — `connect-remote.sh` sets `TMSP_MANAGED=1` via `tmux set-environment -g` before `new-session`. `jump-session.sh` on the remote checks for this variable and, when set, simply detaches the client and exits — returning the terminal to `connect-remote.sh` on the local machine so it can re-open the picker.

**Ping** — `connect-remote.sh` runs `ping-remote.sh` in the background for the life of the SSH session. It times echoes over a second channel on the ControlMaster and sets the remote's global `@smart-pane-ping` option (ms; unset when unavailable). The remote script stops the loop with `pkill` when tmux exits. This is required: an open channel keeps a ControlMaster without `ControlPersist` from exiting, which would hang the detach.

**ControlMaster** — the plugin relies on the user's `~/.ssh/config` for ControlMaster/ControlPath/ControlPersist. No socket paths are hardcoded. When configured, remote session queries in `jump-list.sh` and preview fetches in `preview.sh` reuse the existing SSH channel and are near-instant.

**Last location** — the local server's global `@smart-pane-last-location` option holds the previous location as `local:<session>` or `remote:<host>:<session>`. A `client-session-changed[47]` hook updates it on every local switch; `jump-session.sh` and `jump-last.sh` set it to the local session before leaving for a remote, and `connect-remote.sh` sets it to the remote session once SSH exits. On a managed remote, `jump-last.sh` sets `TMSP_PENDING_LAST` through the forwarded socket and detaches, and `connect-remote.sh` routes to the stored location.

**Recency tracking for remote sessions** — `connect-remote.sh` updates the session's `@last_seen` field in the host's cache file (via `_touch_remote_session`) after each connection, so recently visited remote sessions sort to the top of the picker on next open.

**Remote session cache and refresh** — `REMOTE_SESSIONS_CACHE_DIR` holds `<host>.rows` (raw rows in `TMSP_SESSION_FMT`, formatted at display time) and `<host>.down` (present while the host is unreachable; its rows are kept and shown dimmed). `jump-session.sh` starts `jump-list.sh refresh` in the background once per open, which queries hosts in parallel and updates each host's files as it answers. Progress is shared through the temp dir `$TMSP_REFRESH_DIR` (`done.<host>`, `finished`, `shown`). fzf's `load` event runs `jump-list.sh load-action`, which returns `reload-sync(jump-list.sh next)` while hosts are outstanding; `next` blocks until another host answers. `load` fires after every reload, so never bind it to an unconditional reload: that loops. The refresh deliberately outlives the picker so dead hosts still get marked. `TMSP_HOST_DEADLINE` (10s) is a hard per-host limit, because `ConnectTimeout` doesn't apply to an existing ControlMaster.

**Cache** — a bash `declare -A CACHE` file at `~/.local/share/tmux-smart-pane/cache.sh` (overridable via `@smart-pane-cache-path`). Currently only stores `CACHE[swap-pane]="src:target"` for undo.

**Data flow through fzf pickers**  
`jump-list.sh` emits rows in the internal format `<sort_key>|<id>|<display>`, sorts on `k1`, then strips the sort key with `cut -d'|' -f2-` before handing rows to fzf. fzf is configured with `--delimiter='|' --with-nth=2..` so only the display column is visible. The selected line is split on `|` to recover the `pane_id`.

Remote session IDs use the prefix `remote:<host>:<session>` throughout the pipeline; `jump-session.sh`, `preview.sh`, and `connect-remote.sh` all check for this prefix to route differently.

**Script responsibilities**

| Script | Role |
|---|---|
| `jump-list.sh sessions` | Local sessions + remote sessions via parallel SSH |
| `jump-list.sh panes` | All panes except current, sorted by `@last_seen` recency |
| `jump-session.sh` | Full-screen fzf popup for sessions; handles both normal (popup) and `--standalone` (bare terminal) modes; routes remote selections to `connect-remote.sh` |
| `jump-pane.sh` | Full-screen fzf popup for panes; `Enter` jumps, `Tab` swaps via `swap-pane.sh` |
| `jump-last.sh` | `prefix + L`: toggles to the previous location; on a managed remote, signals `connect-remote.sh` instead |
| `swap-pane.sh` | Swaps two panes and records the pair in the undo cache |
| `undo-swap-pane.sh` | Reads cache, reverses the stored swap pair via `swap-pane.sh` |
| `connect-remote.sh` | Runs outside tmux; manages SSH lifecycle and local re-attach |
| `ping-remote.sh` | Background RTT probe; publishes `@smart-pane-ping` on the remote |
| `preview.sh` | `tmux capture-pane` for local panes; SSH capture for remote sessions |
