# iterm-restore

Resume terminal AI coding agent sessions across macOS reboots in iTerm2.

iTerm2 restores your windows, tabs, split panes, working directories, and scrollback after a reboot, but it cannot restart the interactive process inside each pane. `iterm-restore` records which agent conversation each pane is running and relaunches that exact session with your flags when iTerm2 starts back up.

## Supported agents

| Agent | Session source | Resume command |
| --- | --- | --- |
| `agy` | Process log via `lsof` (`cli-*.log`), fallback `~/.gemini/antigravity-cli/conversation_summaries.db` | `<base> --resume <id>` |
| `claude` | `~/.claude/projects/<project>/*.jsonl` | `<base> --resume <id>` |
| `codex` | `~/.codex/state_5.sqlite`, fallback `~/.codex/sessions/.../*.jsonl` | `<base> resume <id>` |
| `omp` | `~/.omp/agent/sessions/*/*.jsonl` | `<base> --resume=<id>` |
| `pi` | `~/.pi/agent/sessions/*/*.jsonl` | `<base> --session <id>` |
| `opencode` | `~/.local/share/opencode/opencode.db`, fallback legacy JSON | `<base> --session <id>` |
| `kiro-cli` | `~/.kiro/sessions/*/*/session.json` | `<base> --resume-id <id>` |

`<base>` preserves the flags you launched the agent with (such as `--dangerously-skip-permissions`, `--model opus`, or `--yolo`) while stripping old resume flags and initial prompts.

## How it works

1. **Server generation detection:** `iterm-restore` reads the mtime of iTerm2's daemon socket (`iterm2-daemon-*.socket`). Cmd-Q or an iTerm2 crash leaves the server daemon running, so the token stays the same and panes do not double-launch. A reboot replaces the server socket, so saved records from the previous boot trigger recovery.
2. **Process-bound live watcher:** A zsh `preexec` hook detects interactive agent launches (ignoring non-interactive subcommands, print flags, and pipelines), waits for the child PID, and tracks session updates including `/new`, `/resume`, and `/clear`. When you exit the agent and return to a prompt, `precmd` stops the watcher and removes the pane record.
3. **Multi-pane isolation:** Two panes running the same agent in the same repository never claim the same session ID. For `agy`, `iterm-restore` inspects each PID's open log file directly.
4. **Repeat reboots:** When `_itr_maybe_resume` relaunches an agent at shell startup, it calls `p10k clear-instant-prompt` (for Powerlevel10k instant prompt users, so the agent gets the real terminal), re-records the session under the new server generation, and starts the live watcher again so future reboots also resume.

## Requirements

- macOS with iTerm2 and [iTerm2 Shell Integration](https://iterm2.com/documentation-shell-integration.html)
- `zsh`
- `sqlite3`, `jq`, and `lsof` (macOS includes `lsof` and `sqlite3`; install `jq` with `brew install jq`)

## Install

```bash
git clone https://github.com/yocontra/iterm-restore.git
cd iterm-restore
./install.sh --configure-iterm
```

Options for `./install.sh`:

- `--link`: symlink `~/.config/iterm-restore/lib.zsh` to this checkout instead of copying.
- `--configure-iterm`: write `NSQuitAlwaysKeepsWindows=true` and `OpenNoWindowsAtStartup=false` to `com.googlecode.iterm2`.
- `--no-zshrc`: skip modifying `~/.zshrc`.
- `--uninstall`: remove `~/.config/iterm-restore/lib.zsh` while keeping recorded pane state.

Keep the `iterm-restore` block at the very end of `~/.zshrc`. Resumed agents run inside `_itr_maybe_resume` during shell startup, so any `export`, `PATH`, or function defined below it will not exist inside the resumed session.

### iTerm2 and macOS settings

Verify these settings so iTerm2 restores your layout and working directories after a reboot:

- **macOS System Settings > Desktop & Dock:** turn off **Close windows when quitting an application**, and leave **Reopen windows when logging back in** checked when rebooting.
- **iTerm2 > Settings > General > Startup:** choose **Use System Window Restoration Setting**.
- **iTerm2 > Settings > Profiles > General > Working Directory:** select **Reuse previous session's directory** (`Recycle`).
- **iTerm2 Shell Integration:** install via **iTerm2 > Install Shell Integration** so `~/.iterm2_shell_integration.zsh` is sourced right before `iterm-restore`.

## Commands and environment variables

- `itr-status` — list recorded panes and whether each belongs to the current server or is pending resume.
- `itr-snapshot` — capture already-running iTerm2 agent panes without restarting them.
- `itr-doctor` — check `~/.zshrc` ordering, shell integration, iTerm2 preferences, and dependencies.
- `ITR_DISABLE=1` — disable `iterm-restore` for a shell session.
- `ITR_DEBUG=1` — append debug logs to `~/.config/iterm-restore/log`.

## Development

Run the tests with `zsh tests/test.zsh`. To check spelling before each commit, run
`mise install && hk install --mise` once per clone.

## License

MIT
