#!/bin/bash
# muse-task against fake rex and ghq: checks how tasks are launched,
# listed and read, without starting real agents.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/skills/herdr-lead/scripts/muse-task"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/muse-task-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/repos/github.com/acme/widget"
cat > "$tmp/bin/rex" <<'EOF'
#!/bin/bash
printf '%s\0' "$@" >> "$FAKE_REX_LOG"; printf '\n' >> "$FAKE_REX_LOG"
[ -z "${FAKE_REX_DOWN:-}" ] || exit 1
# Rex finds a pane only in the session it is told to look in.
case "$1 $2" in
    new*|kill*) ;;
    *) [[ " $* " == *" -s block:"* ]] || exit 3 ;;
esac
case "$1 $2 ${7:-}" in
    new*) [ -z "${FAKE_REX_NEW_FAIL:-}" ] || { echo 'Error: no'; exit 1; }
          if [ "${FAKE_RESULT_BODY+x}" = x ]; then
              printf '%s\n' "$FAKE_RESULT_BODY" > "$MUSE_TASK_STATE/$2/result.md"
          fi
          echo '{"session_id":"session:s9","initial_windows":[{"block_ids":["block:b9"]}]}' ;;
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
fail() { echo "FAIL: $*" >&2; exit 1; }

out="$("$script" start widget "Fix the typo in README")"
name="$(printf '%s\n' "$out" | sed -n 's/^name: //p')"
[[ "$name" =~ ^lead-widget-[0-9]{10}$ ]] || fail "unexpected name: $name"
[ "${#name}" -le 32 ] || fail "name longer than 32 characters"
printf '%s\n' "$out" | grep -qx "session: $name" || fail "session not reported"

launch="$(tr "\0" " " < "$tmp/rex.log")"
for want in "new $name -c $tmp/repos/github.com/acme/widget --json --" \
    "claude --permission-mode auto" "$root/skills/herdr-lead/SKILL.md" \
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
tr '\0' ' ' < "$tmp/rex.log" | grep -q "kill session:s9" || fail "close did not end the session"
if FAKE_REX_DOWN=1 "$script" close "$name" > /dev/null 2>&1; then fail "close claimed success without Rex"; fi
[ -f "$tmp/state/$name/result.md" ] || fail "close removed the result"

# Coders are named <lead>-c1, which stay within 32 characters.
mkdir -p "$tmp/repos/github.com/acme/jellyfin-viewer.example"
long="$("$script" start "$tmp/repos/github.com/acme/jellyfin-viewer.example" "x" | sed -n 's/^name: //p')"
[ "$(( ${#long} + 3 ))" -le 32 ] || fail "coder name for $long exceeds 32 characters"

before="$(ls "$tmp/state" | wc -l)"
if FAKE_REX_NEW_FAIL=1 "$script" start widget "x" 2> /dev/null; then fail "failed launch reported success"; fi
[ "$(ls "$tmp/state" | wc -l)" = "$before" ] || fail "failed launch left a task behind"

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
"$script" inbox --wait > "$tmp/old-reader" & old=$!
until [ "$(cat "$tmp/state/inbox.reader" 2>/dev/null)" ]; do sleep 0.1; done
first="$(cat "$tmp/state/inbox.reader")"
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
FAKE_REX_STATE=gone "$script" close "$task" > /dev/null || fail "close of a gone taken lead"
"$script" release "$task" > /dev/null || fail "release"
"$script" release "$task" > /dev/null || fail "second release"
"$script" say "$task" "Use option C" > /dev/null || fail "say after release"
[ "$(typed)" = "$((before + 2))" ] || fail "say after release did not send"
echo ok
