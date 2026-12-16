#!/usr/bin/env bash
# MINT: a released pair writes the store; the real homeserver supplies the oracle.
set -Eeuo pipefail
trap 'printf "MINT fixture stopped at line %s\n" "$LINENO" >&2' ERR

candidate=${1:?candidate 0.11.x package}
incumbent=${2:?incumbent 0.10.0 package}
scratch=$(mktemp -d)
hs=http://127.0.0.1:8008
homeserver_pid=
pair_pid=
active_package=
direction='{ Direction System }'
other='{ Code Communication }'
scoped_tool='{ direction_matrix «Use Matrix as a configured faculty.» «One scoped Matrix request.» }'
general_tool='{ communicate «Use Communication by short reference.» «One Communication request.» }'

cleanup() {
  local status=$?
  for pid in "$pair_pid" "$homeserver_pid"; do
    if [[ -n $pid ]]; then
      kill "$pid" 2>/dev/null || :
      wait "$pid" 2>/dev/null || :
    fi
  done
  if ((status != 0)); then
    for log in "$scratch/pair.log" "$scratch/tuwunel.log"; do
      if [[ -f $log ]]; then tail -40 "$log" >&2; fi
    done
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT
fail() { printf 'MINT: %s\n' "$*" >&2; exit 1; }
expect() { [[ $1 == "$2" ]] || fail "expected '$2', got '$1'"; }
wait_for_file() {
  for _ in $(seq 1 200); do
    [[ -s $1 ]] && return
    sleep .05
  done
  fail "did not observe ${1##*/}"
}

# None of these accounts, listeners, credentials or files leave the sandbox.
export HOME=$scratch/home XDG_CONFIG_HOME=$scratch/config XDG_RUNTIME_DIR=$scratch/run
export COMMUNICATION_INGRESS_ROUTES_FILE=$scratch/routes MINT_SCRATCH=$scratch
run=$XDG_RUNTIME_DIR/nexus/p
place=$scratch/place
mkdir -p "$HOME" "$XDG_CONFIG_HOME/nexus" "$run" "$place"
printf '{ p }\n' > "$XDG_CONFIG_HOME/nexus/communication.datom"
printf '{ «%s» FLOW_SOCKET «%s» ShortReference }\n' "$(command -v env)" "$scratch/no-flow.sock" > "$COMMUNICATION_INGRESS_ROUTES_FILE"

cat > "$scratch/tuwunel.toml" <<TOML
[global]
server_name = "localhost"
database_path = "$scratch/db"
address = ["127.0.0.1"]
port = 8008
allow_federation = false
dns_servers = ["127.0.0.1"]
rocksdb_direct_io = false
allow_registration = false
admin_execute = ["users create-user bot fixture-bot-password", "users create-user living fixture-living-password"]
admin_execute_errors_ignore = false
log = "warn"
TOML
tuwunel -c "$scratch/tuwunel.toml" > "$scratch/tuwunel.log" 2>&1 &
homeserver_pid=$!
for _ in $(seq 1 1200); do
  if curl -sf "$hs/_matrix/client/versions" >/dev/null; then break; fi
  kill -0 "$homeserver_pid" 2>/dev/null || fail 'homeserver stopped before readiness'
  sleep .1
done
curl -sf "$hs/_matrix/client/versions" >/dev/null || fail 'homeserver not ready'

cat > "$scratch/secret" <<SECRET
#!$(command -v bash)
case "\$*" in
  'show -o machine') printf '%s\n' fixture-bot-password ;;
  'show machine login') printf '%s\n' '@bot:localhost' ;;
  'show machine homeserver') printf '%s\n' '$hs' ;;
  *) exit 1 ;;
esac
SECRET
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'FLOW'
set -euo pipefail
[[ $FLOW_SOCKET == "$MINT_SCRATCH/no-flow.sock" && $# == 1 ]]
log=$MINT_SCRATCH/flow.log
id=$(( $(wc -l < "$log") + 1 ))
answer="SendAccepted.{ test $id Queued }"
printf '%s\t%s\n' "$answer" "$1" >> "$log"
printf '%s\n' "$answer"
FLOW
} > "$scratch/flow"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'MATRIX'
set -euo pipefail
request=$(cat)
if [[ $1 == event ]]; then
  jq -er '[.room_id,.event_id] | @tsv' <<<"$request" >> "$MINT_SCRATCH/readbacks"
elif [[ $1 == sync ]] && jq -e 'has("since")' <<<"$request" >/dev/null; then
  printf '%s\n' yes > "$MINT_SCRATCH/incremental"
fi
# Observe requests only: all inputs and all responses still come from the
# actual Matrix client of the running package and its local Tuwunel.
exec "$(cat "$MINT_SCRATCH/matrix-target")" "$@" <<<"$request"
MATRIX
} > "$scratch/matrix"
chmod +x "$scratch/secret" "$scratch/flow" "$scratch/matrix"
: > "$scratch/flow.log"
: > "$scratch/readbacks"

meta() { "$active_package/bin/communication-meta" "$@"; }
start_pair() {
  active_package=$1
  rm -f "$scratch/incremental"
  printf '%s\n' "$active_package/bin/communication-matrix" > "$scratch/matrix-target"
  "$active_package/bin/communication-pair" "{ p «$run» «$place» }" > "$scratch/pair.log" 2>&1 &
  pair_pid=$!
  for _ in $(seq 1 200); do
    if [[ -S $run/communication-meta-translator.sock ]] && meta Show 2>/dev/null | grep -q '^Shown'; then
      return
    fi
    kill -0 "$pair_pid" 2>/dev/null || fail 'pair stopped before readiness'
    sleep .05
  done
  fail 'pair not ready'
}
configure() {
  local setting
  for setting in \
    Credential.Password.machine "SecretReader.«$scratch/secret»" 'Living.«@living:localhost»' \
    Device.MINT "FlowProgram.«$scratch/flow»" Listening.2 CallTimeout.30 Pause.1 Choosing.Everyone \
    "Renderer.{ «$active_package/bin/communication-render» [ «{ default white 2 16 }» ] }" \
    "MatrixClient.«$scratch/matrix»" OutputLimit.8388608
  do
    [[ $(meta "Configure.$setting") == Configured.* ]] || fail "configuration failed: ${setting%%.*}"
  done
}
intake() { meta ReadIntake | tr -d '[:space:]'; }
held='IntakeRead.{Held[][]CheckpointKept[]}'
hold_and_stop() {
  local status=0
  meta HoldIntake >/dev/null
  for _ in $(seq 1 200); do
    [[ $(intake) == "$held" ]] && break
    sleep .05
  done
  expect "$(intake)" "$held"
  kill "$pair_pid"
  wait "$pair_pid" || status=$?
  pair_pid=
  [[ $status == 1 ]] && grep -qF 'launcher told to end: SIGTERM' "$scratch/pair.log" ||
    fail 'pair launcher did not acknowledge graceful stop'
}
resume() {
  [[ $(meta ResumeIntake) == IntakeResumed* ]] || fail 'could not resume incumbent checkpoint'
  wait_for_file "$scratch/incremental"
}

# Stdio callers speak MCP to the actual registered tool, not to a shell.
mcp() {
  local binary=$1 name=$2 configuration=$3 request=$4
  jq -nc --arg name "$name" --arg request "$request" '
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"mint-tuwunel",version:"1"}}},
    {jsonrpc:"2.0",method:"notifications/initialized"},
    {jsonrpc:"2.0",id:2,method:"tools/list"},
    {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:$name,arguments:{request:$request}}}' |
    "$active_package/bin/$binary" "$configuration" |
    jq -ecs --arg name "$name" '
      select(any(.[]; .id==2 and ([.result.tools[].name]==[$name]))) |
      [.[] | select(.id==3) | .result |
       select((.isError | type)=="boolean" and (.content[0].text | type)=="string") |
       {text:.content[0].text,error:.isError}] | select(length==1) | .[0]'
}
scoped() { mcp communication-reference-mcp direction_matrix "{ $scoped_tool ${2:-$direction} }" "$1"; }
general() { mcp communication-mcp communicate "$general_tool" "$1"; }
mcp_text() { jq -er 'select(.error==false) | .text'; }
scope_text() { scoped "$@" | mcp_text; }
expect_scope() { expect "$(scope_text "$1" "${3:-$direction}")" "$2"; }
expect_unknown() {
  local result
  result=$(scoped "$@")
  expect "$(jq -r .error <<<"$result")" true
  expect "$(jq -r .text <<<"$result")" 'Unknown message reference.'
}

observer_token=$(curl -fsS -H 'Content-Type: application/json' --data-binary @- \
  "$hs/_matrix/client/v3/login" <<'JSON' | jq -er .access_token
{"type":"m.login.password","identifier":{"type":"m.id.user","user":"living"},"password":"fixture-living-password"}
JSON
)
observer() {
  local method=$1 path=$2 data=${3-}
  local arguments=(-fsS -H "Authorization: Bearer $observer_token")
  if [[ $method != GET ]]; then
    arguments+=(-H 'Content-Type: application/json' -X "$method" --data-binary "$data")
  fi
  curl "${arguments[@]}" "$hs/_matrix/client/v3/$path"
}
unique_invite() {
  local invites
  for _ in $(seq 1 100); do
    invites=$(observer GET 'sync?timeout=0' | jq -ec '.rooms.invite // {} | keys')
    if [[ $invites != '[]' ]]; then
      jq -er 'select(length==1) | .[0]' <<<"$invites"
      return
    fi
    sleep .05
  done
  fail 'living did not receive the invitation'
}
timeline() { observer GET "rooms/$room/messages?dir=b&limit=100"; }
timeline_ids() { timeline | jq -ec '[.chunk[].event_id]'; }
matrix_event() { observer GET "rooms/$room/event/$(jq -rn --arg id "$1" '$id | @uri')"; }
bot_event_id() {
  timeline | jq -er --arg body "$1" '
    [.chunk[] | select(.type=="m.room.message" and .sender=="@bot:localhost" and .content.body==$body)] |
    select(length==1) | .[0].event_id' || fail "expected one bot event with body '$1'"
}
assert_standalone() {
  matrix_event "$1" | jq -e --arg event "$1" --arg room "$room" --arg body "$2" '
    .event_id==$event and .room_id==$room and .sender=="@bot:localhost" and
    .type=="m.room.message" and .content.msgtype=="m.text" and .content.body==$body and
    (.content | has("m.relates_to") | not) and .content["m.mentions"]=={user_ids:["@living:localhost"]}' >/dev/null ||
    fail "event $1 is not the expected standalone post"
}
assert_thread_event() {
  matrix_event "$1" | jq -e --arg event "$1" --arg room "$room" --arg root "$2" \
    --arg target "$3" --arg body "$4" --argjson fallback "$5" --argjson addressed "${6:-false}" '
    .event_id==$event and .room_id==$room and .sender=="@bot:localhost" and
    .type=="m.room.message" and .content.msgtype=="m.text" and .content.body==$body and
    .content["m.mentions"]==(if $addressed then {user_ids:["@living:localhost"]} else {} end) and
    (.content["m.relates_to"] as $rel |
      $rel.rel_type=="m.thread" and $rel.event_id==$root and
      $rel["m.in_reply_to"]=={event_id:$target} and
      (if $fallback then $rel.is_falling_back==true
       else ($rel | has("is_falling_back") | not) or $rel.is_falling_back==false end))' >/dev/null ||
    fail "event $1 did not have the expected body, mentions or relation to $3 in $2"
}
comment() {
  local root=$1 body=$2 transaction=$3 content
  content=$(jq -nc --arg root "$root" --arg body "$body" '
    {msgtype:"m.text",body:$body,"m.mentions":{},"m.relates_to":{
      rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}}')
  observer PUT "rooms/$room/send/m.room.message/$transaction" "$content" | jq -er .event_id
}
wait_inbox() {
  local listing
  for _ in $(seq 1 200); do
    listing=$(scope_text 'Inbox.10')
    if [[ $listing == *"«$1»"* ]]; then
      printf '%s\n' "$listing"
      return
    fi
    sleep .05
  done
  fail "comment did not appear in scoped inbox: $1"
}
wait_flow() {
  for _ in $(seq 1 200); do
    [[ $(wc -l < "$scratch/flow.log") -ge $1 ]] && return
    sleep .05
  done
  fail "synthetic Flow did not admit delivery $1"
}
flow_line() {
  printf 'SendAccepted.{ test %s Queued }\tSend.{ %s Living.{ «MatrixReply.{ %s Some.«%s» }» «%s» } }' \
    "$1" "$direction" "$2" "$subject" "$3"
}
receipt() {
  local variant=$1 answer=$2 value
  [[ $answer == "$variant".* ]] || fail "$variant expected, got '$answer'"
  value=${answer#*.}; value=${value#«}; value=${value%»}
  printf '%s\n' "$value"
}
old_reference() {
  local reference
  reference=$(receipt "$@")
  [[ $reference =~ ^[0-9a-f]{1,3}$ ]] || fail "incumbent did not issue a legacy handle: '$reference'"
  printf '%s\n' "$reference"
}
matrix_prefix() {
  [[ $1 =~ ^\$[A-Za-z0-9_-]{4} ]] || fail "no Matrix event ID: '$1'"
  local unmarked=${1:1}
  printf '%s\n' "${unmarked:0:4}"
}
assert_readback() {
  local request=$1 expected=$2 event=$3
  : > "$scratch/readbacks"
  expect_scope "$request" "$expected"
  grep -Fxq "$room"$'\t'"$event" "$scratch/readbacks" || fail "$request did not read its event from Tuwunel"
}

# Build incumbent state using only intake, public tools and real Matrix traffic.
start_pair "$incumbent"
configure
subject='A named MINT thread'
old_thread=$(old_reference ThreadStarted "$(scope_text "Send.Thread.«$subject»")")
room=$(unique_invite)
observer POST "rooms/$room/join" '{}' >/dev/null
root=$(bot_event_id "$subject")
assert_standalone "$root" "$subject"
wait_for_file "$scratch/incremental"

child_body='The incumbent appended this message.'
old_child=$(old_reference ThreadPosted "$(scope_text "Send.InThread.{ $old_thread «$child_body» }")")
child_event=$(bot_event_id "$child_body")
assert_thread_event "$child_event" "$root" "$root" "$child_body" true
assert_readback "VerifyThreadPost.$old_child" "ThreadPostVerified.{ $old_child $old_thread }" "$child_event"

comments=('This question was answered.' 'This answer awaits readback.' 'This question is still open.')
answer_bodies=('An independently verified direct answer.' 'An acknowledged but unverified direct answer.')
old_rows=() new_rows=()
old_messages=() new_messages=() incoming=() old_answers=() new_answers=() answer_events=()
for i in "${!comments[@]}"; do
  body=${comments[i]}
  incoming[i]=$(comment "$root" "$body" "mint-incumbent-$i")
  listing=$(wait_inbox "$body")
  # A new arrival is newest. Extract only its first field, then check the
  # entire row below (including owner-scoped status and exact text).
  row=${listing#'InboxListed.[ { '}
  old_messages[i]=${row%% *}
  [[ ${old_messages[i]} =~ ^[0-9a-f]{1,3}$ ]] || fail "bad incumbent inbox row: $listing"
  new_messages[i]=$(matrix_prefix "${incoming[i]}")
  old_status=Unanswered new_status=Unanswered
  if [[ -v answer_bodies[i] ]]; then
    answer_body=${answer_bodies[i]}
    old_answers[i]=$(old_reference Replied "$(scope_text "Reply.{ ${old_messages[i]} «$subject» «$answer_body» }")")
    answer_events[i]=$(bot_event_id "$answer_body")
    new_answers[i]=$(matrix_prefix "${answer_events[i]}")
    assert_thread_event "${answer_events[i]}" "$root" "${incoming[i]}" "$answer_body" false
    if ((i == 0)); then
      assert_readback "VerifyReply.${old_answers[i]}" "ReplyVerified.{ ${old_answers[i]} ${old_messages[i]} }" "${answer_events[i]}"
      old_status=Answered.${old_answers[i]} new_status=Answered.${new_answers[i]}
    else
      old_status=ReplyPosted.${old_answers[i]} new_status=ReplyPosted.${new_answers[i]}
    fi
  fi
  old_rows[i]="{ ${old_messages[i]} «$subject» «$body» $old_status }"
  new_rows[i]="{ ${new_messages[i]} «$subject» «$body» $new_status }"
  wait_flow "$((i+1))"
  mapfile -t flow_lines < "$scratch/flow.log"
  expect "${flow_lines[i]}" "$(flow_line "$((i+1))" "${old_messages[i]}" "$body")"
done
expect_scope 'Inbox.10' "InboxListed.[ ${old_rows[2]} ${old_rows[1]} ${old_rows[0]} ]"
expect_scope 'Inbox.10' 'InboxListed.[]' "$other"
historical_flow=$(cat "$scratch/flow.log")
historical_timeline=$(timeline_ids)
new_thread=$(matrix_prefix "$root")
new_child=$(matrix_prefix "$child_event")
migrated_inbox="InboxListed.[ ${new_rows[2]} ${new_rows[1]} ${new_rows[0]} ]"
hold_and_stop

# The new process opens the exact same Communication place and Tuwunel DB.
start_pair "$candidate"
expect "$(intake)" "$held"
expect_scope 'Inbox.10' "$migrated_inbox"
expect_scope 'Inbox.10' 'InboxListed.[]' "$other"
# A resident restricted MCP executable needs no upgrade of its own to
# decode the new reference strings from the candidate's public socket.
active_package=$incumbent expect_scope 'Inbox.10' "$migrated_inbox"
expect "$(timeline_ids)" "$historical_timeline"
expect "$(cat "$scratch/flow.log")" "$historical_flow"
resume

# Verify migrated receipts by actually getting their original events;
# looking them up does not turn a different pending Inbox reply into Answered.
assert_readback "VerifyReply.${new_answers[0]}" "ReplyVerified.{ ${new_answers[0]} ${new_messages[0]} }" "${answer_events[0]}"
assert_readback "VerifySend.$new_thread" "SendVerified.$new_thread" "$root"
assert_readback "VerifyThreadPost.$new_child" "ThreadPostVerified.{ $new_child $new_thread }" "$child_event"
active_package=$incumbent assert_readback "VerifyThreadPost.$new_child" "ThreadPostVerified.{ $new_child $new_thread }" "$child_event"
expect_scope 'Inbox.10' "$migrated_inbox"

# Ownership and old handles are checked before doing any new Matrix writes.
for invalid in "${old_messages[@]}" "${old_answers[@]}" "$old_thread" "$old_child" "${incoming[2]}" "${new_messages[2]:0:3}"; do
  expect_unknown "Reply.{ «$invalid» «Not owned» «Must not post.» }"
  expect_scope "VerifyReply.«$invalid»" CommunicateRefused.UnknownReplyReceipt
done
for invalid in "$old_thread" "$old_child" "$root" "${new_thread:0:3}" "$new_child"; do
  expect_scope "Send.InThread.{ «$invalid» «Must not post.» }" CommunicateRefused.UnknownThread
done
expect_scope "VerifySend.$old_thread" CommunicateRefused.UnknownSendReceipt
expect_scope "VerifyThreadPost.$old_child" CommunicateRefused.UnknownReplyReceipt
expect_unknown "Reply.{ ${new_messages[2]} «Not owned» «Must not post.» }" "$other"
expect_scope "VerifyReply.${new_answers[0]}" CommunicateRefused.UnknownReplyReceipt "$other"
expect_scope "VerifyThreadPost.$new_child" CommunicateRefused.UnknownReplyReceipt "$other"
expect_scope "Send.InThread.{ $new_thread «Must not post.» }" CommunicateRefused.UnknownThread "$other"
expect "$(timeline_ids)" "$historical_timeline"

# The general human-facing clients refuse every raw variant locally. An
# identical result without a socket proves they did not need the daemon's
# refusal. The unchanged incumbent client then exercises those same wire
# datoms against the candidate socket, and Tuwunel confirms their effects.
raw_subject='Exact Signal root'
raw_root_body='The machine can still use the wire.'
raw_thread_body='An exact Signal continuation.'
raw_file_subject='Exact Signal file'
raw_summary='An exact file summary.'
raw_file_body='An exact file part.'
file=$scratch/fixture.md
printf '%s' "$raw_file_body" > "$file"
raw_root="Communicate.{ $direction «$raw_subject» «$raw_root_body» }"
raw_thread="CommunicateInThread.{ { «$room» «$root» «$child_event» } { $direction «$subject» «$raw_thread_body» } }"
raw_file="CommunicateFile.{ { $direction «$raw_file_subject» «$raw_summary» } «$file» }"
cli() { "$candidate/bin/communication" "$1"; }
# A scoped unknown-message refusal alone would not catch a dangling old
# route with its Inbox row correctly migrated. Ask the unscoped Reply lane.
for old in "${old_messages[@]}" "${old_answers[@]}" "$old_thread" "$old_child"; do
  invalid_reply="Reply.{ $old { $direction «Tombstoned» «Must not post.» } }"
  expect "$(cli "$invalid_reply")" "CommunicateRefused.UnknownMessageReference.$old"
  expect "$(general "$invalid_reply" | mcp_text)" "CommunicateRefused.UnknownMessageReference.$old"
done
cli_rejection() {
  local result status=0
  result=$(cli "$1" 2>&1) || status=$?
  ((status != 0)) && [[ -n $result ]] || fail "candidate CLI accepted ${1%%.*}: $result"
  printf '%s\n' "$result"
}
for raw in "$raw_root" "$raw_thread" "$raw_file"; do
  online_cli=$(cli_rejection "$raw")
  online_mcp=$(general "$raw")
  expect "$(jq -r .error <<<"$online_mcp")" true
  expect "$(XDG_RUNTIME_DIR=$scratch/no-runtime cli_rejection "$raw")" "$online_cli"
  expect "$(XDG_RUNTIME_DIR=$scratch/no-runtime general "$raw")" "$online_mcp"
done
expect "$(timeline_ids)" "$historical_timeline"

machine() { "$incumbent/bin/communication" "$1"; }
exact_root=$(receipt Communicated "$(machine "$raw_root")")
expect "$exact_root" "$(bot_event_id "$raw_subject"$'\n\n'"$raw_root_body")"
assert_standalone "$exact_root" "$raw_subject"$'\n\n'"$raw_root_body"
exact_reply=$(receipt CommunicatedInThread "$(machine "$raw_thread")")
expect "$exact_reply" "$(bot_event_id "$raw_thread_body")"
assert_thread_event "$exact_reply" "$root" "$child_event" "$raw_thread_body" true true
exact_file=$(receipt CommunicatedFile "$(machine "$raw_file")")
expect "$exact_file" "$(bot_event_id "$raw_file_subject"$'\n\n'"$raw_summary")"
assert_standalone "$exact_file" "$raw_file_subject"$'\n\n'"$raw_summary"
assert_thread_event "$(bot_event_id "$raw_file_body")" "$exact_file" "$exact_file" "$raw_file_body" true

# Fresh public receipts and short-reference reuse. All expected spellings are
# independently taken from exact Matrix events rather than from another tool.
cli_subject='A short CLI root'
cli_body='The CLI returns only a reference.'
cli_ref=$(receipt CommunicatedReferenced "$(cli "CommunicateReferenced.{ $direction «$cli_subject» «$cli_body» }")")
cli_root=$(bot_event_id "$cli_subject"$'\n\n'"$cli_body")
expect "$cli_ref" "$(matrix_prefix "$cli_root")"
cli_reply_body='The CLI reused a migrated receipt.'
cli_reply=$(receipt Replied "$(cli "Reply.{ ${new_answers[0]} { $direction «$subject» «$cli_reply_body» } }")")
cli_reply_event=$(bot_event_id "$cli_reply_body")
expect "$cli_reply" "$(matrix_prefix "$cli_reply_event")"
assert_thread_event "$cli_reply_event" "$root" "${answer_events[0]}" "$cli_reply_body" true true

mcp_file_subject='A short MCP file'
mcp_file_summary='The generic tool accepts references only.'
mcp_file_body='A short-reference file part.'
printf '%s' "$mcp_file_body" > "$file"
file_ref=$(receipt CommunicatedFileReferenced "$(general "CommunicateFileReferenced.{ { $direction «$mcp_file_subject» «$mcp_file_summary» } «$file» }" | mcp_text)")
file_root=$(bot_event_id "$mcp_file_subject"$'\n\n'"$mcp_file_summary")
expect "$file_ref" "$(matrix_prefix "$file_root")"
assert_standalone "$file_root" "$mcp_file_subject"$'\n\n'"$mcp_file_summary"
assert_thread_event "$(bot_event_id "$mcp_file_body")" "$file_root" "$file_root" "$mcp_file_body" true

# Continue with the migrated thread ID; verify a newly issued receipt, and
# prove the first post-cutover incoming delivery has the same Flow envelope
# but its MatrixReply carries only the new four-character reference.
append_body='An append under the migrated thread.'
append_ref=$(receipt ThreadPosted "$(scope_text "Send.InThread.{ $new_thread «$append_body» }")")
append_event=$(bot_event_id "$append_body")
expect "$append_ref" "$(matrix_prefix "$append_event")"
assert_thread_event "$append_event" "$root" "$root" "$append_body" true
assert_readback "VerifyThreadPost.$append_ref" "ThreadPostVerified.{ $append_ref $new_thread }" "$append_event"
expect "$(cat "$scratch/flow.log")" "$historical_flow"

fresh_body='A new question after migration.'
fresh_event=$(comment "$root" "$fresh_body" mint-candidate)
fresh_ref=$(matrix_prefix "$fresh_event")
fresh_row="{ $fresh_ref «$subject» «$fresh_body» Unanswered }"
expect "$(wait_inbox "$fresh_body")" "InboxListed.[ $fresh_row ${new_rows[2]} ${new_rows[1]} ${new_rows[0]} ]"
wait_flow 4
expected_flow=$historical_flow$'\n'$(flow_line 4 "$fresh_ref" "$fresh_body")
expect "$(cat "$scratch/flow.log")" "$expected_flow"

# Finish the migrated pending direct receipt and send a scoped reply to the
# migrated unanswered message (not to a neighboring event in the thread).
assert_readback "VerifyReply.${new_answers[1]}" "ReplyVerified.{ ${new_answers[1]} ${new_messages[1]} }" "${answer_events[1]}"
reply_body='The candidate answered the migrated question.'
reply_ref=$(receipt Replied "$(scope_text "Reply.{ ${new_messages[2]} «$subject» «$reply_body» }")")
reply_event=$(bot_event_id "$reply_body")
expect "$reply_ref" "$(matrix_prefix "$reply_event")"
assert_thread_event "$reply_event" "$root" "${incoming[2]}" "$reply_body" false
answered_row="${new_rows[2]/Unanswered/ReplyPosted.$reply_ref}"
pending_row="${new_rows[1]/ReplyPosted/Answered}"
expect_scope 'Inbox.10' "InboxListed.[ $fresh_row $answered_row $pending_row ${new_rows[0]} ]"
assert_readback "VerifyReply.$reply_ref" "ReplyVerified.{ $reply_ref ${new_messages[2]} }" "$reply_event"
answered_row=${answered_row/ReplyPosted/Answered}
final_inbox="InboxListed.[ $fresh_row $answered_row $pending_row ${new_rows[0]} ]"
expect_scope 'Inbox.10' "$final_inbox"
final_timeline=$(timeline_ids)
hold_and_stop

# Opening it again replays neither Flow admissions nor homeserver sends.
start_pair "$candidate"
expect "$(intake)" "$held"
expect_scope 'Inbox.10' "$final_inbox"
resume
assert_readback "VerifyReply.$reply_ref" "ReplyVerified.{ $reply_ref ${new_messages[2]} }" "$reply_event"
assert_readback "VerifyThreadPost.$new_child" "ThreadPostVerified.{ $new_child $new_thread }" "$child_event"
expect_unknown "Reply.{ ${old_messages[2]} «Tombstoned» «Must not post.» }"
expect_scope "VerifyThreadPost.$old_child" CommunicateRefused.UnknownReplyReceipt
hold_and_stop

# A downgrade must refuse the newer reference family during store open.
# The incumbent is pointed at disposable migrated bytes in a closed clone
# with its own runtime directory, never at the actual candidate store.
matrix=$place/communication.matrix
original=$(sha256sum "$matrix")
mkdir "$scratch/downgrade-place" "$scratch/downgrade-run"
cp "$matrix" "$scratch/downgrade-place/communication.matrix"
downgrade_status=0
timeout --kill-after=5s 15s "$incumbent/bin/communication-pair" \
  "{ p «$scratch/downgrade-run» «$scratch/downgrade-place» }" > "$scratch/downgrade.log" 2>&1 ||
  downgrade_status=$?
if [[ $downgrade_status == 0 || $downgrade_status == 124 || $downgrade_status == 137 ]] ||
   ! grep -Eq 'table communication_references_v1 is registered as .*not as the declared' "$scratch/downgrade.log"; then
  cat "$scratch/downgrade.log" >&2
  fail "incumbent did not refuse the migrated reference family (status $downgrade_status)"
fi
expect "$(sha256sum "$matrix")" "$original"
expect "$(timeline_ids)" "$final_timeline"
expect "$(cat "$scratch/flow.log")" "$expected_flow"
echo 'MINT_TUWUNEL_OK: released-store migration, exact event prefixes, resident MCP, unchanged Signal, no replay, downgrade refused on a closed clone'
