# tmux-smart-pane

<img width="1540" height="495" alt="tmux-smart-pane-header-image" src="https://github.com/user-attachments/assets/47958ea6-ebc5-4eed-8650-d79aa0d57560" />
fzf-powered pane navigation and **remote session management** for tmux. Jump to any local or remote session, swap panes by recency, and connect to SSH hosts without ever leaving your terminal workflow.

## Demo

https://github.com/user-attachments/assets/f081fe81-fc5a-4413-a451-847d163bf65a

## Why use this plugin?

Managing remote tmux sessions normally means nesting tmux inside tmux — with all the keybinding conflicts and visual overhead that implies. tmux-smart-pane makes remote sessions first-class citizens: the same fzf picker you use to navigate between local sessions now also lists every tmux session on every configured SSH host. Pick one, and you're there; press `prefix + s` again and you're back home (or wherever else you want to go).

## Features

- **Session jump** (`prefix + s`) — fzf picker showing local and remote sessions sorted by recency; remote sessions appear alongside local ones and connect via SSH automatically
- **Pane jump / swap** (`prefix + p`) — fzf picker showing all panes sorted by `@last_seen`; press `Enter` to jump, `Tab` to swap the current pane with the selection
- **Last session** (`prefix + L`) — toggles back to the previous session, like `switch-client -l`, but also across remote sessions: from a remote it returns to where you came from, and from a local session it reconnects to the remote you just left
- **Undo swap** (`prefix + P`) — reverses the last pane swap (acts as a toggle)
- **Tmuxinator integration** _(opt-in - see [configuration](#configuration))_ — configured [tmuxinator](https://github.com/tmuxinator/tmuxinator) configs (`tmuxinator list`) appear at the bottom of the session picker; selecting one starts the session and jumps to it

## Requirements

- tmux 3.2+
- fzf
- bash 4+

## Installation

**Note:** ❗ You should install this plugin on both the local machine you are using to hop to remote tmux sessions as well as those remote sessions themselves. When you connect, the plugin sets `TMSP_MANAGED=1` in the remote tmux environment so that `prefix + s` on the remote detaches you cleanly back to the local picker instead of opening a separate remote picker. It also forwards your local tmux socket to the remote over SSH, so from inside a managed session you can jump back to local sessions — or to other remotes — without manually chaining SSH commands.

### With TPM

```
set -g @plugin 'msc5/tmux-smart-pane'
```

Run `<prefix> I` to install.

### Manual

```bash
git clone https://github.com/msc5/tmux-smart-pane ~/.config/tmux/plugins/tmux-smart-pane
```

Add to `tmux.conf` **before** the TPM `run` line:

```
run "~/.config/tmux/plugins/tmux-smart-pane/tmux-smart-pane.tmux"
```

Reload: `tmux source ~/.config/tmux/tmux.conf`

## Configuration

Set options in `tmux.conf` **before** the `run` line:

### `@smart-pane-jump-session-key` 
(default: `s`) Open session / remote-session picker

### `@smart-pane-jump-pane-key` 
(default: `p`) Open pane jump / swap picker

### `@smart-pane-jump-last-key` 
(default: `L`) Jump to the previous session, local or remote (replaces tmux's own `prefix + L`)

### `@smart-pane-undo-swap-key` 
(default: `P`) Undo last pane swap

### `@smart-pane-cache-path` 
(default: `~/.local/share/tmux-smart-pane/swap-cache.sh`) Swap-history cache file

### `@smart-pane-ssh-hosts`
_(auto)_ Space-separated list of SSH hosts to query for remote sessions; if unset, hosts are read from `~/.ssh/config`

### `@smart-pane-tmuxinator` 
(default: `off`) Set to `on` to enable tmuxinator integration (see [tmuxinator integration](#tmuxinator-integration))

### `@smart-pane-ping-interval`
(default: `2`) Seconds between ping measurements while connected to a remote session; `off` disables them (see [ping](#ping))

### `@smart-pane-log-level`
(default: `off`) One of `off`, `error`, `info`, `debug`, `trace`. Logs to `~/.local/share/tmux-smart-pane/debug.log` (see [troubleshooting](#troubleshooting))

Example:

```
set -g @smart-pane-jump-session-key "w"
run "~/.config/tmux/plugins/tmux-smart-pane/tmux-smart-pane.tmux"
```

## Keybindings

### Session picker (`prefix + s`)

| Key | Action |
|---|---|
| `Enter` | Switch to session / connect to remote session / start tmuxinator session |
| `Ctrl-X` | Kill the selected local session |
| `Esc` / `Ctrl-C` | Cancel |

### Pane picker (`prefix + p`)

| Key | Action |
|---|---|
| `Enter` | Jump to pane |
| `Tab` | Swap current pane with selection and record to undo cache |
| `Esc` / `Ctrl-C` | Cancel |

## Tmuxinator integration

When `@smart-pane-tmuxinator on` is set, tmuxinator project configs are listed at the bottom of the session picker alongside live local and remote sessions.

```
set -g @smart-pane-tmuxinator on
run "~/.config/tmux/plugins/tmux-smart-pane/tmux-smart-pane.tmux"
```

**How it works:**

- All tmuxinator configs (`tmuxinator list`) are shown as additional entries, displayed dimmed to distinguish them from running sessions.
- Any config that already has a matching live tmux session is hidden — once a session is started it appears normally in the list like any other local session.
- Selecting a tmuxinator entry runs `tmuxinator start <name>` and then switches to the new session.
- The preview pane shows the tmuxinator YAML config for the selected entry (syntax-highlighted if [`bat`](https://github.com/sharkdp/bat) is installed).

**Requirements:** `tmuxinator` must be on `PATH`. Configs are read from `~/.config/tmuxinator/` or `~/.tmuxinator/`.

## SSH Setup

These are suggested settings for target hosts in order to improve connection speed and cold-startup time. The most important is to configure SSH ControlMaster so that picker queries and session connections reuse an existing authenticated channel rather than opening a new one each time. These settings should be added to `~/.ssh/config`:

```
Host *
    ControlMaster auto
    ControlPath ~/.ssh/ssh-%r@%h:%p
    ControlPersist 60m
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

**Explanation of SSH config options:**

- `ControlMaster auto` + `ControlPath` — multiplexes subsequent connections over an existing socket; connecting to a remote session is near-instant after the first open
- `ControlPersist 60m` — keeps the socket alive for 60 minutes after the last session ends, so re-connecting stays fast
- `ServerAliveInterval` / `ServerAliveCountMax` — sends keepalives and drops the connection after 90 seconds of silence, preventing stale sockets from blocking future connects

**Remote sshd (`/etc/ssh/sshd_config`):**

```
AllowStreamLocalForwarding yes
StreamLocalBindUnlink yes
```

`AllowStreamLocalForwarding yes` is the default on most distros. `StreamLocalBindUnlink yes` lets SSH automatically remove a stale reverse-socket file on reconnect, avoiding `Address already in use` errors if a previous session exited uncleanly.

## Remote sessions in the picker

Remote sessions are discovered by querying `tmux list-panes` over SSH for every `Host` entry in `~/.ssh/config` (excluding wildcards and `github`). Results are fetched in parallel and cached per host (`~/.local/share/tmux-smart-pane/remote-sessions/`). The picker opens immediately using the cached results, then updates as each host answers, so one slow host never delays the others. Hosts are queried once each time the picker opens; rows labelled `...host` are cached and still being checked.

Sessions are sorted alongside local sessions by recency — the last time you visited a remote session is tracked locally, and each visit updates the sort timestamp so recently used sessions rise to the top.

If a host is unreachable, its last known sessions stay in the list, dimmed and labelled `(down) host`. It is checked again each time the picker opens and returns to normal once it answers. A host counts as unreachable after a 3-second connect timeout, or 10 seconds in total (which covers stale ControlMaster connections). Queries use `BatchMode yes`, so hosts that need a password prompt also show as down.

**When connected via tmux-smart-pane**, the plugin forwards your local tmux socket to the remote over SSH. This means:
- Your local machine's sessions appear in the picker on the remote (highlighted in green with `<- hostname`), so you can jump back without disconnecting.
- Selecting a different remote session from inside a managed connection signals the local machine to initiate the new SSH hop — you never manually chain SSH commands.

## Ping

While you are connected to a remote session, the plugin measures the round-trip time from your local machine and publishes it on the remote as the tmux option `@smart-pane-ping`, in whole milliseconds. Add it to the status line in the **remote's** `tmux.conf`:

```
set -g status-right "#{?@smart-pane-ping,#{p-6:@smart-pane-ping}ms ,}#{host}"
```

The option is unset when no measurement is available, so the `#{?...}` conditional hides the segment. `p-6` pads the number to a fixed width so the rest of the status line doesn't shift as it changes.

It times a one-line echo over your existing SSH connection, so it reflects the lag you feel, including jump hosts and heavy output. This needs [ControlMaster](#ssh-setup) and bash 5+ on the local machine, and `pkill` on the remote; otherwise the option stays unset. If the connection stalls, the last value remains until it recovers or closes. The option is global to the remote tmux server, so two machines connected to the same server overwrite each other's value.

## Troubleshooting

The pickers run in popups and detached terminals that close as soon as they finish, so errors are hard to see. Turn on logging to record what happened:

```
tmux set -g @smart-pane-log-level debug
```

This takes effect the next time you open a picker, with no reload needed. Put it in `tmux.conf` to make it permanent. Then reproduce the problem and read `~/.local/share/tmux-smart-pane/debug.log`.

| Level | Logs |
|---|---|
| `error` | Failed SSH connections and failed hand-offs between machines |
| `info` | Selections, connections, swaps, and unreachable hosts |
| `debug` | Plus SSH errors (via `ssh -E`), stderr from tmux/ssh, and any command that fails unexpectedly |
| `trace` | Plus a bash `xtrace` of every command (`file:line function`) and verbose SSH (`ssh -v`). Very noisy |

For remote sessions, set the level on the remote host too. Each machine writes its own log.

The log is trimmed to its most recent 5000 lines when it grows past 1 MB (checked when the plugin loads).

### Reporting an issue

Generate a debug report from inside tmux:

```
prefix + :smart-pane-report
```

Or run it from a shell:

```bash
~/.tmux/plugins/tmux-smart-pane/scripts/debug-report.sh   # adjust to your plugin install path
```

The report collects versions (tmux, fzf, bash, ssh, OS), plugin options and keybindings, SSH settings for each host along with a quick connection check, cache state, and the last 200 lines of the log. It is saved to `~/.local/share/tmux-smart-pane/debug-report.txt` and copied to the tmux buffer `smart-pane-report`. If `set-clipboard` is on, it is also copied to your system clipboard.

Flags: `--no-remote` skips the SSH connection checks, and `--lines N` changes how many log lines are included.

The report contains hostnames, usernames, and session names, so review it before posting.

