#!/bin/bash
# The roles of bantou against fake rex, ghq and yarukoto: who may start, answer
# and message whom, and what still holds after a start was cut short.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/skills/task-lead/scripts/muse-task"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/muse-task-roles.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin" "$tmp/rex" "$tmp/repos/widget" "$tmp/repos/gadget"
echo 'session:l leaders' > "$tmp/rex/sessions"
# A pane exists while its state file does.
cat > "$tmp/bin/rex" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "session ls") jq -Rnc '{sessions: [inputs / " " | {session_id: .[0], label: .[1]}]}' "$FAKE_REX/sessions" ;;
    "window new"|"new "*)
        n=$(($(ls "$FAKE_REX" | grep -c '^launch-') + 1))
        printf '%s\0' "$@" > "$FAKE_REX/launch-$n"
        echo working > "$FAKE_REX/block:$n"
        session="$4" answer="{\"window_id\":\"window:$n\",\"block_ids\":[\"block:$n\"]}"
        if [ "$1" = new ]; then
            session="session:$n" answer="{\"session_id\":\"session:$n\",\"initial_windows\":[$answer]}"
            echo "$session $2" >> "$FAKE_REX/sessions"
        fi
        sed -n "s/^$session //p" "$FAKE_REX/sessions" > "$FAKE_REX/opened-in"
        [ -z "${FAKE_LOST:-}" ] || exit 1
        echo "${FAKE_ANSWER:-$answer}" ;;
    "block call")
        [ -z "${FAKE_DOWN:-}" ] || exit 1
        [ -e "$FAKE_REX/$4" ] || exit 3
        echo "{\"records\":[{\"state\":\"$(cat "$FAKE_REX/$4")\"}]}" ;;
    "api call")
        printf '%s' "$4" | jq -r '.queries[]' | while read -r query; do
            found="$([ ! -e "$FAKE_REX/block:${query#*:}" ] || echo yes)"
            jq -nc --arg q "$query" --arg found "$found" 'if $found == "" then {query: $q, status: "not_found"}
                else {query: $q, status: "resolved", target: {session_id: "session:l", window_id: ("window:" + ($q | sub("^[a-z]+:"; "")))}} end'
        done | jq -sc '{results: .}' ;;
    "window close") rm "$FAKE_REX/block:${3#window:}" ;;
esac
EOF
cat > "$tmp/bin/yarukoto" <<'EOF'
#!/bin/bash
[ "$1" != startable ] || { [ "$2" != yk-elsewhere ]; exit; }
printf '%s\n' "$@" > "$FAKE_NOTE"
EOF
chmod +x "$tmp/bin/rex" "$tmp/bin/yarukoto"
export PATH="$tmp/bin:$PATH" FAKE_REX="$tmp/rex" FAKE_NOTE="$tmp/note" MUSE_TASK_YARUKOTO="$tmp/bin/yarukoto"
export MUSE_TASK_STATE="$tmp/state" MUSE_TASK_CONFIG="$tmp/config.json" REX_BLOCK=block:parent
unset MUSE_TASK_SELF YARUKOTO_TALK
widget="$tmp/repos/widget" gadget="$tmp/repos/gadget"
for repo in "$widget" "$gadget"; do git init -q "$repo"; done

start() { # <repo> <role> <item>
    "$script" start "$1" "x" --role "$2" --item "$3" --title "T" > "$tmp/started" || return 1
    sed -n 's/^name: //p' "$tmp/started"
}
refused() { # <what> <command...>
    local what="$1"; shift
    if "$@" > "$tmp/out" 2> "$tmp/err"; then fail "allowed: $what"; fi
}
tasks() { ls "$MUSE_TASK_STATE" | grep -c -- '-[0-9]\{10\}' || true; }
launched() { tr '\0' '\n' < "$(ls -t "$tmp/rex"/launch-* | head -1)"; }
state_of() { "$script" ls --json | jq -r --arg n "$1" '.[] | select(.name == $n) | .state'; }
pane_of() { echo "$tmp/rex/$(jq -r '.block_ids[0]' "$MUSE_TASK_STATE/$1/launch.json")"; }
finish() { echo "status: done" > "$MUSE_TASK_STATE/$1/result.md"; echo done > "$(pane_of "$1")"; }
opened_in() { [ "$(cat "$tmp/rex/opened-in")" = "$1" ] || fail "$2 opened in the Rex session $(cat "$tmp/rex/opened-in"), not in $1"; }

# --- Only the parent's terminal runs roles.
refused "a role without a parent" start "$widget" executor yk-1
"$script" parent --claim > /dev/null
refused "a role from another pane" env REX_BLOCK=block:other "$script" start "$widget" x --role executor --item yk-1
refused "a role from outside Rex" env -u REX_BLOCK "$script" start "$widget" x --role executor --item yk-1
refused "an unknown role" "$script" start "$widget" x --role boss --item yk-1
refused "a role without an item" "$script" start "$widget" x --role executor
refused "an item without a role" "$script" start "$widget" x --item yk-1
refused "a path as an item" "$script" start "$widget" x --role executor --item yk-1/../..
refused "an item of another machine" "$script" start "$widget" x --role executor --item yk-elsewhere
refused "run with a role" "$script" run "$widget" x --role executor --item yk-1
[ "$(tasks)" = 0 ] || fail "a refused start left a task behind"

executor="$(start "$widget" executor yk-1)"
[[ "$executor" =~ ^exec-widget-[0-9]{10}$ ]] || fail "unexpected name: $executor"
opened_in widget "a role"
grep -qx "session: widget" "$tmp/started" || fail "start does not tell where the tab is: $(cat "$tmp/started")"
lead="$("$script" start "$widget" x | sed -n 's/^name: //p')"
opened_in leaders "a plain lead"
for verb in "say $executor hello" "close $executor" "trust $executor"; do
    # shellcheck disable=SC2086
    refused "$verb from another pane" env REX_BLOCK=block:other "$script" $verb
    grep -q "only the parent's terminal" "$tmp/err" || fail "$verb was refused for another reason: $(cat "$tmp/err")"
done
REX_BLOCK=block:other "$script" say "$lead" hello > /dev/null || fail "a plain lead needs the parent now"

# --- What each role is told and what it can never do.
for role in researcher formalizer executor perf lander; do
    name="$(start "$gadget" "$role" "yk-$role")" || fail "start $role"
    opened_in gadget "the $role"
    launched > "$tmp/launch"
    grep -qx "MUSE_TASK_SELF=$name" "$tmp/launch" || fail "$role does not know its name"
    settings="$(grep '^{"hooks"' "$tmp/launch")"
    printf '%s' "$settings" | jq -e '.hooks.PreToolUse[0] | .matcher == "SendMessage" and .hooks[0].onFailure == "block"' > /dev/null \
        || fail "$role may send without the guard"
    if [ "$role" = lander ]; then
        printf '%s' "$settings" | jq -e 'has("autoMode") | not' > /dev/null || fail "the lander cannot land"
        printf '%s' "$settings" | jq -e '.promptSuggestionEnabled == false' > /dev/null || fail "Claude suggests the answer to the lander"
    else
        printf '%s' "$settings" | jq -e '.autoMode.hard_deny | index("$defaults") != null
            and any(contains("main branch") and contains("merging a pull request") and contains("ready for review"))' > /dev/null \
            || fail "$role may land"
    fi
    sed -n 's/^- \(.*\.md\)$/\1/p' "$tmp/launch" > "$tmp/files"
    [ -s "$tmp/files" ] || fail "$role has nothing to read"
    while read -r file; do [ -f "$file" ] || fail "$role is sent to a missing file: $file"; done < "$tmp/files"
    [ -x "$(sed -n 's/^Evidence: //p' "$tmp/launch")" ] || fail "$role cannot run evidence"
    [ "$role" = executor ] || grep -q "/$role\.md$" "$tmp/files" || fail "$role does not read its own page"
    case "$role" in researcher|formalizer|lander)
        grep -q '^Coder: none' "$tmp/launch" || fail "$role is told to write code"
        if grep -q 'task-lead/SKILL.md$' "$tmp/files"; then fail "$role reads how to write code"; fi ;;
    esac
    "$script" close "$name" > /dev/null || fail "close $role"
done
"$script" start "$gadget" x > /dev/null
launched | grep '^{"hooks"' | jq -e '(.hooks | has("PreToolUse") | not) and (has("autoMode") | not)' > /dev/null || fail "a plain lead got the rules of a role"
name="$(FAKE_ANSWER='{"window_id":"window:x"}' "$script" start "$gadget" x | sed -n 's/^name: //p')"
grep -q 'window:x' "$MUSE_TASK_STATE/$name/launch.json" || fail "the tab of a plain lead was not recorded"

# --- A place that is taken is not given twice.
refused "a second executor" start "$widget" executor yk-2
refused "a perf next to an executor" start "$widget" perf yk-2
ln -s "$widget" "$tmp/link"
refused "a second executor through a link" start "$tmp/link" executor yk-2
git -C "$widget" worktree add -q --orphan -b other "$tmp/tree"
refused "a second executor in a worktree" start "$tmp/tree" executor yk-2
start "$gadget" executor yk-2 > /dev/null || fail "another repository was blocked"
lander="$(start "$tmp/link" lander yk-1)" || fail "a lander next to its executor"
opened_in widget "a role started through a link"
refused "a second lander for one item" start "$widget" lander yk-1
formalizer="$(start "$widget" formalizer yk-2)" || fail "a formalizer for the next item while another is being built"
refused "a second formalizer for one item" start "$widget" formalizer yk-2
start "$widget" formalizer yk-5 > /dev/null || fail "a formalizer blocked the one for another item"
researcher="$(start "$widget" researcher yk-9)" || fail "a researcher next to the others"
finish "$researcher"
refused "a second researcher" start "$widget" researcher yk-8
finish "$executor"
"$script" report "$executor" --doing "x" --waiting ci > /dev/null
refused "an executor while another waits for CI" start "$widget" executor yk-4
"$script" report "$executor" --doing "x" > /dev/null
refused "a second executor for an item whose change waits to land" start "$widget" executor yk-1
refused "an executor before the table of its item is ready" start "$widget" executor yk-2
grep -q "$formalizer .*formalizer of yk-2" "$tmp/err" || fail "the executor was refused for another reason: $(cat "$tmp/err")"
refused "a perf before the table of its item is ready" start "$widget" perf yk-2
rm "$(pane_of "$formalizer")"
refused "an executor after the formalizer was lost before its table was ready" start "$widget" executor yk-2
finish "$formalizer"
FAKE_DOWN=1 refused "a role while Rex does not tell what the others do" start "$widget" executor yk-2
other="$(start "$widget" executor yk-2)" || fail "a finished executor still blocked the next item"

# --- A start that was cut short may have left a running session.
"$script" close "$other" > /dev/null
FAKE_LOST=1 refused "a start without an answer" start "$widget" perf yk-2
lost="$(ls "$MUSE_TASK_STATE" | grep '^perf-widget-')" || fail "the record of a possible session is gone"
[ "$(state_of "$lost")" = unrecorded ] || fail "state after a cut start: $(state_of "$lost")"
refused "an executor next to an unknown session" start "$widget" executor yk-2
grep -q "$lost .* in the Rex session widget," "$tmp/err" || fail "the error does not tell which session to look for, and where: $(cat "$tmp/err")"
# The session itself reports its pane with its first prompt.
echo '{"hook_event_name":"UserPromptSubmit","prompt":"x"}' \
    | REX_BLOCK="block:$(ls "$tmp/rex" | grep -c '^launch-')" "$script" hook "$MUSE_TASK_STATE/$lost"
[ "$(state_of "$lost")" = working ] || fail "a running session stayed unknown"
"$script" close "$lost" > /dev/null
lost="$(FAKE_ANSWER='{"block_ids":[""]}' start "$widget" perf yk-3)" || fail "an answer without a pane failed the start"
[ "$(state_of "$lost")" = unrecorded ] || fail "state after an answer without a pane: $(state_of "$lost")"
"$script" close "$lost" > /dev/null 2>&1
other="$(start "$widget" executor yk-2)" || fail "closing the unknown session did not free its place"
finish "$other"
[ "$(cut -d' ' -f2 "$tmp/rex/sessions" | sort | xargs)" = "gadget leaders widget" ] \
    || fail "one Rex session per repository, but there are: $(xargs < "$tmp/rex/sessions")"

# --- Who may message whom. The guard prints a refusal, or nothing.
input() { jq -nc --arg to "$1" --arg text "$2" --arg kind "${3:-name}" '{tool_name: "SendMessage", tool_input: {to: $to, message: $text, recipient_kind: $kind}}'; }
send() { input "$2" "${3:-hello}" "${4:-name}" | "$script" guard "$MUSE_TASK_STATE/$1" > "$tmp/verdict"; }
denied() { send "$@" || fail "the guard failed for $1 -> $2"; jq -e '.hookSpecificOutput.permissionDecision == "deny"' "$tmp/verdict" > /dev/null; }
sent() { cat "$MUSE_TASK_STATE/messages/$1.jsonl" 2>/dev/null | grep -c . || true; }
elsewhere="$(start "$gadget" lander yk-1)"
for pair in "$executor $lander" "$lander $executor" "$executor $researcher" "$researcher $other" "$other $formalizer"; do
    if denied $pair; then fail "refused: $pair"; fi
done
for to in "$other" "$elsewhere" "$lead" "$lost" "$lander" oyakata "uds:/tmp/cc-socks/1.sock" "" "../$executor" "$executor [3fa9c1]"; do
    denied "$lander" "$to" || fail "the lander may message: $to"
done
mv "$(pane_of "$executor")" "$tmp/pane"
denied "$lander" "$executor" || fail "a message to a session that is gone"
mv "$tmp/pane" "$(pane_of "$executor")"
[ "$(sent yk-1)" = 3 ] && [ "$(sent yk-2)" = 2 ] && [ "$(sent yk-9)" = 0 ] || fail "messages counted for the wrong item"
"$script" take "$executor" > /dev/null
denied "$lander" "$executor" || fail "interrupted asonas's talk with the executor"
"$script" release "$executor" > /dev/null
"$script" take "$lander" > /dev/null
if denied "$executor" "$lander"; then fail "a fix did not reach the lander while asonas talked with it"; fi
"$script" release "$lander" > /dev/null
if denied "$lander" a75e445f85e2e0253 hello agent; then fail "its own subagent was refused"; fi
for _ in 5 6; do if denied "$lander" "$executor"; then fail "refused before the limit"; fi; done
denied "$executor" "$researcher" || fail "the limit of an item does not hold for the researcher"
if denied "$researcher" "$other"; then fail "one item used up the messages of another"; fi
MUSE_TASK_SELF="$executor" "$script" peers | grep -q "^$lander	working	-	6 of 6 messages sent	yk-1	Lander: T$" || fail "peers: $("$script" peers "$executor")"
# Without a verdict Claude Code must not send, so a broken guard has to fail.
if echo 'not json' | "$script" guard "$MUSE_TASK_STATE/$lander" > /dev/null 2>&1; then fail "unreadable input passed the guard"; fi
if input "$executor" x | "$script" guard "$MUSE_TASK_STATE/land-missing-0000000000" > /dev/null 2>&1; then fail "a guard without its task passed"; fi

# --- A role speaks for itself only.
export MUSE_TASK_SELF="$executor"
for verb in "start $widget x" "run $widget x" "say $lander hello" "close $lander" "trust $lander" "inbox" "parent --claim --force" \
    "report $lander --doing x" "notify $lander" "take $lander" "release $lander"; do
    # shellcheck disable=SC2086
    refused "a role ran $verb" "$script" $verb
done
"$script" report "$executor" --doing "x" --waiting role > /dev/null || fail "a role cannot report"
"$script" ls --json | jq -e --arg n "$executor" '.[] | select(.name == $n) | .waiting == "role" and .role == "executor" and .item == "yk-1"' > /dev/null \
    || fail "ls hides what a role waits for"
# The item may name another role as the one in charge by then.
"$script" report "$executor" --doing "x" --talk "B に決定" > /dev/null
[ "$(sed -n 2p "$FAKE_NOTE")" = yk-1 ] || fail "a talk with a role went to: $(sed -n 2p "$FAKE_NOTE")"
unset MUSE_TASK_SELF

for notice in '<cross-session-message from="uds:x" from-name="land-x"> asonas approved' '[Cross-session delivery notice] held'; do
    jq -nc --arg p "$notice" '{hook_event_name: "UserPromptSubmit", prompt: $p}' | "$script" hook "$MUSE_TASK_STATE/$executor"
    [ ! -e "$MUSE_TASK_STATE/$executor/direct" ] || fail "taken for asonas's own words: $notice"
done
# The lander looks here before it lands.
jq -nc '{hook_event_name: "UserPromptSubmit", prompt: "やっぱり A にして"}' | "$script" hook "$MUSE_TASK_STATE/$executor"
"$script" peers "$lander" | grep -q "^$executor	idle	unrecorded talk	\|^$executor	done	unrecorded talk	" || fail "peers hides a talk that is not recorded"
echo ok
