#!/usr/bin/env zsh
set -euo pipefail

export REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

zsh -if -c '
set -euo pipefail

TMP_ROOT=$(mktemp -d)
trap "rm -rf -- \"$TMP_ROOT\"" EXIT

export HOME="$TMP_ROOT/home"
export ITR_ROOT="$TMP_ROOT/itr"
export ITR_PANES="$ITR_ROOT/panes"
export ITERM_SESSION_ID="w0t0p0:TEST-MAIN-GUID"

mkdir -p \
  "$HOME/Library/Application Support/iTerm2" \
  "$HOME/.gemini/antigravity-cli/log" \
  "$HOME/.claude/projects/-tmp-proj-a" \
  "$HOME/.codex/sessions/2026/12/17" \
  "$HOME/.omp/agent/sessions/proj-a" \
  "$HOME/.pi/agent/sessions/proj-a" \
  "$HOME/.local/share/opencode" \
  "$HOME/.kiro/sessions/ws1/sess_kiro_1" \
  "$TMP_ROOT/proj-a" \
  "$TMP_ROOT/proj-b"

touch "$HOME/Library/Application Support/iTerm2/iterm2-daemon-1.socket"
touch "$HOME/.iterm2_shell_integration.zsh"

source "$REPO_DIR/lib.zsh"

fail() { print -u2 "FAIL: $*"; exit 1; }

# 1. Positive command parsing, flag preservation, and prompt stripping
_itr_parse_cmd "agy -i \"hello\" --dangerously-skip-permissions" || fail "agy parse"
[[ $ITR_PARSED_AGENT == agy && $ITR_PARSED_BASE == "agy --dangerously-skip-permissions" && -z $ITR_PARSED_SID ]] || fail "agy base: $ITR_PARSED_BASE"

_itr_parse_cmd "claude --model opus --permission-mode bypassPermissions \"fix bug\"" || fail "claude parse"
[[ $ITR_PARSED_AGENT == claude && $ITR_PARSED_BASE == "claude --model opus --permission-mode bypassPermissions" ]] || fail "claude base: $ITR_PARSED_BASE"

_itr_parse_cmd "codex --yolo \"run tests\"" || fail "codex parse"
[[ $ITR_PARSED_AGENT == codex && $ITR_PARSED_BASE == "codex --yolo" ]] || fail "codex base: $ITR_PARSED_BASE"

_itr_parse_cmd "codex --yolo resume 01a280e3-6850-7330-bb4c-b589b6ee2385" || fail "codex resume parse"
[[ $ITR_PARSED_AGENT == codex && $ITR_PARSED_BASE == "codex --yolo" && $ITR_PARSED_SID == "01a280e3-6850-7330-bb4c-b589b6ee2385" ]] || fail "codex resume fields"

_itr_parse_cmd "omp --model=opus \"hi\"" || fail "omp parse"
[[ $ITR_PARSED_AGENT == omp && $ITR_PARSED_BASE == "omp --model=opus" ]] || fail "omp base: $ITR_PARSED_BASE"

_itr_parse_cmd "pi --model=opus --session 01a26726-c108-72ea-88bc-bfbd9d8101c4 \"hi\"" || fail "pi parse"
[[ $ITR_PARSED_AGENT == pi && $ITR_PARSED_BASE == "pi --model=opus" && $ITR_PARSED_SID == "01a26726-c108-72ea-88bc-bfbd9d8101c4" ]] || fail "pi fields"

_itr_parse_cmd "opencode --auto --prompt \"hi\" /tmp/proj-a" || fail "opencode parse"
[[ $ITR_PARSED_AGENT == opencode && $ITR_PARSED_BASE == "opencode --auto" ]] || fail "opencode base: $ITR_PARSED_BASE"

_itr_parse_cmd "kiro-cli chat --agent default \"hi\"" || fail "kiro-cli parse"
[[ $ITR_PARSED_AGENT == kiro-cli && $ITR_PARSED_BASE == "kiro-cli chat --agent default" ]] || fail "kiro-cli base: $ITR_PARSED_BASE"

# 2. Negative command rejection
for bad in \
  "codex mcp login my-server" \
  "codex exec \"hi\"" \
  "agy conversations list" \
  "agy acp" \
  "claude -p hi" \
  "claude mcp list" \
  "omp agents unpack" \
  "omp -p hi" \
  "pi --list-models" \
  "opencode session list" \
  "opencode run hi" \
  "kiro-cli login" \
  "echo hi | claude -p" \
  "aider --help"
do
  if _itr_parse_cmd "$bad"; then
    fail "should have rejected: $bad"
  fi
done
print -r -- "PASS: command classification and prompt stripping"

# 3. Synthetic session stores + lookup verification
tok=$(_itr_server_token)
[[ $tok != 0 ]] || fail "server token is 0"

PROJ_A="$TMP_ROOT/proj-a"
PROJ_B="$TMP_ROOT/proj-b"

# agy log + sqlite fallback
AGY_LOG1="$HOME/.gemini/antigravity-cli/log/cli-1.log"
cat > "$AGY_LOG1" <<'\''EOF'\''
Created conversation 11111111-1111-1111-1111-111111111111
Streaming conversation 22222222-2222-2222-2222-222222222222
EOF
sqlite3 "$HOME/.gemini/antigravity-cli/conversation_summaries.db" \
  "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT NOT NULL, parent_conversation_id TEXT NOT NULL DEFAULT '\'''\'', last_modified_time DATETIME NOT NULL);" \
  "INSERT INTO conversation_summaries VALUES ('\''33333333-3333-3333-3333-333333333333'\'', '\''[\"file://$PROJ_A\"]'\'', '\'''\'', '\''2026-12-17 12:00:00+00:00'\'');"

[[ $(_itr_find_agy "$PROJ_A" 0 0 G1 "$tok" "$AGY_LOG1") == "22222222-2222-2222-2222-222222222222" ]] || fail "agy cached log lookup"
[[ $(_itr_find_agy "$PROJ_A" 0 0 G2 "$tok") == "33333333-3333-3333-3333-333333333333" ]] || fail "agy sqlite fallback lookup"
if _itr_find_agy "$PROJ_A" 0 9999999999 G3 "$tok" >/dev/null; then
  fail "agy min_ts gate did not filter"
fi

# claude
printf '\''{"type":"user","cwd":"%s"}\n'\'' "$PROJ_A" > "$HOME/.claude/projects/-tmp-proj-a/claude-sid-1.jsonl"
printf '\''{"type":"user","cwd":"%s"}\n'\'' "$PROJ_A" > "$HOME/.claude/projects/-tmp-proj-a/claude-sid-2.jsonl"
_itr_write_record claude "claude-sid-2" "$PROJ_A" "claude" "100" "PANE-OTHER" "/dev/ttys010" "$tok"
sclaude=$(_itr_lookup claude "$PROJ_A" 0 0 "PANE-MINE" "$tok")
[[ $sclaude == "claude-sid-1" ]] || fail "claude unclaimed lookup got: $sclaude"

# codex sqlite
sqlite3 "$HOME/.codex/state_5.sqlite" \
  "CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT NOT NULL, source TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL);" \
  "INSERT INTO threads VALUES ('\''codex-sid-1'\'', '\''$PROJ_A'\'', '\''cli'\'', 0, 1800000000);"
[[ $(_itr_lookup codex "$PROJ_A" 0 0 G1 "$tok") == "codex-sid-1" ]] || fail "codex sqlite lookup"

# omp vs pi separation
printf '\''{"type":"session","cwd":"%s"}\n'\'' "$PROJ_A" > "$HOME/.omp/agent/sessions/proj-a/2026-12-17_omp-sid-1.jsonl"
printf '\''{"type":"session","cwd":"%s"}\n'\'' "$PROJ_A" > "$HOME/.pi/agent/sessions/proj-a/2026-12-17_pi-sid-1.jsonl"
[[ $(_itr_lookup omp "$PROJ_A" 0 0 G1 "$tok") == "omp-sid-1" ]] || fail "omp lookup"
[[ $(_itr_lookup pi  "$PROJ_A" 0 0 G1 "$tok") == "pi-sid-1" ]]  || fail "pi lookup"

# opencode sqlite
sqlite3 "$HOME/.local/share/opencode/opencode.db" \
  "CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL, time_updated INTEGER NOT NULL);" \
  "INSERT INTO session VALUES ('\''ses_oc_1'\'', NULL, '\''$PROJ_A'\'', 1800000000000);"
[[ $(_itr_lookup opencode "$PROJ_A" 0 0 G1 "$tok") == "ses_oc_1" ]] || fail "opencode sqlite lookup"

# kiro-cli
cat > "$HOME/.kiro/sessions/ws1/sess_kiro_1/session.json" <<EOF
{"id":"sess_kiro_1","workspacePaths":["$PROJ_A"]}
EOF
[[ $(_itr_lookup kiro-cli "$PROJ_A" 0 0 G1 "$tok") == "sess_kiro_1" ]] || fail "kiro lookup"
print -r -- "PASS: all 7 agent lookups and multi-pane deduplication"

# 4. Simulated reboot resume + 2nd reboot re-recording
mkdir -p "$TMP_ROOT/bin"
cat > "$TMP_ROOT/bin/mockagent" <<'\''EOF'\''
#!/bin/sh
echo "MOCK:$0:$*" >> "$MOCK_LOG"
sleep 0.2
EOF
chmod +x "$TMP_ROOT/bin/mockagent"
for cmd in agy claude codex omp pi opencode kiro-cli; do
  ln -sf "$TMP_ROOT/bin/mockagent" "$TMP_ROOT/bin/$cmd"
done
export PATH="$TMP_ROOT/bin:$PATH"
export MOCK_LOG="$TMP_ROOT/mock.log"

test_resume() {
  local agent=$1 base=$2 sid=$3 expected_args=$4
  local g="TEST-${agent}"
  ITERM_SESSION_ID="w1t1p1:$g"
  _itr_write_record "$agent" "$sid" "$PROJ_B" "$base" "99999" "$g" "/dev/ttys099" "1"
  : > "$MOCK_LOG"
  _itr_maybe_resume >/dev/null || fail "resume failed for $agent"
  local got=$(cat "$MOCK_LOG")
  [[ $got == *":$expected_args" ]] || fail "resume argv mismatch for $agent: [$got]"
  [[ -r "$ITR_PANES/$g" ]] || fail "re-record missing for $agent"
  _itr_load_rec "$ITR_PANES/$g"
  [[ ${ITR_REC[server]} == "$tok" && ${ITR_REC[sid]} == "$sid" ]] || fail "re-record server/sid wrong for $agent"
  _itr_precmd
  [[ ! -e "$ITR_PANES/$g" ]] || fail "precmd did not remove record for $agent"
}

test_resume agy      "agy --dangerously-skip-permissions"                        "22222222-2222-2222-2222-222222222222" "--dangerously-skip-permissions --resume 22222222-2222-2222-2222-222222222222"
test_resume claude   "claude --model opus --permission-mode bypassPermissions"   "claude-sid-1"                         "--model opus --permission-mode bypassPermissions --resume claude-sid-1"
test_resume codex    "codex --yolo"                                              "codex-sid-1"                          "--yolo resume codex-sid-1"
test_resume omp      "omp --model=opus"                                          "omp-sid-1"                            "--model=opus --resume=omp-sid-1"
test_resume pi       "pi --model=opus"                                           "pi-sid-1"                             "--model=opus --session pi-sid-1"
test_resume opencode "opencode --auto"                                           "ses_oc_1"                             "--auto --session ses_oc_1"
test_resume kiro-cli "kiro-cli chat"                                             "sess_kiro_1"                          "chat --resume-id sess_kiro_1"
print -r -- "PASS: simulated reboot resume and 2nd-reboot re-recording"

# 5. Fallback skips live record and claims dead record atomically
ITERM_SESSION_ID="w1t1p1:LIVE-PANE"
_itr_write_record "codex" "live-sid" "$PROJ_B" "codex --yolo" "99998" "LIVE-PANE" "/dev/ttys098" "$tok"
_itr_write_record "claude" "dead-sid" "$PROJ_B" "claude" "99997" "DEAD-PANE" "/dev/ttys097" "1"
ITERM_SESSION_ID="w1t1p1:NEW-GUID"
( cd "$PROJ_B" && _itr_maybe_resume >/dev/null ) || fail "fallback failed"
[[ -r "$ITR_PANES/NEW-GUID" && ! -e "$ITR_PANES/DEAD-PANE" && -r "$ITR_PANES/LIVE-PANE" ]] || fail "fallback state wrong"
print -r -- "PASS: fallback skips live record and claims dead record"

# 6. Short-lived command watcher cleanup
ITERM_SESSION_ID="w1t1p1:SHORT-CMD"
_itr_preexec "agy --version" "agy"
command sleep 3.5
[[ ! -e "$ITR_PANES/SHORT-CMD" ]] || fail "short-lived watcher wrote zombie record"
_itr_precmd
print -r -- "PASS: short-lived command cleanup"

# 7. itr-doctor generic .zshrc order check
cat > "$HOME/.zshrc" <<'\''EOF'\''
export FOO=1
if [[ -r "$HOME/.config/iterm-restore/lib.zsh" ]]; then
  source "$HOME/.config/iterm-restore/lib.zsh"
  _itr_maybe_resume
fi
# trailing comment is allowed
EOF
itr-doctor >/dev/null 2>&1 || true
out=$(itr-doctor 2>&1 || true)
[[ $out == *"OK   .zshrc order: iterm-restore is last"* ]] || fail "itr-doctor should pass when last: $out"

cat >> "$HOME/.zshrc" <<'\''EOF'\''
export LATE=1
EOF
out=$(itr-doctor 2>&1 || true)
[[ $out == *"FAIL .zshrc order: code appears after _itr_maybe_resume"* ]] || fail "itr-doctor should fail on trailing export: $out"
print -r -- "PASS: itr-doctor generic .zshrc order check"

print -r -- "ALL_TESTS_PASSED"
'
