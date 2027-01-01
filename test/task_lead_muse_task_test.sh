#!/bin/bash
# muse-task against fake rex and ghq: checks how tasks are launched,
# listed and read, without starting real agents.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/skills/task-lead/scripts/muse-task"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/muse-task-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/repos/github.com/acme/widget"
cat > "$tmp/bin/rex" <<'EOF'
#!/bin/bash
printf '%s\0' "$@" >> "$FAKE_REX_LOG"; printf '\n' >> "$FAKE_REX_LOG"
[ -z "${FAKE_REX_DOWN:-}" ] || exit 1
# Rex finds a pane only in the session it is told to look in.
case "$1 $2" in
    new*|kill*|api*|session*|window*) ;;
    *) [[ " $* " == *" -s block:"* ]] || exit 3 ;;
esac
case "$1 $2 ${7:-}" in
    "api call"*)
          if [ -n "${FAKE_RESOLVE:-}" ]; then echo "$FAKE_RESOLVE"; exit; fi
          printf '%s' "$4" | jq --arg state "${FAKE_REX_STATE-done}" '{results: [.queries[] | {query:., status:(if $state == "gone" then "not_found" else "resolved" end), target:{session_id:"session:s9",window_id:"window:w9",block_id:.}}]}' ;;
    "session ls"*) none='{"sessions":[]}'; printf '%s\n' "${FAKE_SESSIONS-$none}" ;;
    "session inspect"*)
          if [ -n "${FAKE_INSPECT:-}" ]; then echo "$FAKE_INSPECT"; else echo '{"session_id":"session:s9"}'; fi ;;
    "window new"*)
          [ -z "${FAKE_WINDOW_FAIL:-}" ] || exit "$FAKE_WINDOW_FAIL"
          echo '{"window_id":"window:w9","block_ids":["block:b9"]}' ;;
    new*) [ -z "${FAKE_REX_NEW_FAIL:-}" ] || { echo 'Error: no'; exit 1; }
          if [ "${FAKE_RESULT_BODY+x}" = x ]; then
              result="$(printf '%s\n' "$@" | sed -n 's/^Result file: //p')"
              printf '%s\n' "$FAKE_RESULT_BODY" > "$result"
          fi
          echo '{"session_id":"session:s9","initial_windows":[{"window_id":"window:w9","block_ids":["block:b9"]}]}' ;;
    "block call program_status")
          case "${FAKE_REX_STATE-done}" in
              gone) exit 3 ;;
              "") echo '{"records":[]}' ;;
              *) echo "{\"records\":[{\"id\":\"sub\",\"state\":\"working\"},{\"state\":\"${FAKE_REX_STATE-done}\"}]}" ;;
          esac ;;
    "block call process") echo "{\"last_exit\":${FAKE_REX_EXIT:-null}}" ;;
    "block inspect"*) [ "${FAKE_REX_STATE-done}" != gone ] || exit 3; echo '{}' ;;
    capture*) echo "${FAKE_REX_SCREEN:-screen line}" ;;
esac
EOF
cat > "$tmp/bin/ghq" <<EOF
#!/bin/bash
[ "\$4" = widget ] || [ "\$4" = acme/widget ] && echo "$tmp/repos/github.com/acme/widget"
exit 0
EOF
chmod +x "$tmp/bin/rex" "$tmp/bin/ghq"

export PATH="$tmp/bin:$PATH" MUSE_TASK_STATE="$tmp/state" FAKE_REX_LOG="$tmp/rex.log"
# Neither this machine's own settings nor the caller's role may change what is tested.
export MUSE_TASK_CONFIG="$tmp/config.json"
unset MUSE_TASK_CODER_MODEL MUSE_TASK_CODER_EFFORT MUSE_TASK_SELF
fail() { echo "FAIL: $*" >&2; exit 1; }

# An old wrapper must start the renamed skill, not a second copy of the lead.
MUSE_TASK_STATE="$tmp/legacy" FAKE_REX_LOG="$tmp/legacy.log" \
    "$root/skills/herdr-lead/scripts/muse-task" start widget "Check compatibility" > /dev/null
grep -aFq "$root/skills/task-lead/SKILL.md" "$tmp/legacy.log" || fail "old wrapper missed task-lead"
grep -qx 'name: task-lead' "$root/skills/task-lead/SKILL.md" || fail "wrong skill name"
[ ! -f "$root/skills/herdr-lead/SKILL.md" ] || fail "old skill still registered"

out="$("$script" start widget "Fix the typo in README")"
name="$(printf '%s\n' "$out" | sed -n 's/^name: //p')"
[[ "$name" =~ ^lead-widget-[0-9]{10}$ ]] || fail "unexpected name: $name"
[ "${#name}" -le 32 ] || fail "name longer than 32 characters"
printf '%s\n' "$out" | grep -qx "session: leaders" || fail "session not reported"

launch="$(tr "\0" " " < "$tmp/rex.log")"
for want in "new leaders --window $name -c $tmp/repos/github.com/acme/widget --json --" \
    "claude --permission-mode auto" "$root/skills/task-lead/SKILL.md" \
    "Result file: $tmp/state/$name/result.md" "Fix the typo in README"; do
    [[ "$launch" == *"$want"* ]] || fail "launch lacks: $want"
done

"$script" ls | grep -q "^$name	done	no-result	" || fail "ls before result"
"$script" result "$name" | grep -q "screen line" || fail "result should fall back to the screen"
echo "status: done" > "$tmp/state/$name/result.md"
"$script" result "$name" | grep -qx "status: done" || fail "result file not printed"
"$script" ls | grep -q "^$name	done	done	" || fail "ls after result"
for status in done needs-decision blocked; do
    printf 'status: %s\n' "$status" > "$tmp/state/$name/result.md"
    [ "$("$script" ls | cut -f3)" = "$status" ] || fail "ls status: $status"
done
for contents in 'no status line' 'status: done BODY' 'status:'; do
    printf '%s\n' "$contents" > "$tmp/state/$name/result.md"
    [ "$("$script" ls | cut -f3)" = unknown ] || fail "ls invalid status: $contents"
done
command rm "$tmp/state/$name/result.md"
[ "$("$script" ls | cut -f3)" = no-result ] || fail "ls missing result"
echo "status: done" > "$tmp/state/$name/result.md"
FAKE_REX_STATE=working "$script" wait "$name" 0 | grep -q "still working" || fail "timeout not reported"
"$script" wait "$name" | grep -qx "stopped: done" || fail "stop not reported"
"$script" say "$name" "Use option B" | grep -q "sent to $name" || fail "say"
tail -2 "$tmp/rex.log" | tr '\0' ' ' > "$tmp/actual"
printf '%s\n' "send -s block:b9 -b block:b9 [muse-task] say: Use option B " \
    "send-key -s block:b9 -b block:b9 enter " > "$tmp/expected"
cmp -s "$tmp/expected" "$tmp/actual" || fail "say did not type the prefixed text and Enter"
# Enter would answer a dialog, and a lead that is gone cannot hear it.
for state in blocked "" gone; do
    before="$(wc -l < "$tmp/rex.log")"
    if FAKE_REX_STATE="$state" "$script" say "$name" "x" 2> /dev/null; then fail "say in state '$state'"; fi
    if tail -n "+$((before + 1))" "$tmp/rex.log" | grep -a -q '^send'; then fail "typed in state '$state'"; fi
done

if "$script" start nowhere "x" 2> /dev/null; then fail "unknown repo accepted"; fi
if "$script" result lead-unknown 2> /dev/null; then fail "unknown task accepted"; fi

dialog="Quick safety check: Is this a project you created or one you trust this folder"
FAKE_REX_STATE=blocked FAKE_REX_SCREEN="$dialog" "$script" wait "$name" | grep -q "^blocked:" \
    || fail "trust dialog not reported by wait"
if "$script" trust "$name" 2> /dev/null; then fail "trust answered without a dialog"; fi
FAKE_REX_SCREEN="$dialog" "$script" trust "$name" | grep -q "^trusted" || fail "trust"
tail -1 "$tmp/rex.log" | tr '\0' ' ' | grep -q "send-key -s block:b9 -b block:b9 down enter" || fail "trust did not answer Yes"

"$script" close "$name" | grep -q "closed $name" || fail "close"
tr '\0' ' ' < "$tmp/rex.log" | grep -q "window close window:w9 -s session:s9" || fail "close did not end the tab"
if grep -a -q '^kill' "$tmp/rex.log"; then fail "close ended the leaders session"; fi
if FAKE_REX_DOWN=1 "$script" close "$name" > /dev/null 2>&1; then fail "close claimed success without Rex"; fi
[ -f "$tmp/state/$name/result.md" ] || fail "close removed the result"

# Coders are named <lead>-c1, which stay within 32 characters.
mkdir -p "$tmp/repos/github.com/acme/jellyfin-viewer.example"
long="$("$script" start "$tmp/repos/github.com/acme/jellyfin-viewer.example" "x" | sed -n 's/^name: //p')"
[ "$(( ${#long} + 3 ))" -le 32 ] || fail "coder name for $long exceeds 32 characters"

before="$(ls "$tmp/state" | wc -l)"
if FAKE_REX_NEW_FAIL=1 "$script" start widget "x" 2> /dev/null; then fail "failed launch reported success"; fi
[ "$(ls "$tmp/state" | wc -l)" = "$before" ] || fail "failed launch left a task behind"

# The machine's config decides who writes the code; the lead reads it from the prompt.
skill="$root/skills/task-lead/SKILL.md"
prompt_with() {
    printf '%s' "$1" > "$MUSE_TASK_CONFIG"
    : > "$tmp/rex.log"
    "$script" start widget "x" > /dev/null || fail "start with config: $1"
    tr '\0' '\n' < "$tmp/rex.log"
}
expect_codex() {
    printf '%s\n' "$1" | grep -qx 'Coder model: gpt-6.1-sol, effort low' || fail "$2: no Codex coder"
    if printf '%s\n' "$1" | grep -q '^Coder: '; then fail "$2: lead told to write the code"; fi
}
expect_codex "$(printf '%s' "$launch" | tr '\0' '\n')" "no config"
expect_codex "$(prompt_with '{}')" "no coder key"
expect_codex "$(prompt_with '{"coder":"codex"}')" "coder codex"
prompt="$(prompt_with '{"coder":"claude"}')"
printf '%s\n' "$prompt" | grep -qx 'Coder: claude (you write, verify and commit the code yourself; do not start Codex)' \
    || fail "coder claude: lead not told to write the code"
if printf '%s\n' "$prompt" | grep -q '^Coder model:'; then fail "coder claude: Codex model still given"; fi
for marker in 'Coder: claude' 'Coder model:'; do
    grep -qF -- "- \`$marker\`" "$skill" || fail "SKILL.md does not explain: $marker"
done
before="$(ls "$tmp/state" | wc -l)"
for broken in '{"coder":"cluade"}' '{"coder":null}' '{"coder"' '[]' ''; do
    printf '%s' "$broken" > "$MUSE_TASK_CONFIG"
    : > "$tmp/rex.log"
    if "$script" start widget "x" > /dev/null 2> "$tmp/err"; then fail "started with broken config: $broken"; fi
    grep -qF "$MUSE_TASK_CONFIG" "$tmp/err" || fail "error does not name the config: $broken"
    [ ! -s "$tmp/rex.log" ] || fail "broken config still called Rex: $broken"
    "$script" ls > /dev/null || fail "broken config stopped ls: $broken"
done
[ "$(ls "$tmp/state" | wc -l)" = "$before" ] || fail "broken config left a task behind"
command rm "$MUSE_TASK_CONFIG"

# Text asonas types to the lead is told apart from what start and say sent.
cat > "$tmp/bin/fake-yarukoto" <<'EOF'
#!/bin/bash
[ -z "${FAKE_NO_ITEM:-}" ] || { echo 'no open item' >&2; exit 1; }
printf '%s\n' "$@" > "$FAKE_NOTE"
EOF
chmod +x "$tmp/bin/fake-yarukoto"
export MUSE_TASK_YARUKOTO="$tmp/bin/fake-yarukoto" FAKE_NOTE="$tmp/note"
: > "$tmp/rex.log"
lead="$("$script" start widget "$(printf 'First line\nsecond  line')" | sed -n 's/^name: //p')"
lead_dir="$tmp/state/$lead"
settings="$(tr '\0' '\n' < "$tmp/rex.log" | grep -a '^{"hooks"')"
prompt="$(tr '\0' '\n' < "$tmp/rex.log" | sed -n '/^Read .*SKILL.md and act/,$p')"
# Runs the command that the lead's session was given for the event.
hook() {
    local command; command="$(printf '%s' "$settings" | jq -r --arg e "$1" '.hooks[$e][0].hooks[0].command')"
    jq -nc --arg e "$1" --arg p "$2" --argjson active "${3:-false}" \
        '{hook_event_name: $e, prompt: $p, stop_hook_active: $active}' | sh -c "$command"
}
marked() { [ -e "$lead_dir/direct" ]; }
relayed="$(printf 'Use option B\nthen test')"
"$script" say "$lead" "$relayed" > /dev/null || fail "multi-line say"
for text in "$prompt" "[muse-task] say: $relayed" "$(printf '[muse-task] say: Use option B\r\n  then test ')" \
    '<task-notification> <task-id>x</task-id>' '<agent-message from="x"> done' '  '; do
    [ -z "$(hook UserPromptSubmit "$text")" ] || fail "prompt hook wrote output"
    if marked; then fail "not from asonas, but marked: $text"; fi
done
[ -z "$(hook Stop "")" ] || fail "asked for a record without a direct talk"

for text in 'Use option C' '<div>is broken' '[muse-task] say: never sent'; do
    hook UserPromptSubmit "$text"
    marked || fail "direct text not noticed: $text"
    "$script" ls --json | jq -e --arg n "$lead" '.[] | select(.name == $n) | .unrecorded_talk' > /dev/null || fail "ls hides the talk"
    [ -z "$(hook Stop "" true)" ] || fail "asked again within a stop hook's own turn"
    hook Stop "" | jq -e --arg n "$lead" '.decision == "block" and (.reason | contains($n))' > /dev/null || fail "no reminder: $text"
    for _ in 1 2 3; do [ -z "$(hook Stop "")" ] || fail "reminded more than once: $text"; done
    "$script" report "$lead" --doing "x" --talk none > /dev/null || fail "talk none"
    if marked; then fail "answer did not clear the mark"; fi
done
[ ! -e "$FAKE_NOTE" ] || fail "none was recorded"

# Recording works while the lead is taken, and the item's note tells the parent.
"$script" take "$lead" > /dev/null
"$script" inbox > /dev/null
hook UserPromptSubmit 'Use option C'
"$script" report "$lead" --doing "x" > /dev/null
marked || fail "a plain report cleared the mark"
"$script" report "$lead" --doing "x" --talk "$(printf 'C に決定\n理由')" > /dev/null || fail "record talk"
[ "$(cat "$FAKE_NOTE")" = "$(printf 'note\n--lead\n%s\nasonas と直接の会話（%s）: C に決定\n理由' "$lead" "$lead")" ] || fail "note arguments"
[ -z "$(hook Stop "")" ] || fail "asked after recording"
[ ! -e "$lead_dir/talk.md" ] || fail "recorded twice"
FAKE_NO_ITEM=1 "$script" report "$lead" --doing "x" --talk "D に決定" > /dev/null 2>&1 || fail "record without an item"
grep -q 'D に決定' "$lead_dir/talk.md" || fail "decision lost without an item"
[ "$("$script" inbox)" = "[muse-task] $lead talked with asonas: $lead_dir/talk.md" ] || fail "parent not told while taken"
for bad in '' "$(printf '1\n2\n3\n4')"; do
    if "$script" report "$lead" --doing "x" --talk "$bad" > /dev/null 2>&1; then fail "accepted talk: $bad"; fi
done
"$script" release "$lead" > /dev/null

# A confirmation in its tab stops a lead, and nobody sits in front of it.
confirm() {
    jq -nc '{hook_event_name: "Notification", notification_type: "permission_prompt", message: "Claude needs your permission to use Bash"}' \
        | sh -c "$(printf '%s' "$settings" | jq -r '.hooks.Notification[] | select(.matcher == "permission_prompt") | .hooks[0].command')"
}
"$script" inbox > /dev/null
[ -z "$(confirm)" ] || fail "the hook wrote output"
[ "$("$script" inbox)" = "[muse-task] $lead waits for a confirmation in its tab: Claude needs your permission to use Bash" ] || fail "parent not told that a lead is held up"
"$script" take "$lead" > /dev/null
confirm
[ -z "$("$script" inbox)" ] || fail "parent told although asonas works in the tab"
"$script" release "$lead" > /dev/null

# A failing hook never holds the lead up.
sh -c "$(printf '%s' "$settings" | jq -r '.hooks.Stop[0].hooks[0].command')" < /dev/null > "$tmp/out" || fail "hook failed on empty input"
[ ! -s "$tmp/out" ] || fail "hook wrote output on empty input"
hook UserPromptSubmit 'Use option E'
chmod 400 "$lead_dir/direct"
[ -z "$(hook Stop "")" ] || fail "asked although it could not remember asking"
command mv "$lead_dir" "$lead_dir.gone"
[ -z "$(hook Stop "")" ] || fail "hook spoke without a task folder"
command mv "$lead_dir.gone" "$lead_dir"
command rm -rf "$lead_dir"

run_body='RUN-RESULT-BODY'
out="$(FAKE_RESULT_BODY="$run_body" "$script" run widget "Run done")" \
    || fail "run done failed"
name_line="$(printf '%s\n' "$out" | grep -n '^name: lead-widget-' | cut -d: -f1)"
stop_line="$(printf '%s\n' "$out" | grep -n '^stopped:' | cut -d: -f1)"
body_line="$(printf '%s\n' "$out" | grep -n "^$run_body$" | cut -d: -f1)"
[ -n "$name_line" ] && [ -n "$stop_line" ] && [ -n "$body_line" ] || fail "run done output missing"
[ "$name_line" -lt "$stop_line" ] && [ "$stop_line" -lt "$body_line" ] || fail "run done output order"

out="$(FAKE_REX_STATE=blocked FAKE_REX_SCREEN="$dialog" FAKE_RESULT_BODY="$run_body" \
    "$script" run widget "Run blocked" 1)" || fail "run blocked failed"
printf '%s\n' "$out" | grep -q '^name: lead-widget-' || fail "run blocked name missing"
printf '%s\n' "$out" | grep -q '^blocked:' || fail "run blocked status missing"
if printf '%s\n' "$out" | grep -q "$run_body"; then fail "run blocked printed result"; fi

before="$(ls "$tmp/state" | wc -l)"
log_before="$(wc -l < "$tmp/rex.log")"
if FAKE_REX_NEW_FAIL=1 "$script" run widget "Run failure" 2> /dev/null; then
    fail "failed run reported success"
fi
[ "$(ls "$tmp/state" | wc -l)" = "$before" ] || fail "failed run left a task behind"
if tail -n "+$((log_before + 1))" "$tmp/rex.log" | tr '\0' '\t' | grep -Eq '^block[[:space:]]'; then
    fail "failed run asked for a status"
fi

out="$(FAKE_REX_STATE=working FAKE_RESULT_BODY="$run_body" "$script" run widget "Run timeout" 0)" || fail "run timeout failed"
printf '%s\n' "$out" | grep -q '^still working' || fail "run timeout status missing"
if printf '%s\n' "$out" | grep -q "$run_body"; then fail "run timeout printed result"; fi

# Freeze only the name timestamp; metadata dates still use the real date.
cat > "$tmp/bin/date" <<'EOF'
#!/bin/bash
if [ "$*" = +%m%d%H%M%S ]; then
    echo 0102030405
else
    exec /bin/date "$@"
fi
EOF
chmod +x "$tmp/bin/date"
export MUSE_TASK_STATE="$tmp/frozen-state"
first="$("$script" start widget "First task" | sed -n 's/^name: //p')"
second="$("$script" start widget "Second task" | sed -n 's/^name: //p')"
[ "$first" != "$second" ] || fail "same-second starts share a name"
for task in "$first" "$second"; do
    [ "${#task}" -le 29 ] || fail "lead name exceeds 29 characters: $task"
    [ -d "$MUSE_TASK_STATE/$task" ] || fail "missing task folder: $task"
done
grep -qx 'First task' "$MUSE_TASK_STATE/$first/task.md" || fail "first task overwritten"
grep -qx 'Second task' "$MUSE_TASK_STATE/$second/task.md" || fail "second task missing"
if FAKE_REX_NEW_FAIL=1 "$script" start widget "Third task" 2> /dev/null; then
    fail "failed same-second launch reported success"
fi
[ "$(ls "$MUSE_TASK_STATE" | wc -l | tr -d ' ')" = 2 ] || fail "failed same-second launch changed task folders"
grep -qx 'First task' "$MUSE_TASK_STATE/$first/task.md" || fail "failed launch removed first task"
grep -qx 'Second task' "$MUSE_TASK_STATE/$second/task.md" || fail "failed launch removed second task"

long_first="$("$script" start "$tmp/repos/github.com/acme/jellyfin-viewer.example" "x" | sed -n 's/^name: //p')"
long_second="$("$script" start "$tmp/repos/github.com/acme/jellyfin-viewer.example" "y" | sed -n 's/^name: //p')"
[ "$long_first" != "$long_second" ] || fail "long repo collision shares a name"
[[ "$long_second" == *-2 ]] || fail "long repo collision lacks suffix"
[ "$(( ${#long_second} + 3 ))" -le 32 ] || fail "suffixed coder name exceeds 32 characters"
# Notifications disclose only a safe status token and the result path, and
# wait in the inbox until the parent reads them.
export MUSE_TASK_STATE="$tmp/state"
result="$tmp/state/$name/result.md"
typed() { grep -a -c '^send' "$tmp/rex.log" || true; }
before="$(typed)"
told() { "$script" notify "$name" 2> /dev/null; "$script" inbox; }
printf 'status: needs-decision\n\nBODY-SECRET\n' > "$result"
[ "$(told)" = "[muse-task] $name finished: status=needs-decision result=$result" ] || fail "notify line"
[ -z "$("$script" inbox)" ] || fail "inbox kept lines that were read"
# The marker that agent-light watches moves only when lines were read, and
# failing to write it changes nothing for the parent.
[ -e "$tmp/state/inbox.read" ] || fail "reading the inbox left no marker"
command rm "$tmp/state/inbox.read"
[ -z "$("$script" inbox)" ] && [ ! -e "$tmp/state/inbox.read" ] || fail "an empty inbox left a marker"
ln -s "$tmp/missing/marker" "$tmp/state/inbox.read"
"$script" tell unmarked
[ "$("$script" inbox)" = unmarked ] || fail "an unwritable marker lost a line"
command rm "$tmp/state/inbox.read"
command rm "$result"
[ "$(told)" = "[muse-task] $name finished: status=unknown result=$result" ] || fail "missing result status"
for contents in 'no status line' 'status:   ' 'status: done BODY-SECRET'; do
    printf '%s\n' "$contents" > "$result"
    told | grep -q 'status=unknown result=' || fail "unsafe or absent status"
done
printf 'status:  blocked  \nstatus: done\n' > "$result"
told | grep -q 'status=blocked result=' || fail "first status trimmed"
[ "$(typed)" = "$before" ] || fail "a notice was typed into a pane"
for invalid in lead-unknown '../escape' $'lead-\ninjected'; do
    "$script" notify "$invalid" > /dev/null 2> "$tmp/warning" || fail "invalid task failed lead"
    grep -q 'muse-task: warning:' "$tmp/warning" || fail "invalid task warning missing"
done
[ -z "$("$script" inbox)" ] || fail "invalid task notified"

"$script" tell $'two\nlines' 2> /dev/null
[ "$("$script" inbox)" = "two lines" ] || fail "a notice must stay on one line"

# Only unread, identical lines coalesce. Ordinary tell keeps every notice.
[ "$("$script" inbox-pending)" = empty ] || fail "missing inbox not empty"
if "$script" inbox-pending --wait > /dev/null 2>&1; then fail "inbox-pending took arguments"; fi
"$script" tell '[yarukoto] patrol later' 2> /dev/null
"$script" tell --once $'[yarukoto]\npatrol' 2> /dev/null
"$script" tell 'hello' 2> /dev/null
"$script" tell --once $'[yarukoto]\rpatrol' 2> /dev/null
"$script" tell 'hello' 2> /dev/null
"$script" inbox-pending | grep -Eq '^pending [0-9]+$' || fail "unread inbox not pending"
[ "$("$script" inbox)" = $'[yarukoto] patrol later\n[yarukoto] patrol\nhello\nhello' ] || fail "tell --once changed the queue"
"$script" tell --once '[yarukoto] patrol' 2> /dev/null
[ "$("$script" inbox)" = '[yarukoto] patrol' ] || fail "read patrol suppressed the next one"

# Where there is no launchd, whoever waits also looks for new work.
mkdir -p "$tmp/linux"
printf '#!/bin/sh\necho Linux\n' > "$tmp/linux/uname"
printf '#!/bin/sh\necho "$*" >> "%s/patrols"; echo "[yarukoto] patrol" >> "$MUSE_TASK_STATE/inbox"\n' "$tmp" > "$tmp/linux/yarukoto"
chmod +x "$tmp/linux/uname" "$tmp/linux/yarukoto"
[ "$(PATH="$tmp/linux:$PATH" MUSE_TASK_YARUKOTO="$tmp/linux/yarukoto" "$script" inbox --wait)" = '[yarukoto] patrol' ] || fail "no patrol without launchd"
[ "$(cat "$tmp/patrols")" = patrol ] || fail "the patrol ran $(wc -l < "$tmp/patrols") times"
printf '#!/bin/sh\necho new > "$MUSE_TASK_STATE/inbox.reader"; echo hello >> "$MUSE_TASK_STATE/inbox"\n' > "$tmp/linux/yarukoto"
PATH="$tmp/linux:$PATH" MUSE_TASK_YARUKOTO="$tmp/linux/yarukoto" "$script" inbox --wait > /dev/null
[ "$("$script" inbox)" = hello ] || fail "a reader that was replaced during its patrol took the line"
# The parent of a machine that only helps hears of its tasks from nowhere else.
printf '#!/bin/sh\necho x >> "%s/failures"; exit 1\n' "$tmp" > "$tmp/linux/yarukoto"
PATH="$tmp/linux:$PATH" MUSE_TASK_YARUKOTO="$tmp/linux/yarukoto" MUSE_TASK_PATROL_SECONDS=0 "$script" inbox --wait > "$tmp/patrol-failed"
[ "$(wc -l < "$tmp/failures" | tr -d ' ')" = 3 ] || fail "the wait ended after $(wc -l < "$tmp/failures") failed patrols"
grep -q "$MUSE_TASK_STATE/patrol.log" "$tmp/patrol-failed" || fail "nobody hears that the patrol fails"
command rm "$tmp/state/inbox.reader"

"$script" inbox --wait > "$tmp/old-reader" & old=$!
until [ "$(cat "$tmp/state/inbox.reader" 2>/dev/null)" ]; do sleep 0.1; done
first="$(cat "$tmp/state/inbox.reader")"
[ "$("$script" inbox-pending)" = empty ] || fail "a waiting reader counted as an unread message"
[ "$(cat "$tmp/state/inbox.reader")" = "$first" ] || fail "inbox-pending replaced the reader"
"$script" inbox --wait > "$tmp/new-reader" & new=$!
until [ "$(cat "$tmp/state/inbox.reader")" != "$first" ]; do sleep 0.1; done
wait "$old"
"$script" tell "hello" 2> /dev/null
wait "$new"
[ "$(cat "$tmp/new-reader")" = hello ] || fail "waiting reader missed the line"
if grep -q hello "$tmp/old-reader"; then fail "a replaced reader took the line"; fi

# One pane is the parent; moving it away from a live one needs --force.
unset REX_BLOCK
if "$script" parent 2> /dev/null; then fail "parent without a claim"; fi
if "$script" parent --claim 2> /dev/null; then fail "claim outside Rex"; fi
[ "$(REX_BLOCK=block:p1 "$script" parent --claim)" = block:p1 ] || fail "claim"
if REX_BLOCK=block:p2 "$script" parent --claim 2> /dev/null; then fail "took over a live parent"; fi
if FAKE_REX_DOWN=1 REX_BLOCK=block:p2 "$script" parent --claim 2> /dev/null; then fail "took over without asking Rex"; fi
[ "$("$script" parent)" = block:p1 ] || fail "failed claim changed the parent"
FAKE_REX_STATE=gone REX_BLOCK=block:p2 "$script" parent --claim > /dev/null || fail "claim after the parent is gone"
REX_BLOCK=block:p1 "$script" parent --claim --force > /dev/null || fail "forced claim"
[ "$("$script" parent)" = block:p1 ] || fail "forced claim was not recorded"

if "$script" notify 2> /dev/null; then fail "notify accepted no arguments"; else
    [ "$?" = 2 ] || fail "notify usage exit code"
fi
if "$script" notify "$name" extra 2> /dev/null; then fail "notify accepted extra argument"; else
    [ "$?" = 2 ] || fail "notify extra argument exit code"
fi

# A lead reports what it is doing, and ls --json exposes it.
export MUSE_TASK_STATE="$tmp/report-state"
[ "$("$script" ls --json)" = "[]" ] || fail "ls --json without tasks"
task="$("$script" start widget "x" | sed -n 's/^name: //p')"
row() { "$script" ls --json | jq -e --arg name "$task" ".[0] | $1" > /dev/null; }
row '.name == $name and .state == "done" and .result == "no-result" and .taken == false
     and .doing == null and .needs == null and .updated_at == null' || fail "ls --json before a report"
"$script" report "$task" --doing $'reading the code\nand the tests' > /dev/null || fail "report"
row '.doing == "reading the code and the tests" and .needs == ""
     and (.updated_at | fromdateiso8601) > 0' || fail "report without needs"
"$script" report "$task" --doing "waiting" --needs "asonas: pick A or B" > /dev/null
row '.doing == "waiting" and .needs == "asonas: pick A or B"' || fail "report with needs"
if "$script" report "$task" --doing "   " 2> /dev/null; then fail "blank doing accepted"; fi
if "$script" report "$task" --needs "asonas: x" 2> /dev/null; then fail "report without doing accepted"; fi
row '.doing == "waiting"' || fail "rejected report changed the status"
for reason in ci review; do
    "$script" report "$task" --doing "waiting" --waiting "$reason" > /dev/null || fail "report waiting for $reason"
    row ".waiting == \"$reason\"" || fail "waiting for $reason not listed"
done
for bad in "" asonas; do
    if "$script" report "$task" --doing "x" --waiting "$bad" 2> /dev/null; then fail "accepted waiting: $bad"; fi
done
row '.doing == "waiting" and .waiting == "review"' || fail "rejected waiting changed the status"
"$script" report "$task" --doing "fixing" > /dev/null
row '.doing == "fixing" and .waiting == ""' || fail "a plain report kept the waiting mark"
for broken in '{broken' '' '[1]'; do
    printf '%s' "$broken" > "$MUSE_TASK_STATE/$task/status.json"
    row '.name == $name and .doing == null and .updated_at == null' || fail "corrupt status: $broken"
done

# Only a "gone" that Rex itself answered may reach readers of the listing.
FAKE_REX_STATE=gone row '.state == "gone"' || fail "missing pane"
FAKE_REX_STATE="" row '.state == "starting"' || fail "no report yet"
FAKE_REX_STATE="" FAKE_REX_EXIT='{"exit_code":1}' row '.state == "exited"' || fail "program ended before a report"
if FAKE_REX_DOWN=1 "$script" ls --json > /dev/null 2>&1; then
    fail "unreachable Rex listed leads"
fi

# A lead asonas is talking to directly is left alone until released.
dialog_env() { FAKE_REX_SCREEN="$dialog" "$@"; }
[ "$("$script" ls | cut -f5)" = - ] || fail "ls column before take"
"$script" take "$task" > /dev/null || fail "take"
"$script" take "$task" > /dev/null || fail "second take"
[ "$("$script" ls | cut -f5)" = taken ] || fail "ls column after take"
row '.taken == true' || fail "ls --json taken"
before="$(typed)"
log_before="$(wc -l < "$tmp/rex.log")"
for command in "say $task answer" "trust $task" "close $task"; do
    # shellcheck disable=SC2086
    if dialog_env "$script" $command 2> "$tmp/warning"; then fail "taken lead accepted $command"; fi
    grep -qF "muse-task release $task" "$tmp/warning" || fail "no release hint for $command"
done
"$script" notify "$task" > "$tmp/out" || fail "notify of a taken lead failed"
grep -q "taken" "$tmp/out" || fail "notify did not say the lead is taken"
[ -z "$("$script" inbox)" ] || fail "notified about a taken lead"
if FAKE_REX_DOWN=1 "$script" close "$task" 2> /dev/null; then
    fail "closed a taken lead while Rex was unreachable"
fi
[ "$(typed)" = "$before" ] || fail "typed into a taken lead"
if tail -n "+$((log_before + 1))" "$tmp/rex.log" | grep -a -q '^kill'; then
    fail "ended the session of a taken lead"
fi
"$script" release "$task" > /dev/null || fail "release"
"$script" release "$task" > /dev/null || fail "second release"
"$script" say "$task" "Use option C" > /dev/null || fail "say after release"
[ "$(typed)" = "$((before + 2))" ] || fail "say after release did not send"
"$script" take "$task" > /dev/null || fail "third take"
FAKE_REX_STATE=gone "$script" close "$task" > /dev/null || fail "close of a gone taken lead"
export MUSE_TASK_STATE="$tmp/tab-state"
mkdir -p "$MUSE_TASK_STATE"
echo block:parent > "$MUSE_TASK_STATE/parent"
: > "$tmp/rex.log"
out="$("$script" start --title $'  Read\ncode\t ' widget x)"
tab="$(printf '%s\n' "$out" | sed -n 's/^name: //p')"
[ "$(cat "$MUSE_TASK_STATE/$tab/title")" = 'Read code' ] || fail "normalized title"
tr '\0' ' ' < "$tmp/rex.log" > "$tmp/actual"
grep -q '^new leaders --window Read code ' "$tmp/actual" || fail "leaders not created"
grep -q 'claude --permission-mode auto -n Read code' "$tmp/actual" || fail "claude title"
if grep -q 'block:parent' "$tmp/actual"; then fail "start touched the parent"; fi
[ "$("$script" ls | cut -f6)" = 'Read code' ] || fail "title column"
"$script" ls --json | jq -e '.[0].title == "Read code"' > /dev/null || fail "JSON title"
"$script" report "$tab" --doing reading > /dev/null
"$script" notify "$tab"
"$script" inbox | grep -q "$tab finished" || fail "title changed identifier"
for args in blank missing; do
    if [ "$args" = blank ]; then
        if "$script" start widget x --title '   ' > /dev/null 2>&1; then fail "blank title"; fi
    else
        if "$script" start widget x --title > /dev/null 2>&1; then fail "missing title"; else
            [ "$?" = 2 ] || fail "missing title usage status"
        fi
    fi
done
before="$(find "$MUSE_TASK_STATE" -name meta | wc -l)"
: > "$tmp/rex.log"
one='{"sessions":[{"session_id":"session:l1","label":"leaders"}]}'
for code in 1 3; do
    if FAKE_SESSIONS="$one" FAKE_WINDOW_FAIL="$code" "$script" start widget x > /dev/null 2>&1; then fail "window failure $code accepted"; fi
done
two='{"sessions":[{"session_id":"session:l1","label":"leaders"},{"session_id":"session:l2","label":"leaders"}]}'
if FAKE_SESSIONS="$two" "$script" start widget x > /dev/null 2> "$tmp/err"; then fail "chose between two leaders sessions"; fi
grep -q 'session:l1 session:l2' "$tmp/err" || fail "duplicate sessions not named"
for broken in '' '{}' 'not json'; do
    if FAKE_SESSIONS="$broken" "$script" start widget x > /dev/null 2>&1; then fail "unusable session list accepted: $broken"; fi
done
if FAKE_REX_DOWN=1 "$script" start widget x > /dev/null 2>&1; then fail "started without a session list"; fi
if grep -a -q '^new' "$tmp/rex.log"; then fail "failed start made a session"; fi
[ "$(find "$MUSE_TASK_STATE" -name meta | wc -l)" = "$before" ] || fail "failed start left a folder"
"$script" start widget x > /dev/null || fail "start next to another lead"
if "$script" close "$tab" > /dev/null 2>&1; then fail "shared parent tab closed"; fi
export FAKE_RESOLVE='{"results":[{"query":"block:b9","status":"resolved","target":{"session_id":"session:moved","window_id":"window:moved"}},{"query":"window:w9","status":"not_found"}]}'
# Use a record without neighbors to isolate the moved tab.
command rm "$MUSE_TASK_STATE/parent"
for d in "$MUSE_TASK_STATE"/*/; do
    [ "$(basename "$d")" = "$tab" ] || command rm -rf "$d"
done
: > "$tmp/rex.log"
"$script" close "$tab" > /dev/null || fail "moved tab close"
tr '\0' ' ' < "$tmp/rex.log" | grep -q 'window close window:moved -s session:moved' || fail "current session not used"
if grep -a -q '^kill' "$tmp/rex.log"; then fail "tab lead killed session"; fi
unset FAKE_RESOLVE
FAKE_REX_STATE=working "$script" run widget x --title Run 0 | grep -q '^still working' || fail "run title and seconds"

export MUSE_TASK_STATE="$tmp/close-state"
mkdir -p "$MUSE_TASK_STATE/lead-fixture"
echo repo=fixture > "$MUSE_TASK_STATE/lead-fixture/meta"
record="$MUSE_TASK_STATE/lead-fixture/launch.json"
echo '{"window_id":"window:w9","block_ids":["block:b9"]}' > "$record"
export FAKE_RESOLVE='{"results":[{"query":"block:b9","status":"not_found"},{"query":"window:w9","status":"resolved","target":{"session_id":"session:current","window_id":"window:w9"}}]}'
: > "$tmp/rex.log"
"$script" close lead-fixture > /dev/null || fail "gone pane with surviving tab"
tr '\0' ' ' < "$tmp/rex.log" | grep -q 'window close window:w9 -s session:current' || fail "surviving tab not closed"
export FAKE_RESOLVE='{"results":[{"query":"block:b9","status":"resolved","target":{"session_id":"session:detached"}},{"query":"window:w9","status":"resolved","target":{"session_id":"session:current","window_id":"window:w9"}}]}'
: > "$tmp/rex.log"
"$script" close lead-fixture > /dev/null || fail "detached pane close"
tr '\0' ' ' < "$tmp/rex.log" | grep -q 'block close block:b9' || fail "detached pane left open"
for response in '{}' '{"results":[]}' '{"results":[{"query":"block:b9","status":"ambiguous"}]}'; do
    if FAKE_RESOLVE="$response" "$script" close lead-fixture > /dev/null 2>&1; then fail "unusable resolution accepted"; fi
done
unset FAKE_RESOLVE
echo '{"session_id":"session:s9","initial_windows":[{"window_id":"window:w9","block_ids":["block:b9"]}]}' > "$record"
: > "$tmp/rex.log"
FAKE_INSPECT='{"session_id":"session:s9","windows":[{}]}' "$script" close lead-fixture > /dev/null 2>&1 || fail "nonempty old session"
if FAKE_INSPECT='{}' "$script" close lead-fixture > /dev/null 2>&1; then fail "unusable inspection accepted"; fi
if grep -a -q '^kill' "$tmp/rex.log"; then fail "nonempty session killed"; fi
echo '{"address":"t5d"}' > "$record"
: > "$tmp/rex.log"
"$script" close lead-fixture > /dev/null || fail "Herdr record"
if [ -s "$tmp/rex.log" ]; then fail "Herdr record touched Rex"; fi
# Stateful Rex keeps moved windows and neighboring panes observable.
mkdir -p "$tmp/stateful-bin"
cat > "$tmp/stateful-bin/rex" <<'EOF'
#!/usr/bin/env ruby
require 'json'
file = ENV.fetch('REX_ROWS')
sessions_file = ENV.fetch('REX_SESSIONS')
rows = File.readlines(file, chomp: true).map(&:split)
sessions = File.readlines(sessions_file, chomp: true).to_h { |l| l.split(' ', 2) }
a = ARGV
opt = ->(flag) { i = a.index(flag); i && a[i + 1] }
case a[0, 2]
when ['session', 'ls']
  puts JSON.generate(sessions: sessions.map { |id, label| {session_id: id, label: label} })
  $stdout.flush
  sleep ENV['FAKE_LS_DELAY'].to_f
when ['window', 'new'], ['new', a[1]]
  id = File.read(ENV.fetch('REX_COUNTER')).to_i + 1
  File.write(ENV.fetch('REX_COUNTER'), id.to_s)
  if a[0] == 'window'
    session = opt.call('-s')
    exit 3 unless sessions.key?(session)
    abort 'new tab takes focus' unless a.include?('--focus=false')
  else
    session = "session:#{id}"
    sessions[session] = a[1]
  end
  window, block = "window:#{id}", "block:#{id}"
  rows << [session, window, block]
  record = {'window_id' => window, 'block_ids' => [block]}
  puts JSON.generate(a[0] == 'new' ? {'session_id' => session, 'initial_windows' => [record]} : record)
when ['api', 'call']
  puts JSON.generate(results: JSON.parse(a[3])['queries'].map { |q|
    r = rows.find { |row| row.include?(q) }
    r ? {query: q, status: 'resolved', target: {session_id: r[0], window_id: r[1], block_id: r[2]}} : {query: q, status: 'not_found'}
  })
when ['window', 'close']
  exit 3 unless rows.any? { |r| r[0] == opt.call('-s') && r[1] == a[2] }
  rows.reject! { |r| r[0] == opt.call('-s') && r[1] == a[2] }
when ['session', 'inspect']
  exit 3 unless sessions.key?(a[2])
  windows = rows.select { |r| r[0] == a[2] }.map { |r| {window_id: r[1]} }.uniq
  puts JSON.generate({session_id: a[2]}.merge(windows.empty? ? {} : {windows: windows}))
when ['kill', a[1]]
  sessions.delete(a[1])
  rows.reject! { |r| r[0] == a[1] }
when ['block', 'call']
  exit 3 unless rows.any? { |r| r[2] == opt.call('-b') }
  puts JSON.generate(records: [{state: 'done'}])
when ['send', a[1]], ['send-key', a[1]]
  exit 3 unless rows.any? { |r| r[2] == opt.call('-b') }
  File.open(ENV.fetch('FAKE_REX_LOG'), 'a') { |f| f.puts a.join(' ') }
else
  abort "unsupported fake call: #{a.inspect}"
end
File.write(file, rows.map { |r| r.join(' ') + "\n" }.join)
File.write(sessions_file, sessions.map { |s| s.join(' ') + "\n" }.join)
EOF
chmod +x "$tmp/stateful-bin/rex"
export PATH="$tmp/stateful-bin:$PATH" MUSE_TASK_STATE="$tmp/stateful-tasks"
export REX_ROWS="$tmp/rows" REX_SESSIONS="$tmp/sessions" REX_COUNTER="$tmp/counter"
mkdir -p "$MUSE_TASK_STATE"
echo 'session:parent window:parent block:parent' > "$REX_ROWS"
printf '%s\n' 'session:parent oyakata' 'session:near leaders-old' 'session:case Leaders' > "$REX_SESSIONS"
echo 0 > "$REX_COUNTER"
echo block:parent > "$MUSE_TASK_STATE/parent"
start_task() {
    local output
    output="$("$script" start widget x "$@")" || return $?
    printf '%s\n' "$output" | sed -n 's/^name: //p'
}
leaders() { grep -c ' leaders$' "$REX_SESSIONS" || true; }
# The first lead makes the session, the next ones join it.
first="$(start_task)"; second="$(start_task)"
printf '%s\n' 'session:parent window:parent block:parent' 'session:1 window:1 block:1' 'session:1 window:2 block:2' > "$tmp/expected"
cmp "$REX_ROWS" "$tmp/expected" || fail "leads are not together in leaders"
echo 'session:1 window:1 block:coder' >> "$REX_ROWS"
: > "$FAKE_REX_LOG"
"$script" say "$first" hello > /dev/null
grep -q 'send -s block:1 -b block:1 ' "$FAKE_REX_LOG" || fail "stateful say target"
[ "$(wc -l < "$FAKE_REX_LOG" | tr -d ' ')" = 2 ] || fail "stateful say touched neighbors"
"$script" close "$first" > /dev/null
printf '%s\n' 'session:parent window:parent block:parent' 'session:1 window:2 block:2' > "$tmp/expected"
cmp "$REX_ROWS" "$tmp/expected" || fail "close left wrong panes"
sed 's/session:1 window:2/session:moved window:2/' "$REX_ROWS" > "$tmp/moved"
command mv "$tmp/moved" "$REX_ROWS"
echo 'session:moved window:other block:other' >> "$REX_ROWS"
echo 'session:moved elsewhere' >> "$REX_SESSIONS"
"$script" close "$second" > /dev/null
grep -q 'window:other' "$REX_ROWS" || fail "moved neighbor removed"
if grep -q 'window:2' "$REX_ROWS"; then fail "moved window survived"; fi

# Closing the lead that made leaders, as the last one, leaves the empty
# session. The next start works whether it is still there or not, and needs no parent.
command rm "$MUSE_TASK_STATE/parent"
last="$(start_task)"
grep -q '^session:1 window:3 ' "$REX_ROWS" || fail "empty leaders not reused"
"$script" close "$last" > /dev/null
grep -q '^session:1 leaders$' "$REX_SESSIONS" || fail "close ended leaders"
sed '/ leaders$/d' "$REX_SESSIONS" > "$tmp/without"
command mv "$tmp/without" "$REX_SESSIONS"
maker="$(start_task)"
grep -q '^session:4 leaders$' "$REX_SESSIONS" || fail "leaders not made again"
"$script" close "$maker" > /dev/null
[ "$(leaders)" = 1 ] || fail "closing its maker ended leaders"

sed '/ leaders$/d' "$REX_SESSIONS" > "$tmp/without"
command mv "$tmp/without" "$REX_SESSIONS"
FAKE_LS_DELAY=0.5 start_task > "$tmp/one" & one=$!
FAKE_LS_DELAY=0.5 start_task > "$tmp/two" & two=$!
wait "$one" && wait "$two" || fail "simultaneous starts failed"
[ "$(leaders)" = 1 ] || fail "simultaneous starts made $(leaders) leaders sessions"
[ "$(grep -c '^session:5 ' "$REX_ROWS")" = 2 ] || fail "simultaneous leads are not together"
"$script" close "$(cat "$tmp/one")" > /dev/null
"$script" close "$(cat "$tmp/two")" > /dev/null

# Leads recorded with a session of their own can still be closed.
old_lead() {
    mkdir -p "$MUSE_TASK_STATE/lead-$1"
    echo repo=fixture > "$MUSE_TASK_STATE/lead-$1/meta"
    printf '{"session_id":"session:%s","initial_windows":[{"window_id":"window:%s","block_ids":["block:%s"]}]}\n' "$1" "$1" "$1" \
        > "$MUSE_TASK_STATE/lead-$1/launch.json"
    echo "session:$1 lead-$1" >> "$REX_SESSIONS"
    echo "$2 window:$1 block:$1" >> "$REX_ROWS"
}
old_lead own session:own
"$script" close lead-own > /dev/null
if grep -q 'session:own' "$REX_SESSIONS"; then fail "empty old session survived"; fi
old_lead gone session:parent
"$script" close lead-gone > /dev/null
if grep -q 'session:gone' "$REX_SESSIONS"; then fail "moved old empty session survived"; fi
grep -q 'block:parent' "$REX_ROWS" || fail "parent removed"
old_lead busy session:busy
echo 'session:busy window:parent2 block:parent2' >> "$REX_ROWS"
"$script" close lead-busy > /dev/null 2>&1
grep -q 'session:busy' "$REX_SESSIONS" || fail "occupied old session killed"

echo block:parent > "$MUSE_TASK_STATE/parent"
first="$(start_task)"; second="$(start_task)"
window_of() { jq -r .window_id "$MUSE_TASK_STATE/$1/launch.json"; }
sed "s/$(window_of "$second") /$(window_of "$first") /" "$REX_ROWS" > "$tmp/moved"
command mv "$tmp/moved" "$REX_ROWS"
command cp "$REX_ROWS" "$tmp/before"
if "$script" close "$first" > /dev/null 2>&1; then fail "shared lead window closed"; fi
cmp "$REX_ROWS" "$tmp/before" || fail "refused close changed panes"
for verb in start run; do
    if "$script" "$verb" > /dev/null 2>&1; then fail "empty $verb"; else
        [ "$?" = 2 ] || fail "empty $verb usage status"
    fi
done
japanese="$(printf 'あ%.0s' {1..50})"
LC_ALL=C start_task --title "$japanese" > /dev/null || fail "Japanese title"
too_long="$(printf 'あ%.0s' {1..129})"
if LC_ALL=C start_task --title "$too_long" > /dev/null 2>&1; then fail "long Japanese title"; fi
command rm "$MUSE_TASK_STATE/$first/launch.json"
"$script" close "$first" > /dev/null || fail "missing launch record"
printf 'synthetic inbox entry\n' > "$MUSE_TASK_STATE/inbox"
command cp "$MUSE_TASK_STATE/inbox" "$tmp/inbox-before"
for verb in inbox inbox-pending start say close tell; do
    if YARUKOTO_TALK=synthetic "$script" "$verb" > /dev/null 2>&1; then fail "talk allowed $verb"; fi
done
if YARUKOTO_TALK=synthetic "$script" inbox --wait > /dev/null 2>&1; then fail 'talk allowed inbox --wait'; fi
if YARUKOTO_TALK=synthetic "$script" tell --once text > /dev/null 2>&1; then fail 'talk allowed tell --once'; fi
if YARUKOTO_TALK=synthetic "$script" parent --claim > /dev/null 2>&1; then fail 'talk allowed parent --claim'; fi
cmp "$MUSE_TASK_STATE/inbox" "$tmp/inbox-before" || fail 'talk changed inbox'
YARUKOTO_TALK=synthetic "$script" parent > /dev/null || fail 'talk parent refused'
YARUKOTO_TALK=synthetic "$script" ls > /dev/null || fail 'talk ls refused'
for verb in result screen; do
    YARUKOTO_TALK=synthetic "$script" "$verb" "$second" > "$tmp/talk-output" 2>&1 || true
    if grep -q 'this pane only discusses' "$tmp/talk-output"; then fail "talk $verb refused by guard"; fi
done
echo ok
