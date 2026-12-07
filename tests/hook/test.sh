#!/bin/bash
# Tests hook/talk (Stop, PostToolUse progress, UserPromptSubmit) and hook/voicectl against a
# fixture transcript, in a throwaway HOME. No Claude, no app needed.  Run: bash tests/hook/test.sh
cd "$(dirname "$0")/../.." || exit 1
ROOT="$PWD"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
STATE="$HOME/.claude/tts/state"
TALK="$ROOT/hook/talk"
SID="sess-1"
T="$TMP/transcript.jsonl"
fail=0

ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; fail=1; }
check() { if eval "$2"; then ok "$1"; else bad "$1  [$2]"; fi; }

payload() { jq -nc --arg s "$SID" --arg t "$T" --arg c "/work/proj" --arg p "${1:-}" --arg m "${2:-}" \
  '{session_id: $s, transcript_path: $t, cwd: $c} + (if $p != "" then {prompt: $p} else {} end)
   + (if $m != "" then {last_assistant_message: $m} else {} end)'; }

line_user()   { jq -nc --arg t "$1" '{type:"user", message:{role:"user", content:$t}}'; }
line_result() { jq -nc '{type:"user", message:{role:"user", content:[{type:"tool_result", tool_use_id:"x", content:"ok"}]}}'; }
line_think()  { jq -nc --arg id "$1" '{type:"assistant", message:{id:$id, role:"assistant", content:[{type:"thinking", thinking:"hmm"}], stop_reason:"tool_use"}}'; }
line_text()   { jq -nc --arg id "$1" --arg t "$2" --arg r "${3:-tool_use}" '{type:"assistant", message:{id:$id, role:"assistant", content:[{type:"text", text:$t}], stop_reason:$r}}'; }
line_tool()   { jq -nc --arg id "$1" '{type:"assistant", message:{id:$id, role:"assistant", content:[{type:"tool_use", id:"tu", name:"Read", input:{}}], stop_reason:"tool_use"}}'; }
line_side()   { jq -nc '{type:"assistant", isSidechain:true, message:{id:"s", role:"assistant", content:[{type:"text", text:"sidechain chatter"}]}}'; }

notes() { ls "$STATE/progress/$SID" 2>/dev/null | grep -c '\.txt$'; }
cmds()  { ls "$STATE/commands" 2>/dev/null | grep -c '\.cmd$'; }
lastcmd() { cat "$STATE/commands/$(ls "$STATE/commands" | grep '\.cmd$' | sort | tail -1)"; }

echo "progress"
{ line_user "fix the bug"; line_think m1; line_text m1 "I will look at the files."; line_tool m1; line_result; } > "$T"
payload | "$TALK" progress
check "off by default: no notes"            '[ "$(notes)" = 0 ]'
mkdir -p "$STATE" && touch "$STATE/progress-enabled"
payload | "$TALK" progress
check "first tool call: 1 note"             '[ "$(notes)" = 1 ]'
check "note text"                           'grep -q "I will look at the files." "$STATE/progress/$SID/"*.txt'
payload | "$TALK" progress
check "same call again: no duplicate"       '[ "$(notes)" = 1 ]'
{ line_side; line_text m2 "Found the bug in the parser."; line_tool m2; line_result; } >> "$T"
payload | "$TALK" progress
check "second tool call: 2 notes"           '[ "$(notes)" = 2 ]'
check "sidechain text ignored"              '! grep -rq "sidechain chatter" "$STATE/progress/$SID"'
line_text m3 "All done. Fixed." end_turn >> "$T"
payload | "$TALK" progress
check "final reply is not progress"         '[ "$(notes)" = 2 ]'
check "meta written for the app"            '[ "$(jq -r .project "$STATE/replies/$SID.json")" = proj ]'

echo "stop"
payload "" "All done. Fixed." | "$TALK" hook
check "reply saved"                         'grep -q "All done" "$STATE/replies/$SID.txt"'
check "mark cleared at Stop"                '[ ! -f "$STATE/progress/$SID.mark" ]'
check "notes kept after Stop"               '[ "$(notes)" = 2 ]'

echo "next turn wipes old notes"
{ line_user "now the tests"; line_text n1 "Running the tests now."; line_tool n1; line_result; } >> "$T"
payload | "$TALK" progress
check "only the new turn's note"            '[ "$(notes)" = 1 ] && grep -q "Running the tests" "$STATE/progress/$SID/"*.txt'

echo "summary hand-off"
before=$(cat "$STATE/replies/$SID.txt")
out=$("$ROOT/hook/voicectl" summary-prep --sid "$SID")
check "summary-prep marks the session"      '[ -f "$STATE/pending-summary/$SID" ]'
payload "" "I fixed the parser bug and the tests pass." | "$TALK" hook
check "summary goes to inbox"               'grep -q "parser bug" "$STATE/inbox/summary-$SID.txt"'
check "summary command queued"              '[ "$(lastcmd)" = "summary $SID" ]'
check "saved reply untouched"               '[ "$(cat "$STATE/replies/$SID.txt")" = "$before" ]'
check "flag consumed"                       '[ ! -f "$STATE/pending-summary/$SID" ]'
"$ROOT/hook/voicectl" summary-prep --sid "$SID" >/dev/null
payload "just a normal question" | "$TALK" prompt
check "a normal prompt clears a stale summary marker" '[ ! -f "$STATE/pending-summary/$SID" ]'
"$ROOT/hook/voicectl" summary-prep --sid "$SID" >/dev/null
payload "/summarize-for-voice" | "$TALK" prompt
check "the summary command itself keeps its marker"  '[ -f "$STATE/pending-summary/$SID" ]'
rm -f "$STATE/pending-summary/$SID"
payload "" "A normal reply again." | "$TALK" hook
check "next reply is a normal reply"        'grep -q "normal reply" "$STATE/replies/$SID.txt"'

echo "prompt hook / voicectl"
rm -rf "$STATE/commands"
r=$(payload "/voice back 3" | "$TALK" prompt)
check "/voice back 3 blocks the prompt"     '[ "$(jq -r .decision <<<"$r")" = block ]'
check "does not store the prompt"           '[ "$(jq -r .hookSpecificOutput.suppressOriginalPrompt <<<"$r")" = true ]'
check "command written with session"        '[ "$(lastcmd)" = "back 3 --sid $SID" ]'
r=$(payload "voice pause" | "$TALK" prompt)
check "plain 'voice pause' works"           '[ "$(jq -r .decision <<<"$r")" = block ] && [ "$(lastcmd)" = "pause --sid $SID" ]'
n=$(cmds)
r=$(payload "voice recognition is a cool feature" | "$TALK" prompt)
check "ordinary sentence passes through"    '[ -z "$r" ] && [ "$(cmds)" = "$n" ]'
r=$(payload "voice" | "$TALK" prompt)
check "bare 'voice' passes through"         '[ -z "$r" ]'
r=$(payload "/voice sing" | "$TALK" prompt)
check "/voice nonsense is blocked, no cmd"  '[ "$(jq -r .decision <<<"$r")" = block ] && [ "$(cmds)" = "$n" ]'
r=$(payload "/voice start" | "$TALK" prompt)
check "start = play"                        '[ "$(lastcmd)" = "play full --sid $SID" ]'
payload "/voice go back 3" | "$TALK" prompt >/dev/null
check "'go back' is not a command (no cmd)" '[ "$(lastcmd)" = "play full --sid $SID" ]'
"$ROOT/hook/voicectl" fwd 12 >/dev/null; check "fwd 12"  '[ "$(lastcmd)" = "fwd 12" ]'
"$ROOT/hook/voicectl" auto on >/dev/null; check "auto on" '[ "$(lastcmd)" = "auto on" ]'
"$ROOT/hook/voicectl" speed 1.25 >/dev/null; check "speed" '[ "$(lastcmd)" = "speed 1.25" ]'
"$ROOT/hook/voicectl" "back" "2" >/dev/null; check "separate args" '[ "$(lastcmd)" = "back 2" ]'
"$ROOT/hook/voicectl" back x >/dev/null; check "bad number rejected" '[ "$(lastcmd)" = "back 2" ]'
r=$("$ROOT/hook/voicectl" status); check "status without app" 'grep -q "has not reported" <<<"$r"'
echo '{"state":"playing","reply":"proj","line":3,"lines":9,"autoAll":true,"readProgress":false,"rate":1.2,"summaryLanguage":"Romanian"}' > "$STATE/status.json"
r=$("$ROOT/hook/voicectl" status); check "status text" 'grep -q "playing" <<<"$r" && grep -q "auto on" <<<"$r"'
r=$("$ROOT/hook/voicectl" summary-prep --sid "$SID"); check "language hint" 'grep -q Romanian <<<"$r"'

# ───────────────────────── talk wait: the voice-answer waiter ─────────────────────────
# The waiter is a Stop hook registered with asyncRewake: it ends with exit 2 and the answer on stderr.
# Short poll, and this shell stands in for the claude process it belongs to.
echo "voice-answer waiter"
W="$TMP/w"; mkdir -p "$W"
FLAG="$STATE/talkback-enabled"
arm() {   # arm <name> [VAR=value ...]: start a waiter in the background; its exit code lands in $W/<name>.rc
  local name="$1"; shift
  ( payload | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_VOICE_WAIT_POLL=0.1 CLAUDE_VOICE_WAIT_PARENT=$$ "$@" \
      "$TALK" wait >"$W/$name.out" 2>"$W/$name.err"; echo $? >"$W/$name.rc" ) &
}
until_() { local i; for i in $(seq 1 80); do eval "$1" && return 0; sleep 0.1; done; return 1; }
rc()    { cat "$W/$1.rc" 2>/dev/null; }
armed() { [ -f "$STATE/waiting/$SID.json" ]; }
say()   { mkdir -p "$STATE/reply-in"; printf '%s' "$1" > "$STATE/reply-in/.$SID.t" && mv "$STATE/reply-in/.$SID.t" "$STATE/reply-in/$SID.txt"; }
settle() { sleep 0.4; }

rm -f "$FLAG"
payload | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" wait; r=$?
check "off in the app: exits at once, nothing armed"  '[ $r = 0 ] && ! armed'
touch "$FLAG"
payload | env CLAUDE_CODE_SESSION_ATTENDED=0 "$TALK" wait; r=$?
check "claude -p (not attended): never waits"          '[ $r = 0 ] && ! armed'
payload | env -u CLAUDE_CODE_SESSION_ATTENDED "$TALK" wait; r=$?
check "no attended marker: never waits"                '[ $r = 0 ] && ! armed'
touch -t 202001010000 "$FLAG"
payload | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" wait; r=$?
check "app not heard from (stale flag): not armed"     '[ $r = 0 ] && ! armed'
payload | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_VOICE_SUMMARY=1 "$TALK" wait; r=$?
check "the app's own claude calls never arm"           '[ $r = 0 ] && ! armed'

touch "$FLAG"
arm a1
until_ armed; check "armed: waiting file with token"   'armed && jq -e ".sid == \"$SID\" and (.token | length > 0)" "$STATE/waiting/$SID.json" >/dev/null'
say 'Yes, go ahead and use $(touch '"$TMP"'/pwned) with `id` and "quotes" — și diacritice'$'\033''[31m red'
until_ '[ -n "$(rc a1)" ]'
check "answer: exit 2"                                 '[ "$(rc a1)" = 2 ]'
check "answer on stderr, literally"                    'grep -qF "go ahead and use \$(touch" "$W/a1.err" && grep -qF "și diacritice" "$W/a1.err" && grep -qF "\`id\`" "$W/a1.err"'
check "framed as the user, not an error"               'grep -q "not an error" "$W/a1.err" && grep -q "voice reply" "$W/a1.err"'
check "the user's words come first"                    'head -1 "$W/a1.err" | grep -q "^🎤 Yes, go ahead"'
check "nothing evaluated"                            '[ ! -e "$TMP/pwned" ]'
check "no control characters"                          '! grep -q "$(printf "\033")" "$W/a1.err"'
check "answer consumed, waiter disarmed"               '[ ! -f "$STATE/reply-in/$SID.txt" ] && ! armed'
check "voice mode off: no voice-answer marker"         '[ ! -e "$STATE/voice-mode/$SID.answered" ]'

arm a2; until_ armed
say '   '
settle
check "blank answer is ignored, still waiting"         '[ -z "$(rc a2)" ] && armed'
say 'second answer'
until_ '[ -n "$(rc a2)" ]'
check "then a real one is delivered"                   '[ "$(rc a2)" = 2 ] && grep -q "second answer" "$W/a2.err"'

arm a3; until_ armed
payload "/voice pause" | "$TALK" prompt >/dev/null
settle
check "/voice command does not cancel"                 '[ -z "$(rc a3)" ] && armed'
payload "now please run the tests" | "$TALK" prompt
until_ '[ -n "$(rc a3)" ]'
check "a typed prompt cancels: exit 0, silent"         '[ "$(rc a3)" = 0 ] && [ ! -s "$W/a3.err" ] && ! armed'

arm a4; until_ armed
first=$(jq -r .token "$STATE/waiting/$SID.json")
arm a5; until_ 'armed && [ "$(jq -r .token "$STATE/waiting/$SID.json")" != "$first" ]'
until_ '[ -n "$(rc a4)" ]'
check "a newer Stop supersedes the older waiter"       '[ "$(rc a4)" = 0 ] && [ ! -s "$W/a4.err" ] && armed'
say 'only once'
until_ '[ -n "$(rc a5)" ]'
check "the newer one delivers, exactly once"           '[ "$(rc a5)" = 2 ] && [ "$(cat "$W"/a?.err | grep -c "only once")" = 1 ]'

say 'left over from a waiter that is gone'
arm a6
until_ armed; settle
check "a leftover answer is dropped, not delivered"    '[ -z "$(rc a6)" ] && [ ! -f "$STATE/reply-in/$SID.txt" ]'
payload "typed" | "$TALK" prompt
until_ '[ -n "$(rc a6)" ]'

arm a7 CLAUDE_VOICE_WAIT_MAX=1
until_ '[ -n "$(rc a7)" ]'
check "waits no longer than its limit"                 '[ "$(rc a7)" = 0 ] && ! armed'

dead=$(sh -c 'echo $$')
arm a8 CLAUDE_VOICE_WAIT_PARENT=$dead
until_ '[ -n "$(rc a8)" ]'
check "the claude process is gone: stops waiting"      '[ "$(rc a8)" = 0 ] && ! armed'

stop_active=$(jq -nc --arg s "$SID" '{session_id: $s, stop_hook_active: true}')
( echo "$stop_active" | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_VOICE_WAIT_POLL=0.1 CLAUDE_VOICE_WAIT_PARENT=$$ \
    "$TALK" wait >"$W/a9.out" 2>"$W/a9.err"; echo $? >"$W/a9.rc" ) &
until_ armed; check "stop_hook_active still arms (the loop must repeat)" 'armed'
say 'round two'
until_ '[ -n "$(rc a9)" ]'
check "and delivers"                                   '[ "$(rc a9)" = 2 ]'
wait

# ───────────────────────── voice mode ─────────────────────────
# A spoken summary after each long reply (the session writes it, asked by the Stop hook), short replies
# read as they are, question dialogs turned into questions in the reply, the waiter listening only after
# the summary.
echo "voice mode"
VM="$STATE/voice-mode"
LONG="I merged the pull request and the tests pass. $(printf 'detail %.0s' $(seq 1 80))Should I start the next one?"
SHORT="Merged. Next one?"
stop()  { env -u CLAUDE_CODE_SESSION_ATTENDED "$TALK" hook; }            # no talk back unless a test says so
cont()  { jq -c '. + {stop_hook_active: true}'; }                        # a Stop that follows a hook's block
field() { jq -r "$1 // empty" <<<"$2"; }
echo '{"state":"idle","autoAll":false,"summaryLanguage":"Romanian"}' > "$STATE/status.json"
rm -rf "$STATE/commands" "$STATE/inbox" "$STATE/pending-summary" "$STATE/waiting"

"$ROOT/hook/voicectl" on >/dev/null
check "on without a session: nothing switched"         '[ ! -e "$VM/$SID" ]'
r=$(payload "/voice on" | "$TALK" prompt)
check "/voice on: answered without the model"          '[ "$(field .decision "$r")" = block ] && grep -q "voice mode on" <<<"$(field .reason "$r")"'
check "/voice on: flag set"                            '[ -f "$VM/$SID" ]'
r=$("$ROOT/hook/voicectl" status --sid "$SID")
check "status says so"                                 'grep -q "voice mode on" <<<"$r"'
r=$(payload "voice off" | "$TALK" prompt)
check "plain 'voice off': answered, flag gone"         '[ "$(field .decision "$r")" = block ] && [ ! -e "$VM/$SID" ]'
r=$(payload "/review 42 voice on" | "$TALK" prompt)
check "after a command: the command still runs"        '[ -z "$(field .decision "$r")" ]'
check "after a command: flag set"                      '[ -f "$VM/$SID" ]'
check "after a command: the words are not arguments"   'field .hookSpecificOutput.additionalContext "$r" | grep -q "not one of the command"'
r=$(payload "/review VOICE OFF" | "$TALK" prompt)
check "any letter case, off"                           '[ ! -e "$VM/$SID" ] && field .hookSpecificOutput.additionalContext "$r" | grep -q OFF'
r=$(payload "/summarize-for-voice on" | "$TALK" prompt)
check "/summarize-for-voice on stays its own mode"     '[ -z "$r" ] && [ ! -e "$VM/$SID" ]'
r=$(payload "please turn the voice on" | "$TALK" prompt)
check "a sentence is not a switch"                     '[ -z "$r" ] && [ ! -e "$VM/$SID" ]'
r=$(payload "" "$LONG" | stop)
check "off: a long reply ends the turn as before"      '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ] && [ ! -e "$VM/$SID.stop" ]'
r=$(payload | "$TALK" ask)
check "off: question dialogs allowed"                  '[ -z "$r" ]'

payload "/review voice on" | "$TALK" prompt >/dev/null
r=$(payload | "$TALK" ask)
check "on: AskUserQuestion turned down"                '[ "$(field .hookSpecificOutput.permissionDecision "$r")" = deny ]'
check "  saying how to ask instead"                    'field .hookSpecificOutput.permissionDecisionReason "$r" | grep -q "in plain text"'

mkdir -p "$STATE/waiting" "$HOME/.claude/commands"; echo '{"token":"old"}' > "$STATE/waiting/$SID.json"
printf '%s\n' "---" "description: x" "---" "Summary prompt." "" "Rules:" "- RULE FROM THE COMMAND FILE" \
  > "$HOME/.claude/commands/summarize-for-voice.md"
r=$(payload "" "$LONG" | stop)
check "  the rules are /summarize-for-voice's own"     'field .reason "$r" | grep -q "RULE FROM THE COMMAND FILE"'
rm "$HOME/.claude/commands/summarize-for-voice.md" "$STATE/pending-summary/$SID"
echo '{"token":"old"}' > "$STATE/waiting/$SID.json"
printf 'Earlier reply.\n' | tee "$STATE/replies/$SID.txt" > "$STATE/replies/$SID.md"
r=$(payload "" "$LONG" | stop)
check "long reply: the stop is blocked"                '[ "$(field .decision "$r")" = block ]'
check "  to ask for the spoken summary, with the rules" 'field .reason "$r" | grep -q "spoken version" && field .reason "$r" | grep -q "^Rules:"'
check "  in the app's summary language"                'field .reason "$r" | grep -q "Romanian"'
check "  the long reply never reaches the app"         '[ "$(cat "$STATE/replies/$SID.txt")" = "Earlier reply." ] && ! grep -q "merged the pull request" "$STATE/replies/$SID.md"'
check "  the session is marked for its summary"        '[ -f "$STATE/pending-summary/$SID" ] && [ -f "$VM/$SID.asked" ]'
check "  a waiter left from an earlier turn is dropped" '[ ! -e "$STATE/waiting/$SID.json" ]'
check "  nothing is played yet"                        '[ ! -e "$STATE/inbox/summary-$SID.txt" ]'
check "  this Stop's waiter is told to stand down"     '[ "$(cut -d" " -f2 "$VM/$SID.stop")" = ask ]'
r=$(payload "" "Am unit cererea și testele trec. Încep următoarea?" | cont | stop)
check "the summary: the turn ends"                     '[ -z "$r" ]'
check "  it is the saved reply, the only one the app has" 'grep -q "Am unit cererea" "$STATE/replies/$SID.txt" && grep -q "Am unit cererea" "$STATE/replies/$SID.md"'
check "  played at once, since nothing else reads it"  'grep -q "Am unit cererea" "$STATE/inbox/summary-$SID.txt" && [ "$(lastcmd)" = "summary $SID" ]'
check "  markers used up"                              '[ ! -e "$STATE/pending-summary/$SID" ] && [ ! -e "$VM/$SID.asked" ]'
check "  the waiter may listen now"                    '[ "$(cut -d" " -f2 "$VM/$SID.stop")" = final ]'

rm -rf "$STATE/inbox"; touch "$FLAG"
payload "" "$LONG" | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook >/dev/null
check "talk back on, long reply: not saved either"     'grep -q "Am unit cererea" "$STATE/replies/$SID.txt"'
payload "" "Gata și a doua." | cont | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook >/dev/null
check "  its summary: saved, the app reads it before listening" 'grep -q "Gata și a doua" "$STATE/replies/$SID.txt" && [ ! -e "$STATE/inbox/summary-$SID.txt" ]'
payload "" "$LONG" | stop >/dev/null
payload "typed instead" | "$TALK" prompt >/dev/null
check "a typed prompt drops an unanswered ask"         '[ ! -e "$VM/$SID.asked" ] && [ ! -e "$STATE/pending-summary/$SID" ]'
"$ROOT/hook/voicectl" summary-prep --sid "$SID" >/dev/null
payload "" "Rezumatul cerut de mână." | stop >/dev/null
check "a typed /summarize-for-voice in voice mode: still the summary of the saved reply" \
  'grep -q "Gata și a doua" "$STATE/replies/$SID.txt" && grep -q "Rezumatul cerut" "$STATE/inbox/summary-$SID.txt"'

rm -rf "$STATE/inbox"
r=$(payload "" "$SHORT" | stop)
check "short reply: not blocked"                       '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ]'
check "  handed to the app as it is"                   'grep -q "Merged. Next one?" "$STATE/inbox/summary-$SID.txt"'
rm -rf "$STATE/inbox"; touch "$FLAG"
r=$(payload "" "$SHORT" | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook)
check "short reply, talk back on: the app reads it before listening" '[ -z "$r" ] && [ ! -e "$STATE/inbox/summary-$SID.txt" ]'
echo '{"autoAll":true}' > "$STATE/status.json"
payload "" "$SHORT" | stop >/dev/null
check "short reply, auto-read on: the app reads it"    '[ ! -e "$STATE/inbox/summary-$SID.txt" ]'
echo '{"state":"idle","autoAll":false,"summaryLanguage":"Romanian"}' > "$STATE/status.json"
r=$(payload "" "$LONG" | cont | stop)
check "long reply after another hook's block: no second block" '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ]'

touch "$FLAG"
voice_arm() {   # voice_arm <name> <reply>: the waiter of the Stop that ends with <reply>
  ( payload "" "$2" | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_VOICE_WAIT_POLL=0.1 CLAUDE_VOICE_WAIT_PARENT=$$ \
      "$TALK" wait >"$W/$1.out" 2>"$W/$1.err"; echo $? >"$W/$1.rc" ) &
}
LONG2="Second long reply. $LONG"
voice_arm v1 "$LONG2"
payload "" "$LONG2" | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook >/dev/null
until_ '[ -n "$(rc v1)" ]'
check "waiter of a long reply: stands down, the summary comes first" '[ "$(rc v1)" = 0 ] && ! armed'
SUM="Am terminat a doua cerere."
( payload "" "$SUM" | cont | env CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_VOICE_WAIT_POLL=0.1 CLAUDE_VOICE_WAIT_PARENT=$$ \
    "$TALK" wait >"$W/v2.out" 2>"$W/v2.err"; echo $? >"$W/v2.rc" ) &
payload "" "$SUM" | cont | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook >/dev/null
until_ armed
check "waiter of the summary: listens"                 'armed'
say 'da, începe'
until_ '[ -n "$(rc v2)" ]'
check "  and delivers the spoken answer"               '[ "$(rc v2)" = 2 ] && grep -q "da, începe" "$W/v2.err"'
check "  leaving the voice-answer marker"              '[ -f "$VM/$SID.answered" ]'
r=$(payload "" "$LONG" | cont | stop)
check "long reply after a voice answer: blocked for its summary" '[ "$(field .decision "$r")" = block ] && [ -f "$STATE/pending-summary/$SID" ]'
check "  the marker is used up"                        '[ ! -e "$VM/$SID.answered" ]'
r=$(payload "" "$SUM" | cont | stop)
check "  its summary ends the turn"                    '[ -z "$r" ] && [ "$(cut -d" " -f2 "$VM/$SID.stop")" = final ]'
r=$(payload "" "$LONG" | cont | stop)
check "  a later hook's block: no second block"        '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ]'
touch "$VM/$SID.answered"; payload "typed" | "$TALK" prompt >/dev/null
check "a typed prompt drops the marker"                '[ ! -e "$VM/$SID.answered" ]'

# The marker can be gone by the Stop (Claude Code may run the prompt hook on the queued voice answer):
# the transcript still shows the answer as the turn's prompt.
line_meta() { jq -nc --arg t "$1" '{type:"user", isMeta:true, message:{role:"user", content:$t}}'; }
cp "$T" "$T.keep"
{ line_user "typed earlier"; line_text m1 "Long reply." end_turn
  line_meta $'Stop hook feedback:\nVoice mode is on'; line_text m2 "Spoken summary." end_turn
  line_user $'<task-notification>\n🎤 da, începe\n[voice reply 4242.1796682268562]'
  line_tool m3; line_result; line_meta "Base directory for this skill: a skill body"; line_side
  line_text m3 "Done." end_turn; } > "$T"
rm -f "$VM/$SID.answered" "$STATE/pending-summary/$SID"
r=$(payload "" "$LONG" | cont | stop)
check "voice answer without its marker: blocked for its summary" '[ "$(field .decision "$r")" = block ] && [ -f "$STATE/pending-summary/$SID" ]'
r=$(payload "" "$SUM" | cont | stop)
check "  its summary ends the turn"                    '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ]'
line_meta $'Stop hook feedback:\nanother hook' >> "$T"
r=$(payload "" "$LONG" | cont | stop)
check "  another hook's block after it: no second block" '[ -z "$r" ] && [ ! -e "$STATE/pending-summary/$SID" ]'
{ line_user "typed"; line_text m4 "x" end_turn; } >> "$T"
r=$(payload "" "$LONG" | cont | stop)
check "  a typed prompt after it: not a voice turn"   '[ -z "$r" ]'
mv "$T.keep" "$T"
voice_arm v3 "$SHORT"
payload "" "$SHORT" | env CLAUDE_CODE_SESSION_ATTENDED=1 "$TALK" hook >/dev/null
until_ armed
check "waiter of a short reply: listens"               'armed'
payload "voice off" | "$TALK" prompt >/dev/null
payload "typed" | "$TALK" prompt
until_ '[ -n "$(rc v3)" ]'
wait

echo
[ $fail = 0 ] && echo "all passed" || echo "FAILURES"
exit $fail
