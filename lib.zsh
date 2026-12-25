# ============================================================================
# iterm-restore — resume agent conversations after a reboot
# ============================================================================
#
# iTerm2's built-in session restoration rebuilds your windows, tabs, splits,
# working directories and scrollback after a reboot. What it cannot do is
# restart the agent CLI running in each pane.
#
# Supported: agy, claude, codex, omp, pi, opencode, kiro-cli
#
# Escape hatches & helpers:
#   ITR_DISABLE=1     skip everything, behave like a normal shell
#   ITR_DEBUG=1       write diagnostics to ~/.config/iterm-restore/log
#   itr-status        show recorded pane sessions
#   itr-snapshot      capture currently running iTerm2 agent panes
#   itr-doctor        verify .zshrc order, iTerm2 settings, and dependencies
# ============================================================================

# .zshrc always calls this. Outside iTerm2 the returns below skip the real one.
_itr_maybe_resume() { : }

[[ -o interactive ]] || return 0
[[ -z ${ITR_DISABLE-} ]] || return 0
# Only in iTerm2 panes that belong to the session-restoration machinery.
[[ -n ${ITERM_SESSION_ID-} ]] || return 0

zmodload zsh/stat     2>/dev/null
zmodload zsh/datetime 2>/dev/null
zmodload zsh/system   2>/dev/null

typeset -g  ITR_ROOT="${ITR_ROOT:-${XDG_CONFIG_HOME:-$HOME/.config}/iterm-restore}"
typeset -g  ITR_PANES="${ITR_PANES:-$ITR_ROOT/panes}"
typeset -gA ITR_REC

[[ -d $ITR_PANES ]] || command mkdir -p -- "$ITR_PANES" 2>/dev/null

# ---------------------------------------------------------------------------
# logging
# ---------------------------------------------------------------------------

_itr_log() {
  [[ -n ${ITR_DEBUG-} ]] || return 0
  print -r -- "[${EPOCHSECONDS:-0}] $*" >>"$ITR_ROOT/log" 2>/dev/null
}

# ---------------------------------------------------------------------------
# identity & server generation
# ---------------------------------------------------------------------------

# This pane's iTerm session GUID ("w0t3p0:GUID" -> "GUID").
_itr_guid() {
  print -r -- "${ITERM_SESSION_ID##*:}"
}

# Token identifying the current iTerm server generation (newest daemon socket
# mtime). Survives Cmd-Q/crashes where iTermServer stays alive, changes on reboot.
_itr_server_token() {
  local -a socks st
  socks=("$HOME/Library/Application Support/iTerm2"/iterm2-daemon-*.socket(Nom))
  if (( ${#socks} )) && zstat -A st +mtime -- "${socks[1]}" 2>/dev/null; then
    print -r -- "${st[1]:-0}"
  else
    print -r -- 0
  fi
}

_itr_mtime_ok() {
  local file_p=$1 min_ts=${2:-0}
  (( min_ts > 0 )) || return 0
  local -a st
  zstat -A st +mtime -- "$file_p" 2>/dev/null || return 1
  (( ${st[1]:-0} >= min_ts ))
}

# ---------------------------------------------------------------------------
# records
# ---------------------------------------------------------------------------

_itr_load_rec() {
  local line
  ITR_REC=()
  [[ -r $1 ]] || return 1
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    ITR_REC[${line%%=*}]=${line#*=}
  done <"$1"
}

# _itr_write_record <agent> <sid> <cwd> <base> [pid] [guid] [tty] [server]
_itr_write_record() {
  # NB: never name a local "path" in zsh — it is tied to $PATH.
  local agent=$1 sid=$2 cwd=$3 base=$4
  local pid_val=${5-}
  local guid=${6:-$(_itr_guid)}
  local tty_val=${7:-${TTY-}}
  local srv=${8:-$(_itr_server_token)}
  local dest="$ITR_PANES/$guid" tmp
  tmp="$ITR_PANES/.tmp.$guid.${sysparams[pid]:-$$}"
  {
    print -r -- "guid=$guid"
    print -r -- "tty=$tty_val"
    print -r -- "server=$srv"
    print -r -- "pid=$pid_val"
    print -r -- "cwd=$cwd"
    print -r -- "agent=$agent"
    print -r -- "sid=$sid"
    print -r -- "base=$base"
    print -r -- "ts=${EPOCHSECONDS:-0}"
  } >|"$tmp" 2>/dev/null && command mv -f -- "$tmp" "$dest" 2>/dev/null
}

_itr_prune() {
  local -a old stale
  old=("$ITR_PANES"/*(N.mh+168))
  if (( ${#old} )); then command rm -f -- "${old[@]}" 2>/dev/null; fi
  stale=("$ITR_PANES"/*.used(N.mm+5) "$ITR_PANES"/.claiming.*(N.mm+5) "$ITR_PANES"/.tmp.*(N.mm+5))
  if (( ${#stale} )); then command rm -f -- "${stale[@]}" 2>/dev/null; fi
  return 0
}

# Returns 0 if another live pane on the same server generation already claims
# this (agent, sid) pair. Prevents two panes in one repo from sharing a SID.
_itr_sid_claimed() {
  local agent=$1 sid=$2 own_guid=$3 srv=$4 f line key val r_srv r_agent r_sid
  [[ -n $sid ]] || return 1
  for f in "$ITR_PANES"/*(N.); do
    [[ ${f:t} == "$own_guid" || ${f:t} == *.used || ${f:t} == .* ]] && continue
    r_srv="" r_agent="" r_sid=""
    while IFS= read -r line; do
      key=${line%%=*}
      val=${line#*=}
      case $key in
        server) r_srv=$val ;;
        agent)  r_agent=$val ;;
        sid)    r_sid=$val ;;
      esac
    done <"$f" 2>/dev/null
    [[ $r_srv == "$srv" && $r_agent == "$agent" && $r_sid == "$sid" ]] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# session discovery per agent
# ---------------------------------------------------------------------------

_itr_cwd_of() {
  local line
  line=$(LC_ALL=C command grep -a -m1 -o '"cwd":"[^"]*"' -- "$1" 2>/dev/null) || return 1
  [[ -n $line ]] || return 1
  line=${line#*:}
  print -r -- "${line//\"/}"
}

_itr_agy_log_of() {
  local child_pid=${1:-0}
  (( child_pid > 0 )) || return 1
  command lsof -Fn -p "$child_pid" 2>/dev/null | \
    LC_ALL=C command sed -n 's|^n\(.*/\.gemini/antigravity-cli/log/cli-[^/]*\.log\)$|\1|p' | \
    command head -n 1
}

_itr_find_agy() {
  local cwd=$1 child_pid=${2:-0} min_ts=${3:-0} own_guid=$4 srv=$5 logf=${6-} line sid q_cwd db ts_clause=""
  if [[ -z $logf ]] && (( child_pid > 0 )); then
    logf=$(_itr_agy_log_of "$child_pid")
  fi
  if [[ -n $logf && -r $logf ]]; then
    line=$(LC_ALL=C command grep -aEo '(Streaming|Created) conversation [0-9a-f-]{36}' -- "$logf" 2>/dev/null | command tail -n 1)
    sid=${line##* }
    if [[ -n $sid ]] && ! _itr_sid_claimed agy "$sid" "$own_guid" "$srv"; then
      print -r -- "$sid"
      return 0
    fi
  fi

  db="$HOME/.gemini/antigravity-cli/conversation_summaries.db"
  if [[ -r $db ]] && (( $+commands[sqlite3] )); then
    q_cwd=${cwd//\'/\'\'}
    (( min_ts > 0 )) && ts_clause="AND CAST(strftime('%s', last_modified_time) AS INTEGER) >= $min_ts "
    for sid in ${(f)"$(command sqlite3 -cmd '.timeout 2000' "file:$db?mode=ro" \
      "SELECT conversation_id FROM conversation_summaries WHERE parent_conversation_id = '' AND instr(workspace_uris, '\"file://$q_cwd\"') > 0 ${ts_clause}ORDER BY last_modified_time DESC LIMIT 10;" 2>/dev/null)"}; do
      [[ -n $sid ]] || continue
      _itr_sid_claimed agy "$sid" "$own_guid" "$srv" && continue
      print -r -- "$sid"
      return 0
    done
  fi
  return 1
}

_itr_find_claude() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f sid enc
  enc=${cwd//[\/.]/-}
  local -a files=("$HOME/.claude/projects/$enc"/*.jsonl(Nom))
  for f in "${files[@]:0:15}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    [[ $(_itr_cwd_of "$f") == "$cwd" ]] || continue
    sid=${${f:t}%.jsonl}
    _itr_sid_claimed claude "$sid" "$own_guid" "$srv" && continue
    print -r -- "$sid"
    return 0
  done

  files=("$HOME/.claude/projects"/*/*.jsonl(Nom))
  for f in "${files[@]:0:15}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    [[ $(_itr_cwd_of "$f") == "$cwd" ]] || continue
    sid=${${f:t}%.jsonl}
    _itr_sid_claimed claude "$sid" "$own_guid" "$srv" && continue
    print -r -- "$sid"
    return 0
  done
  return 1
}

_itr_find_codex() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f stem sid q_cwd db
  db="$HOME/.codex/state_5.sqlite"
  if [[ -r $db ]] && (( $+commands[sqlite3] )); then
    q_cwd=${cwd//\'/\'\'}
    for sid in ${(f)"$(command sqlite3 -cmd '.timeout 2000' "file:$db?mode=ro" \
      "SELECT id FROM threads WHERE cwd = '$q_cwd' AND source = 'cli' AND archived = 0 AND updated_at >= $min_ts ORDER BY updated_at DESC LIMIT 10;" 2>/dev/null)"}; do
      [[ -n $sid ]] || continue
      _itr_sid_claimed codex "$sid" "$own_guid" "$srv" && continue
      print -r -- "$sid"
      return 0
    done
  fi

  local -a files=("$HOME/.codex/sessions"/*/*/*/*.jsonl(Nom))
  for f in "${files[@]:0:15}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    LC_ALL=C command grep -a -q -m1 '"parent_thread_id":"' -- "$f" 2>/dev/null && continue
    [[ $(_itr_cwd_of "$f") == "$cwd" ]] || continue
    stem=${${f:t}%.jsonl}
    sid=${stem[-36,-1]}
    _itr_sid_claimed codex "$sid" "$own_guid" "$srv" && continue
    print -r -- "$sid"
    return 0
  done
  return 1
}

_itr_find_omp() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f stem sid
  local -a files=("$HOME/.omp/agent/sessions"/*/*.jsonl(Nom))
  for f in "${files[@]:0:15}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    [[ $(_itr_cwd_of "$f") == "$cwd" ]] || continue
    stem=${${f:t}%.jsonl}
    sid=${stem##*_}
    _itr_sid_claimed omp "$sid" "$own_guid" "$srv" && continue
    print -r -- "$sid"
    return 0
  done
  return 1
}

_itr_find_pi() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f stem sid
  local -a files=("$HOME/.pi/agent/sessions"/*/*.jsonl(Nom))
  for f in "${files[@]:0:15}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    [[ $(_itr_cwd_of "$f") == "$cwd" ]] || continue
    stem=${${f:t}%.jsonl}
    sid=${stem##*_}
    _itr_sid_claimed pi "$sid" "$own_guid" "$srv" && continue
    print -r -- "$sid"
    return 0
  done
  return 1
}

_itr_find_opencode() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f id q_cwd db min_ms
  db="$HOME/.local/share/opencode/opencode.db"
  if [[ -r $db ]] && (( $+commands[sqlite3] )); then
    q_cwd=${cwd//\'/\'\'}
    min_ms=$(( min_ts * 1000 ))
    for id in ${(f)"$(command sqlite3 -cmd '.timeout 2000' "file:$db?mode=ro" \
      "SELECT id FROM session WHERE directory = '$q_cwd' AND parent_id IS NULL AND time_updated >= $min_ms ORDER BY time_updated DESC LIMIT 10;" 2>/dev/null)"}; do
      [[ -n $id ]] || continue
      _itr_sid_claimed opencode "$id" "$own_guid" "$srv" && continue
      print -r -- "$id"
      return 0
    done
  fi

  local -a files=("$HOME/.local/share/opencode/storage/session"/*/*.json(Nom))
  for f in "${files[@]:0:20}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    id=$(command jq -r --arg d "$cwd" \
          'select(.directory == $d) | select(.parentID == null) | .id' \
          -- "$f" 2>/dev/null)
    [[ -n $id && $id != null ]] || continue
    _itr_sid_claimed opencode "$id" "$own_guid" "$srv" && continue
    print -r -- "$id"
    return 0
  done
  return 1
}

_itr_find_kiro() {
  local cwd=$1 min_ts=${2:-0} own_guid=$3 srv=$4 f id
  local -a files=("$HOME/.kiro/sessions"/*/*/session.json(Nom))
  for f in "${files[@]:0:20}"; do
    _itr_mtime_ok "$f" "$min_ts" || continue
    id=$(command jq -r --arg d "$cwd" \
          'select((.workspacePaths // []) | index($d) != null) | .id' \
          -- "$f" 2>/dev/null)
    [[ -n $id && $id != null ]] || continue
    _itr_sid_claimed kiro-cli "$id" "$own_guid" "$srv" && continue
    print -r -- "$id"
    return 0
  done
  return 1
}

_itr_lookup() {
  local agent=$1 cwd=$2 child_pid=${3:-0} min_ts=${4:-0} own_guid=$5 srv=$6 cached_logf=${7-}
  case $agent in
    agy)      _itr_find_agy      "$cwd" "$child_pid" "$min_ts" "$own_guid" "$srv" "$cached_logf" ;;
    claude)   _itr_find_claude   "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
    codex)    _itr_find_codex    "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
    omp)      _itr_find_omp      "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
    pi)       _itr_find_pi       "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
    opencode) _itr_find_opencode "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
    kiro-cli) _itr_find_kiro     "$cwd" "$min_ts"    "$own_guid" "$srv" ;;
  esac
}

# ---------------------------------------------------------------------------
# command classification, explicit SID extraction & flag preservation
# ---------------------------------------------------------------------------

# Populates globals: ITR_PARSED_AGENT, ITR_PARSED_BASE, ITR_PARSED_SID
_itr_parse_words() {
  ITR_PARSED_AGENT=""
  ITR_PARSED_BASE=""
  ITR_PARSED_SID=""

  local -a words=("$@") keep
  local w agent="" sid="" cmd_tok=""
  local -i i=1 n=${#words} in_codex_resume=0 seen_pos=0

  # Find the agent token past leading env assignments and wrapper commands.
  while (( i <= n )); do
    w=${words[$i]}
    if [[ $w == [A-Za-z_]*=* && ${w%%=*} != *[^A-Za-z0-9_]* ]]; then
      (( i++ ))
      continue
    fi
    case ${w:t} in
      sudo|env|command|exec|nohup|nice|builtin)
        (( i++ ))
        continue ;;
      agy|claude|codex|omp|pi|opencode|kiro-cli)
        agent=${w:t}
        cmd_tok=$w
        (( i++ ))
        break ;;
      *)
        return 1 ;;
    esac
  done
  [[ -n $agent ]] || return 1

  keep=("$cmd_tok")

  while (( i <= n )); do
    w=${words[$i]}
    (( i++ ))

    # Universal non-interactive flags
    case $w in
      -h|--help|-v|-V|--version) return 1 ;;
    esac

    case $agent in
      agy)
        case $w in
          -p|--print|--prompt|--prompt=*|-p=*|--hub) return 1 ;;
          -c|--continue) continue ;;
          -i|--prompt-interactive)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              (( i++ ))
            fi
            continue ;;
          --prompt-interactive=*|-i=*)
            continue ;;
          -r|--resume|--conversation)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --resume=*|--conversation=*|-r=*)
            sid=${w#*=}
            continue ;;
          --add-dir|--agent|--effort|--hub-port|--input-format|--json-schema|--log-file|--mode|--model|--output-format|--print-timeout|--project|--settings)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              acp|agent|agents|changelog|conversations|help|install|login|logout|mcp|mic-serve|models|plugin|plugins|remote-control|server|update|usage)
                return 1 ;;
            esac
          fi
          continue
        fi
        ;;

      claude)
        case $w in
          -p|--print|--bg|--background) return 1 ;;
          -c|--continue|--fork-session) continue ;;
          -r|--resume)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --resume=*|-r=*)
            sid=${w#*=}
            continue ;;
          --session-id)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --session-id=*)
            sid=${w#*=}
            continue ;;
          --add-dir|--agent|--agents|--allowedTools|--allowed-tools|--append-system-prompt|--betas|-d|--debug|--disallowedTools|--disallowed-tools|--effort|--environment|--fallback-model|--from-pr|--input-format|--json-schema|--max-budget-usd|--max-turns|--model|-n|--name|--output-format|--permission-mode|--plugin-dir|--settings|--setting-sources|--system-prompt|--tools|-w|--worktree|--mcp-config)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              mcp|plugin|plugins|config|doctor|update|install|auth|login|logout|agents|setup-token)
                return 1 ;;
            esac
          fi
          continue
        fi
        ;;

      codex)
        case $w in
          -c|--config|--enable|--disable|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval|--remote|--remote-auth-token-env|--env)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
          --last|--all)
            (( in_codex_resume )) && continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              resume)
                in_codex_resume=1
                continue ;;
              exec|e|review|login|logout|mcp|mcp-server|app-server|app|completion|sandbox|debug|apply|a|cloud|features|health|help|fork)
                return 1 ;;
            esac
          elif (( in_codex_resume )) && [[ -z $sid ]]; then
            sid=$w
            continue
          fi
          continue
        fi
        ;;

      omp)
        case $w in
          -p|--print|--export|--export=*) return 1 ;;
          -c|--continue) continue ;;
          -r|--resume|--restore|--session-id)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --resume=*|--restore=*|--session-id=*|-r=*)
            sid=${w#*=}
            continue ;;
          --model|--smol|--slow|--plan|--preset|--goal|--prewalk-into|--plan-yolo-into|--provider|--api-key|--system-prompt|--system-prompt-template|--append-system-prompt|--agent-name|--profile|--alias|--cwd|--mode|--config|--add-dir|--session-dir|--models|--tools|--thinking|--service-tier|--max-time|--warn-cost|--max-cost|--approval-mode|--plugin-dir)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              agents|anonymize|auth|config|login|logout|mcp|plugin|plugins|update|help)
                return 1 ;;
            esac
          fi
          continue
        fi
        ;;

      pi)
        case $w in
          -p|--print|--export|--export=*|--list-models|--list-models=*) return 1 ;;
          -c|--continue|-r|--resume) continue ;;
          --session|--session-id)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --session=*|--session-id=*)
            sid=${w#*=}
            continue ;;
          --fork)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              (( i++ ))
            fi
            continue ;;
          --fork=*)
            continue ;;
          --mode|--session-dir|--agent-dir|-n|--name|--models|--model|--provider|--api-key|--thinking|--tools|--exclude-tools|--system-prompt|--append-system-prompt|-e|--extension)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          continue
        fi
        ;;

      opencode)
        case $w in
          -c|--continue) continue ;;
          --prompt)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              (( i++ ))
            fi
            continue ;;
          --prompt=*)
            continue ;;
          -s|--session)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --session=*|-s=*)
            sid=${w#*=}
            continue ;;
          --server|--log-level|--agent|-m|--model)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              upgrade|update|uninstall|acp|api|debug|auth|mcp|plugin|models|stats|run|session|service|reload|pair|serve|help)
                return 1 ;;
            esac
          fi
          continue
        fi
        ;;

      kiro-cli)
        case $w in
          -r|--resume|--resume-picker|--list) continue ;;
          --resume-id)
            if (( i <= n )) && [[ ${words[$i]} != -* ]]; then
              sid=${words[$i]}
              (( i++ ))
            fi
            continue ;;
          --resume-id=*)
            sid=${w#*=}
            continue ;;
          --agent|--repo)
            keep+=("$w")
            if (( i <= n )); then
              keep+=("${words[$i]}")
              (( i++ ))
            fi
            continue ;;
        esac
        if [[ $w != -* ]]; then
          if (( seen_pos == 0 )); then
            seen_pos=1
            case $w in
              chat) ;;
              agent|login|logout|whoami|profile|settings|diagnostic|issue|crew|mcp|powers|update|integrations|help)
                return 1 ;;
              *)
                continue ;;
            esac
          else
            continue
          fi
        fi
        ;;
    esac

    keep+=("$w")
  done

  ITR_PARSED_AGENT=$agent
  ITR_PARSED_BASE=${(j: :)${(q)keep[@]}}
  ITR_PARSED_SID=$sid
  return 0
}

_itr_parse_cmd() {
  local cmdline=$1 w
  local -a raw unquoted
  raw=(${(z)cmdline}) 2>/dev/null || return 1
  (( ${#raw} )) || return 1

  for w in "${raw[@]}"; do
    case $w in
      '|'|'||'|'&&'|';'|';;'|';&'|';|'|'&'|'|&'|'('|')'|$'\n')
        return 1 ;;
    esac
    unquoted+=("${(Q)w}")
  done

  _itr_parse_words "${unquoted[@]}"
}

# ---------------------------------------------------------------------------
# process-bound live watcher
# ---------------------------------------------------------------------------

_itr_find_child_pid() {
  local shell_pid=$1 self_pid=$2 p comm
  local -a pids
  pids=(${(f)"$(command pgrep -P "$shell_pid" 2>/dev/null)"})
  for p in "${(Oa)pids[@]}"; do
    [[ -n $p && $p != "$self_pid" ]] || continue
    comm=$(command ps -o comm= -p "$p" 2>/dev/null)
    [[ ${comm:t} == gitstatusd* ]] && continue
    print -r -- "$p"
    return 0
  done
  return 1
}

_itr_watch() {
  local shell_pid=$1 guid=$2 srv=$3 agent=$4 cwd=$5 base=$6 explicit_sid=$7 launch_ts=$8
  local self_pid=${sysparams[pid]:-0}
  local child_pid="" sid="" last_sid=$explicit_sid agy_logf=""
  local -i min_ts=$(( launch_ts > 2 ? launch_ts - 2 : 0 ))
  local -i tries=0

  # Wait briefly for the foreground agent process to spawn; short commands that
  # exit before this window completes never leave behind a stale record.
  while (( tries < 6 )); do
    child_pid=$(_itr_find_child_pid "$shell_pid" "$self_pid") && break
    command sleep 0.5
    (( tries++ ))
  done

  if [[ -z $child_pid ]]; then
    _itr_log "no foreground child for $agent in $cwd"
    return 0
  fi

  # Re-write with child PID now that we have it if explicit_sid was set.
  if [[ -n $last_sid ]]; then
    _itr_write_record "$agent" "$last_sid" "$cwd" "$base" "$child_pid" "$guid" "${TTY-}" "$srv"
  fi

  while command kill -0 "$child_pid" 2>/dev/null; do
    if [[ $agent == agy && -z $agy_logf ]]; then
      agy_logf=$(_itr_agy_log_of "$child_pid")
    fi
    sid=$(_itr_lookup "$agent" "$cwd" "$child_pid" "$min_ts" "$guid" "$srv" "$agy_logf")
    if [[ -n $sid && $sid != "$last_sid" ]]; then
      _itr_log "recording: $agent $sid in $cwd (pid=$child_pid)"
      _itr_write_record "$agent" "$sid" "$cwd" "$base" "$child_pid" "$guid" "${TTY-}" "$srv"
      last_sid=$sid
    fi
    if [[ -z $last_sid ]]; then
      command sleep 2
    else
      command sleep 10
    fi
  done
  return 0
}

_itr_start_watcher() {
  local agent=$1 cwd=$2 base=$3 explicit_sid=$4 launch_ts=$5
  local guid=$(_itr_guid) srv=$(_itr_server_token)

  if [[ -n ${_ITR_WATCHER_PID-} ]]; then
    command kill "$_ITR_WATCHER_PID" 2>/dev/null || true
    unset _ITR_WATCHER_PID
  fi

  if [[ -n $explicit_sid ]]; then
    _itr_write_record "$agent" "$explicit_sid" "$cwd" "$base" "" "$guid" "${TTY-}" "$srv"
  fi

  _itr_watch "$$" "$guid" "$srv" "$agent" "$cwd" "$base" "$explicit_sid" "$launch_ts" </dev/null &>/dev/null &!
  typeset -g _ITR_WATCHER_PID=$!
  return 0
}

# ---------------------------------------------------------------------------
# zsh hooks
# ---------------------------------------------------------------------------

_itr_preexec() {
  local cmdline=$2
  _itr_parse_cmd "$cmdline" || return 0
  _itr_log "agent start: $ITR_PARSED_AGENT in $PWD"
  _itr_start_watcher "$ITR_PARSED_AGENT" "$PWD" "$ITR_PARSED_BASE" "$ITR_PARSED_SID" "${EPOCHSECONDS:-0}"
  return 0
}

# Fires whenever the prompt returns, i.e. when no agent is in the foreground.
_itr_precmd() {
  if [[ -n ${_ITR_WATCHER_PID-} ]]; then
    command kill "$_ITR_WATCHER_PID" 2>/dev/null || true
    unset _ITR_WATCHER_PID
  fi
  local rec="$ITR_PANES/$(_itr_guid)"
  if [[ -e $rec ]]; then
    command rm -f -- "$rec" 2>/dev/null
  fi
  return 0
}

# ---------------------------------------------------------------------------
# resume — called once, at the very end of .zshrc
# ---------------------------------------------------------------------------

_itr_build_resume_cmd() {
  local agent=$1 sid=$2 base=$3
  [[ -n $agent && -n $sid && -n $base ]] || return 1
  case $agent in
    agy)      print -r -- "$base --resume ${(q)sid}" ;;
    claude)   print -r -- "$base --resume ${(q)sid}" ;;
    codex)    print -r -- "$base resume ${(q)sid}" ;;
    omp)      print -r -- "$base --resume=${(q)sid}" ;;
    pi)       print -r -- "$base --session ${(q)sid}" ;;
    opencode) print -r -- "$base --session ${(q)sid}" ;;
    kiro-cli) print -r -- "$base --resume-id ${(q)sid}" ;;
    *)        return 1 ;;
  esac
}

_itr_maybe_resume() {
  local guid=$(_itr_guid) tok=$(_itr_server_token)
  local rec="$ITR_PANES/$guid" claim="$ITR_PANES/.claiming.$guid.$$" f claimed=""

  _itr_prune

  if [[ -r $rec ]]; then
    _itr_load_rec "$rec"
    if [[ ${ITR_REC[server]-} == "$tok" ]]; then
      _itr_log "skip: same server generation"
      return 1
    fi
    if command mv -f -- "$rec" "$claim" 2>/dev/null && [[ -f $claim ]]; then
      claimed=$claim
    fi
  else
    # Fallback when iTerm2 assigns a new session GUID: atomically claim a
    # dead-server record for this working directory.
    for f in "$ITR_PANES"/*(N.); do
      [[ ${f:t} == *.used || ${f:t} == .* ]] && continue
      _itr_load_rec "$f"
      [[ ${ITR_REC[server]-} != "$tok" ]] || continue
      [[ ${ITR_REC[cwd]-} == "$PWD" ]] || continue
      [[ -n ${ITR_REC[sid]-} ]] || continue
      if command mv -n -- "$f" "$claim" 2>/dev/null && [[ -f $claim && ! -e $f ]]; then
        claimed=$claim
        break
      fi
    done
  fi
  [[ -n $claimed ]] || return 1

  _itr_load_rec "$claimed"
  command rm -f -- "$claimed" 2>/dev/null

  local agent=${ITR_REC[agent]-} sid=${ITR_REC[sid]-} base=${ITR_REC[base]-} cwd=${ITR_REC[cwd]-}
  local cmd
  cmd=$(_itr_build_resume_cmd "$agent" "$sid" "$base") || {
    _itr_log "no resume command for $agent"
    return 1
  }

  if [[ -n $cwd && -d $cwd ]]; then
    cd -- "$cwd" || true
    printf '\033]1337;CurrentDir=%s\007' "$PWD"
  elif [[ -n $cwd ]]; then
    (( ! ${+functions[p10k]} )) || p10k clear-instant-prompt
    print -r -- ""
    print -r -- "  ⚠ iterm-restore: $cwd no longer exists; not resuming $agent"
    print -r -- ""
    return 1
  fi

  # Re-record immediately under the new server generation and watch live so a
  # subsequent reboot resumes again.
  _itr_start_watcher "$agent" "$PWD" "$base" "$sid" "${EPOCHSECONDS:-0}"

  (( ! ${+functions[p10k]} )) || p10k clear-instant-prompt
  # Optional user hook, e.g. to load secrets that .zshrc defers.
  (( ! ${+functions[itr_before_resume]} )) || itr_before_resume
  _itr_log "resume: $cmd"
  print -r -- ""
  print -r -- "  ↻ resuming ${agent} session ${sid}"
  print -r -- "    ${cwd:-$PWD}"
  print -r -- "    (ctrl-c drops to a plain shell)"
  print -r -- ""
  eval "$cmd"
  return 0
}

# ---------------------------------------------------------------------------
# hooks + user helpers
# ---------------------------------------------------------------------------

autoload -Uz add-zsh-hook 2>/dev/null
add-zsh-hook preexec _itr_preexec 2>/dev/null
add-zsh-hook precmd  _itr_precmd  2>/dev/null

itr-status() {
  local f srv=$(_itr_server_token) state
  local -a files=("$ITR_PANES"/*(N.))
  print -r -- "panes dir: $ITR_PANES"
  print -r -- "server:    $srv"
  print -r -- "this pane: $(_itr_guid)"
  print -r -- ""
  local -i shown=0
  for f in "${files[@]}"; do
    [[ ${f:t} == *.used || ${f:t} == .* ]] && continue
    (( shown++ ))
    _itr_load_rec "$f"
    if [[ ${ITR_REC[server]-} == "$srv" ]]; then
      state="active"
    else
      state="pending-resume"
    fi
    print -r -- "[$state] ${ITR_REC[agent]-?}  ${ITR_REC[sid]-}  ${ITR_REC[cwd]-}"
    print -r -- "  base=${ITR_REC[base]-}  guid=${ITR_REC[guid]-}  pid=${ITR_REC[pid]-}  tty=${ITR_REC[tty]-}"
  done
  if (( ! shown )); then
    print -r -- "no sessions recorded (agent running? run itr-snapshot or check ITR_DEBUG=1)"
  fi
}

itr-snapshot() {
  local srv=$(_itr_server_token) line pid tty_name args env_dump iterm_sid guid cwd sid f
  local -i count=0
  local -a words

  for f in "$ITR_PANES"/*(N.); do
    [[ ${f:t} == *.used || ${f:t} == .* ]] && continue
    _itr_load_rec "$f"
    if [[ ${ITR_REC[server]-} == "$srv" && ${ITR_REC[pid]-} == <-> ]] && (( ITR_REC[pid] > 0 )); then
      if ! command kill -0 "${ITR_REC[pid]}" 2>/dev/null; then
        command rm -f -- "$f" 2>/dev/null
      fi
    fi
  done

  while IFS= read -r line; do
    [[ -n $line ]] || continue
    read -r pid tty_name args <<<"$line"
    [[ $tty_name == ttys* && -n $args ]] || continue

    words=(${(z)args}) 2>/dev/null || words=(${=args})
    _itr_parse_words "${words[@]}" || continue

    env_dump=$(command ps eww -p "$pid" 2>/dev/null)
    iterm_sid=$(print -r -- "$env_dump" | LC_ALL=C command tr ' ' '\n' | LC_ALL=C command sed -n 's/^ITERM_SESSION_ID=//p' | command head -n 1)
    [[ -n $iterm_sid ]] || continue
    guid=${iterm_sid##*:}

    cwd=$(command lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | LC_ALL=C command sed -n 's/^n//p' | command head -n 1)
    [[ -n $cwd ]] || continue

    if [[ -n $ITR_PARSED_SID ]]; then
      sid=$ITR_PARSED_SID
    else
      sid=$(_itr_lookup "$ITR_PARSED_AGENT" "$cwd" "$pid" 0 "$guid" "$srv")
    fi
    [[ -n $sid ]] || {
      print -r -- "skip pid=$pid ($ITR_PARSED_AGENT in $cwd): session id not found"
      continue
    }

    _itr_write_record "$ITR_PARSED_AGENT" "$sid" "$cwd" "$ITR_PARSED_BASE" "$pid" "$guid" "/dev/$tty_name" "$srv"
    print -r -- "captured  $ITR_PARSED_AGENT  $sid  $cwd  (guid=$guid pid=$pid)"
    (( count++ ))
  done < <(command ps -eo pid=,tty=,args= 2>/dev/null)
  print -r -- "snapshotted $count live pane(s)"
}

itr-doctor() {
  local -i issues=0 lineno=0 itr_line=0 offending=0 fi_allowed=0
  local zshrc="$HOME/.zshrc" line trimmed
  local srv=$(_itr_server_token)

  if [[ -r $zshrc ]]; then
    while IFS= read -r line; do
      (( lineno++ ))
      trimmed=${line#"${line%%[![:space:]]*}"}
      [[ -z $trimmed || $trimmed == \#* ]] && continue
      if (( ! itr_line )); then
        if [[ $trimmed == _itr_maybe_resume || $trimmed == _itr_maybe_resume[[:space:]]* ]]; then
          itr_line=$lineno
          fi_allowed=1
        fi
      else
        if (( fi_allowed )) && [[ $trimmed == fi || $trimmed == fi[\;[:space:]]* ]]; then
          fi_allowed=0
          continue
        fi
        fi_allowed=0
        offending=$lineno
        break
      fi
    done <"$zshrc"

    if (( itr_line == 0 )); then
      print -r -- "FAIL .zshrc order: _itr_maybe_resume not found in $zshrc"
      (( issues++ ))
    elif (( offending > 0 )); then
      print -r -- "FAIL .zshrc order: code appears after _itr_maybe_resume (line $offending)"
      (( issues++ ))
    else
      print -r -- "OK   .zshrc order: iterm-restore is last (line $itr_line)"
    fi
  else
    print -r -- "FAIL ~/.zshrc not readable"
    (( issues++ ))
  fi

  if [[ -r "$HOME/.iterm2_shell_integration.zsh" ]]; then
    print -r -- "OK   iTerm2 shell integration readable"
  else
    print -r -- "FAIL ~/.iterm2_shell_integration.zsh missing"
    (( issues++ ))
  fi

  local nsq=$(command defaults read com.googlecode.iterm2 NSQuitAlwaysKeepsWindows 2>/dev/null)
  local onw=$(command defaults read com.googlecode.iterm2 OpenNoWindowsAtStartup 2>/dev/null)
  if [[ $nsq == 1 && $onw == 0 ]]; then
    print -r -- "OK   iTerm2 restoration prefs (NSQuitAlwaysKeepsWindows=1 OpenNoWindowsAtStartup=0)"
  else
    print -r -- "WARN iTerm2 prefs: NSQuitAlwaysKeepsWindows=${nsq:-unset} OpenNoWindowsAtStartup=${onw:-unset}"
    (( issues++ ))
  fi

  local dep
  for dep in sqlite3 jq lsof; do
    if (( $+commands[$dep] )); then
      print -r -- "OK   dependency $dep: $commands[$dep]"
    else
      print -r -- "FAIL missing dependency: $dep"
      (( issues++ ))
    fi
  done

  local -i active=0 pending=0
  local f
  for f in "$ITR_PANES"/*(N.); do
    [[ ${f:t} == *.used || ${f:t} == .* ]] && continue
    _itr_load_rec "$f"
    if [[ ${ITR_REC[server]-} == "$srv" ]]; then
      (( active++ ))
    else
      (( pending++ ))
    fi
  done
  print -r -- "INFO server=$srv active_panes=$active pending_resume=$pending"
  return $(( issues > 0 ? 1 : 0 ))
}
