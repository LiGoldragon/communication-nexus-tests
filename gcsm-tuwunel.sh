#!/usr/bin/env bash
# GCSM exercises scoped Direction replies against an isolated, real Tuwunel.
set -Eeuo pipefail
trap 'printf "GCSM fixture stopped at line %s\n" "$LINENO" >&2' ERR

candidate=${1:?candidate 0.9.x package}
incumbent=${2:?incumbent 0.8.4 package}
scratch=$(mktemp -d)
hs=http://127.0.0.1:8008
homeserver_pid=
pair_pid=
active_package=
matrix_reads=$scratch/matrix-reads
mutation=$scratch/read-mutation
cleanup() {
  for pid in "$pair_pid" "$homeserver_pid"; do
    if [[ -n $pid ]]; then
      kill "$pid" 2>/dev/null || :
      wait "$pid" 2>/dev/null || :
    fi
  done
  rm -rf "$scratch"
}
trap cleanup EXIT
fail() { echo "GCSM: $*" >&2; exit 1; }

# These two synthetic accounts exist only in this fixture database.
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
  'show -o machine') printf '%s\\n' fixture-bot-password ;;
  'show machine login') printf '%s\\n' '@bot:localhost' ;;
  'show machine homeserver') printf '%s\\n' '$hs' ;;
  *) exit 1 ;;
esac
SECRET
chmod +x "$scratch/secret"
cat > "$scratch/flow" <<FLOW
#!$(command -v bash)
printf '%s\n' "\$1" >> "$scratch/flow.log"
printf '%s\n' 'SendAccepted.{ test 1 Queued }'
FLOW
chmod +x "$scratch/flow"
: > "$scratch/flow.log"

# The wrapper delegates every operation to the package's actual Matrix
# client. A local file can alter only a successful GET /event response; it
# never forwards a mutation to Tuwunel. This makes the receipt oracle's
# rejection cases independent of any homeserver write path.
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'WRAPPER'
set -Eeuo pipefail
request=$(cat)
executable=$(cat "$GCSM_MATRIX_TARGET_FILE")
response=$("$executable" "$@" <<<"$request")
if [[ ${1-} == event ]]; then
  event=$(jq -er .event_id <<<"$request")
  printf '%s\n' "$event" >> "$GCSM_MATRIX_READS"
  if [[ -f $GCSM_READ_MUTATION ]] &&
     [[ $(jq -er .event_id "$GCSM_READ_MUTATION") == "$event" ]]; then
    mode=$(jq -er .mode "$GCSM_READ_MUTATION")
    response=$(jq -c --arg mode "$mode" '
      if $mode=="fallback-true" then .answered.content["m.relates_to"].is_falling_back=true
      elif $mode=="fallback-string" then .answered.content["m.relates_to"].is_falling_back="false"
      elif $mode=="fallback-number" then .answered.content["m.relates_to"].is_falling_back=0
      elif $mode=="mentioned-user" then .answered.content["m.mentions"]={user_ids:["@living:localhost"]}
      elif $mode=="mentioned-room" then .answered.content["m.mentions"]={room:true}
      elif $mode=="wrong-event" then .answered.event_id="$wrong-event:localhost"
      elif $mode=="wrong-sender" then .answered.sender="@other:localhost"
      elif $mode=="wrong-root" then .answered.content["m.relates_to"].event_id="$wrong-root:localhost"
      elif $mode=="wrong-target" then .answered.content["m.relates_to"]["m.in_reply_to"].event_id="$wrong-target:localhost"
      elif $mode=="wrong-rel-type" then .answered.content["m.relates_to"].rel_type="m.replace"
      elif $mode=="omit-mentions" then del(.answered.content["m.mentions"])
      elif $mode=="omit-fallback" then del(.answered.content["m.relates_to"].is_falling_back)
      else error("unknown local readback mutation") end' <<<"$response")
  fi
fi
printf '%s\n' "$response"
WRAPPER
} > "$scratch/matrix-readback"
chmod +x "$scratch/matrix-readback"

env_program=$(command -v env)
export COMMUNICATION_INGRESS_ROUTES_FILE=$scratch/routes
printf '{ «%s» FLOW_SOCKET «%s» ShortReference }\n' "$env_program" "$scratch/no-flow.sock" > "$COMMUNICATION_INGRESS_ROUTES_FILE"
export HOME=$scratch/home XDG_CONFIG_HOME=$scratch/config XDG_RUNTIME_DIR=$scratch/run
run=$XDG_RUNTIME_DIR/nexus/p
place=$scratch/place
mkdir -p "$XDG_CONFIG_HOME/nexus" "$run" "$place"
printf '{ p }\n' > "$XDG_CONFIG_HOME/nexus/communication.datom"
export GCSM_MATRIX_TARGET_FILE=$scratch/current-matrix
export GCSM_MATRIX_READS=$matrix_reads GCSM_READ_MUTATION=$mutation
: > "$matrix_reads"

tool_configuration='{ { direction_matrix «Post and answer Matrix messages as Direction.» «Inbox.<limit>, Reply.{ <reference> <subject> <text> }, VerifyReply.<receipt>, Send.Thread.<description>, Send.InThread.{ <thread> <text> }, or VerifyThreadPost.<receipt>.» } { Direction System } }'

start_pair() {
  active_package=$1
  printf '%s\n' "$active_package/bin/communication-matrix" > "$GCSM_MATRIX_TARGET_FILE"
  "$active_package/bin/communication-pair" "{ p «$run» «$place» }" > "$scratch/pair.log" 2>&1 &
  pair_pid=$!
  for _ in $(seq 1 200); do
    if [[ -S $run/communication-meta-translator.sock ]] &&
       "$active_package/bin/communication-meta" Show 2>/dev/null | grep -q '^Shown'; then
      return
    fi
    kill -0 "$pair_pid" 2>/dev/null || fail 'packaged pair stopped before readiness'
    sleep .05
  done
  fail 'packaged pair not ready'
}

configure_pair() {
  local package=$1 setting answer
  for setting in \
    'Credential.Password.machine' "SecretReader.«$scratch/secret»" 'Living.«@living:localhost»' \
    'Device.GCSM' "FlowProgram.«$scratch/flow»" Listening.2 CallTimeout.30 Pause.1 Choosing.Everyone \
    "Renderer.{ «$package/bin/communication-render» [ «{ default white 2 16 }» ] }" \
    "MatrixClient.«$scratch/matrix-readback»" OutputLimit.8388608
  do
    answer=$("$package/bin/communication-meta" "Configure.$setting")
    [[ $answer == Configured.* ]] || fail "fixture configuration failed: ${setting%%.*}"
  done
}

mcp() {
  local request=$1 package=${2:-$active_package} output
  output=$(jq -nc --arg request "$request" '
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"gcsm-tuwunel",version:"1"}}},
    {jsonrpc:"2.0",method:"notifications/initialized"},
    {jsonrpc:"2.0",id:2,method:"tools/list"},
    {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:"direction_matrix",arguments:{request:$request}}}' | \
    "$package/bin/communication-reference-mcp" "$tool_configuration" | \
    jq -ers 'select(any(.[]; .id==2 and ([.result.tools[].name]==["direction_matrix"]))) |
      .[] | select(.id==3) | {text:.result.content[0].text,error:.result.isError}') ||
    fail 'restricted Direction MCP did not return one answer'
  MCP_TEXT=$(jq -er .text <<<"$output")
  MCP_ERROR=$(jq -r '.error | booleans | tostring' <<<"$output")
}

expect_mcp() {
  local request=$1 expected=$2 expected_error=${3:-false}
  mcp "$request"
  [[ $MCP_TEXT == "$expected" && $MCP_ERROR == "$expected_error" ]] ||
    fail "MCP $request returned '$MCP_TEXT' (error=$MCP_ERROR), expected '$expected' (error=$expected_error)"
}

observer_token=$(curl -fsS -H 'Content-Type: application/json' --data-binary @- \
  "$hs/_matrix/client/v3/login" <<'JSON' | jq -er .access_token
{"type":"m.login.password","identifier":{"type":"m.id.user","user":"living"},"password":"fixture-living-password"}
JSON
)
observer() {
  local method=$1 path=$2 data=${3-}
  if [[ $method == GET ]]; then
    curl -fsS -H "Authorization: Bearer $observer_token" "$hs/_matrix/client/v3/$path"
  else
    curl -fsS -H "Authorization: Bearer $observer_token" -H 'Content-Type: application/json' \
      -X "$method" --data-binary "$data" "$hs/_matrix/client/v3/$path"
  fi
}

timeline() { observer GET "rooms/$1/messages?dir=b&limit=100"; }
event_for_body() {
  local room=$1 body=$2 sender=$3
  timeline "$room" | jq -cer --arg body "$body" --arg sender "$sender" '
    [.chunk[] | select(.type=="m.room.message" and .sender==$sender and .content.body==$body)]
    | select(length==1) | .[0]'
}
unique_invite() {
  local invites
  for _ in $(seq 1 100); do
    invites=$(observer GET 'sync?timeout=0' | jq -c '.rooms.invite // {} | keys')
    if [[ $(jq length <<<"$invites") -ge $1 ]]; then
      jq -er --argjson count "$1" 'select(length==$count) | .[0]' <<<"$invites"
      return
    fi
    sleep .05
  done
  fail 'human invitation did not arrive'
}
join_invite() {
  local room=$1
  observer POST "rooms/$room/join" '{}' >/dev/null
}
human_comment() {
  local room=$1 root=$2 body=$3 transaction=$4 content
  content=$(jq -nc --arg body "$body" --arg root "$root" \
    '{msgtype:"m.text",body:$body,"m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}}')
  observer PUT "rooms/$room/send/m.room.message/$transaction" "$content" | jq -er .event_id
}
wait_inbox() {
  local body=$1 answer
  for _ in $(seq 1 200); do
    mcp 'Inbox.10'
    answer=$MCP_TEXT
    if [[ $MCP_ERROR == false && $answer == *"«$body»"* ]]; then
      printf '%s' "$answer"
      return
    fi
    sleep .05
  done
  fail "inbound comment did not appear in Direction Inbox: $body"
}
inbox_fields() {
  local listing=$1 body=$2 prefix='InboxListed.[ { ' marker before after row
  marker="«$body»"
  [[ $listing == *"$marker"* ]] || fail "inbox did not name exact comment: $listing"
  before=${listing%%"$marker"*}
  after=${listing#*"$marker"}
  row=${before##*' } { '}
  row=${row#"$prefix"}
  row=${row% }
  [[ $after == ' Unanswered }'* ]] || fail "inbox comment is not unanswered: $listing"
  REPLY_HANDLE=${row%% *}
  row=${row#*«}
  REPLY_SUBJECT=${row%%»*}
  [[ -n $REPLY_HANDLE ]] || fail 'inbox returned an empty comment reference'
}
assert_reply_event() {
  local event_id=$1 room=$2 root=$3 target=$4 body=$5 historical=${6:-false}
  observer GET "rooms/$room/event/$event_id" | jq -e \
    --arg event "$event_id" --arg room "$room" --arg root "$root" --arg target "$target" \
    --arg body "$body" --arg living '@living:localhost' --argjson historical "$historical" '
      .event_id==$event and .room_id==$room and .sender=="@bot:localhost" and
      .type=="m.room.message" and .content.body==$body and .content.msgtype=="m.text" and
      (if $historical then
        .content["m.mentions"]=={user_ids:[$living]} and
        .content["m.relates_to"]=={rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$target}}
       else
        .content["m.mentions"]=={} and
        .content["m.relates_to"].rel_type=="m.thread" and
        .content["m.relates_to"].event_id==$root and
        (.content["m.relates_to"] as $rel | (($rel | has("is_falling_back") | not) or $rel.is_falling_back==false)) and
        .content["m.relates_to"]["m.in_reply_to"]=={event_id:$target}
       end)' >/dev/null || fail 'reply did not have the expected event, root, direct target, fallback and mentions'
}
assert_standalone_root() {
  local room=$1 root=$2 body=$3
  observer GET "rooms/$room/event/$root" | jq -e --arg room "$room" --arg root "$root" --arg body "$body" \
    '.event_id==$root and .room_id==$room and .sender=="@bot:localhost" and .type=="m.room.message" and .content.body==$body and (.content|has("m.relates_to")|not) and .content["m.mentions"]=={user_ids:["@living:localhost"]}' >/dev/null ||
    fail 'root is not a standalone, human-addressed post'
}
assert_human_comment() {
  local event_id=$1 room=$2 root=$3 body=$4
  observer GET "rooms/$room/event/$event_id" | jq -e \
    --arg event "$event_id" --arg room "$room" --arg root "$root" --arg body "$body" \
    '.event_id==$event and .room_id==$room and .sender=="@living:localhost" and
     .type=="m.room.message" and .content.body==$body and .content["m.mentions"]=={} and
     .content["m.relates_to"]=={rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}' >/dev/null ||
    fail 'human comment was not seeded under the bot root'
}

hold_and_stop() {
  local package=$1 intake status=0
  "$package/bin/communication-meta" HoldIntake >/dev/null
  intake() { "$package/bin/communication-meta" ReadIntake | tr -d '[:space:]'; }
  for _ in $(seq 1 200); do
    [[ $(intake) == 'IntakeRead.{Held[][]CheckpointKept[]}' ]] && break
    sleep .05
  done
  [[ $(intake) == 'IntakeRead.{Held[][]CheckpointKept[]}' ]] || fail "fixture intake did not settle before package switch: $(intake)"
  kill "$pair_pid"
  wait "$pair_pid" || status=$?
  [[ $status == 1 ]] && grep -qF 'launcher told to end: SIGTERM' "$scratch/pair.log" ||
    fail 'fixture launcher did not acknowledge the requested stop'
  pair_pid=
}

# First generate a real incumbent receipt, from the pinned 0.8.4 executable,
# in the same pair store and Tuwunel database that the candidate will reopen.
start_pair "$incumbent"
configure_pair "$incumbent"
legacy_subject='Legacy GCSM root'
legacy_root_body='The incumbent opened this thread.'
legacy_root_send=$("$incumbent/bin/communication" "CommunicateReferenced.{ { Direction System } «$legacy_subject» «$legacy_root_body» }")
[[ $legacy_root_send == CommunicatedReferenced.* ]] || fail "0.8.4 could not seed its Direction root: $legacy_root_send"
legacy_room=$(unique_invite 1)
join_invite "$legacy_room"
legacy_root=$(event_for_body "$legacy_room" "$legacy_subject"$'\n\n'"$legacy_root_body" '@bot:localhost' | jq -er .event_id)
assert_standalone_root "$legacy_room" "$legacy_root" "$legacy_subject"$'\n\n'"$legacy_root_body"
legacy_comment='A human comment for the old reply path.'
legacy_target=$(human_comment "$legacy_room" "$legacy_root" "$legacy_comment" gcsm-legacy-comment)
assert_human_comment "$legacy_target" "$legacy_room" "$legacy_root" "$legacy_comment"
legacy_listing=$(wait_inbox "$legacy_comment")
inbox_fields "$legacy_listing" "$legacy_comment"
legacy_handle=$REPLY_HANDLE legacy_subject_line=$REPLY_SUBJECT
legacy_answer='The incumbent answer retains its old wire shape.'
mcp "Reply.{ $legacy_handle «$legacy_subject_line» «$legacy_answer» }" "$incumbent"
[[ $MCP_ERROR == false && $MCP_TEXT == Replied.* ]] || fail "0.8.4 actual Direction Reply failed: $MCP_TEXT"
legacy_receipt=${MCP_TEXT#Replied.}
legacy_event=$(event_for_body "$legacy_room" "$legacy_answer" '@bot:localhost' | jq -er .event_id)
assert_reply_event "$legacy_event" "$legacy_room" "$legacy_root" "$legacy_target" "$legacy_answer" true
mcp "VerifyReply.$legacy_receipt" "$incumbent"
[[ $MCP_ERROR == false && $MCP_TEXT == "ReplyVerified.{ $legacy_receipt $legacy_handle }" ]] ||
  fail '0.8.4 could not independently verify its actual reply receipt'
hold_and_stop "$incumbent"

# The candidate opens the same persisted account/receipt store.
start_pair "$candidate"
[[ $("$candidate/bin/communication-meta" ReadIntake | tr -d '[:space:]') == 'IntakeRead.{Held[][]CheckpointKept[]}' ]] ||
  fail 'candidate did not reopen the incumbent checkpoint'
"$candidate/bin/communication-meta" ResumeIntake | grep -q '^IntakeResumed' || fail 'candidate could not resume incumbent checkpoint'
mcp "VerifyReply.$legacy_receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == "ReplyVerified.{ $legacy_receipt $legacy_handle }" ]] ||
  fail 'candidate did not read the historical 0.8.4 reply receipt'
mcp 'Inbox.10'
[[ $MCP_ERROR == false && $MCP_TEXT == *"$legacy_comment"* && $MCP_TEXT == *Answered.* ]] ||
  fail "historical replied comment was not preserved in Inbox after upgrade: $MCP_TEXT (error=$MCP_ERROR)"
# The upgraded reader still rejects a legacy receipt whose compatibility flag
# was changed, before accepting the unchanged historical fallback event.
jq -nc --arg event "$legacy_event" '{event_id:$event,mode:"fallback-number"}' > "$mutation"
expect_mcp "VerifyReply.$legacy_receipt" CommunicateRefused.ReplyMismatch false
rm -f "$mutation"
assert_reply_event "$legacy_event" "$legacy_room" "$legacy_root" "$legacy_target" "$legacy_answer" true

# A candidate root alone pings the living recipient. An append is a
# falling-back m.thread event and never introduces an audience mention.
candidate_root_text='The candidate opened this thread.'
mcp "Send.Thread.«$candidate_root_text»"
[[ $MCP_ERROR == false && $MCP_TEXT =~ ^ThreadStarted\.([0-9a-f]+)$ ]] || fail "candidate thread start failed: $MCP_TEXT"
candidate_thread=${BASH_REMATCH[1]}
candidate_room=$legacy_room
candidate_root=$(event_for_body "$candidate_room" "$candidate_root_text" '@bot:localhost' | jq -er .event_id)
assert_standalone_root "$candidate_room" "$candidate_root" "$candidate_root_text"
candidate_continuation='A quiet continuation in the candidate thread.'
mcp "Send.InThread.{ $candidate_thread «$candidate_continuation» }"
[[ $MCP_ERROR == false && $MCP_TEXT =~ ^ThreadPosted\.([0-9a-f]+)$ ]] || fail "candidate continuation failed: $MCP_TEXT"
continuation_receipt=${MCP_TEXT#ThreadPosted.}
continuation_event=$(event_for_body "$candidate_room" "$candidate_continuation" '@bot:localhost')
continuation_id=$(jq -er .event_id <<<"$continuation_event")
jq -e --arg root "$candidate_root" --arg body "$candidate_continuation" '
  .content.body==$body and .content["m.mentions"]=={} and .content["m.relates_to"]==
  {rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}' \
  <<<"$continuation_event" >/dev/null || fail 'Send.InThread did not preserve continuation relation and empty mentions'
mcp "VerifyThreadPost.$continuation_receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == "ThreadPostVerified.{ $continuation_receipt $candidate_thread }" ]] ||
  fail 'candidate continuation receipt did not verify'

# File posting is another ordinary continuation path: its root addresses the
# living, while every file part remains a falling-back child of the preceding
# event.  Keep this on the real homeserver; only later receipt reads use the
# controlled readback wrapper.
file_path=$scratch/continuation.md
file_subject='A file continuation'
file_summary='The file remains an append, not a direct reply.'
file_body='The file continuation body.'
printf '%s\n' "$file_body" > "$file_path"
file_send=$("$candidate/bin/communication" "CommunicateFileReferenced.{ { { Direction System } «$file_subject» «$file_summary» } «$file_path» }")
[[ $file_send == CommunicatedFileReferenced.* ]] || fail "candidate file continuation failed: $file_send"
file_room=$legacy_room
file_root_event=$(event_for_body "$file_room" "$file_subject"$'\n\n'"$file_summary" '@bot:localhost')
file_root=$(jq -er .event_id <<<"$file_root_event")
assert_standalone_root "$file_room" "$file_root" "$file_subject"$'\n\n'"$file_summary"
file_part_event=$(event_for_body "$file_room" "$file_body" '@bot:localhost')
jq -e --arg root "$file_root" --arg body "$file_body" '
  .content.body==$body and .content["m.mentions"]=={} and
  .content["m.relates_to"]=={rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}' \
  <<<"$file_part_event" >/dev/null || fail 'file continuation did not preserve fallback relation and empty mentions'

candidate_comment='A human comment for the candidate reply path.'
candidate_target=$(human_comment "$candidate_room" "$candidate_root" "$candidate_comment" gcsm-candidate-comment)
assert_human_comment "$candidate_target" "$candidate_room" "$candidate_root" "$candidate_comment"
candidate_listing=$(wait_inbox "$candidate_comment")
inbox_fields "$candidate_listing" "$candidate_comment"
candidate_handle=$REPLY_HANDLE candidate_subject_line=$REPLY_SUBJECT
candidate_answer='A new reply is directly beneath the human comment.'
mcp "Reply.{ $candidate_handle «$candidate_subject_line» «$candidate_answer» }"
[[ $MCP_ERROR == false && $MCP_TEXT == Replied.* ]] || fail "candidate actual Direction Reply failed: $MCP_TEXT"
candidate_receipt=${MCP_TEXT#Replied.}
candidate_event=$(event_for_body "$candidate_room" "$candidate_answer" '@bot:localhost' | jq -er .event_id)
assert_reply_event "$candidate_event" "$candidate_room" "$candidate_root" "$candidate_target" "$candidate_answer"
posts_before_readback=$(timeline "$candidate_room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length')

# The independent reader is made wrong only in the wrapper's successful GET
# answer. Each mismatch remains a normal MCP text reply, not an MCP error.
for mode in fallback-true fallback-string fallback-number mentioned-user mentioned-room wrong-event wrong-sender wrong-root wrong-target wrong-rel-type omit-mentions; do
  jq -nc --arg event "$candidate_event" --arg mode "$mode" '{event_id:$event,mode:$mode}' > "$mutation"
  expect_mcp "VerifyReply.$candidate_receipt" CommunicateRefused.ReplyMismatch false
  mcp 'Inbox.10'
  [[ $MCP_ERROR == false && $MCP_TEXT == *"$candidate_comment"* && $MCP_TEXT == *Answered.* ]] ||
    fail 'reply mismatch changed Inbox answered status'
  rm -f "$mutation"
done
# A direct relation may omit the compatibility fallback field entirely.
jq -nc --arg event "$candidate_event" '{event_id:$event,mode:"omit-fallback"}' > "$mutation"
expect_mcp "VerifyReply.$candidate_receipt" "ReplyVerified.{ $candidate_receipt $candidate_handle }" false
rm -f "$mutation"
reads_before=$(wc -l < "$matrix_reads")
expect_mcp "VerifyReply.$candidate_receipt" "ReplyVerified.{ $candidate_receipt $candidate_handle }" false
[[ $(wc -l < "$matrix_reads") -eq $((reads_before + 1)) ]] || fail 'successful verification did not read exactly its event'
[[ $(timeline "$candidate_room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length') == "$posts_before_readback" ]] ||
  fail 'reply verification posted a Matrix event'

# Unknown receipts and invented inbox references cause no homeserver reads
# or writes. Their established scoped grammar and refusal behavior remain.
reads_before=$(wc -l < "$matrix_reads")
posts_before=$(timeline "$candidate_room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length')
expect_mcp 'VerifyReply.ffffffff' CommunicateRefused.UnknownReplyReceipt false
[[ $(wc -l < "$matrix_reads") -eq $reads_before ]] || fail 'unknown reply receipt caused a Matrix read'
mcp 'Reply.{ ffffffff «forged» «This must not be sent.» }'
[[ $MCP_TEXT == 'Unknown message reference.' && $MCP_ERROR == true ]] || fail 'forged comment reference changed its scoped refusal'
[[ $(wc -l < "$matrix_reads") -eq $reads_before ]] || fail 'forged comment reference caused a Matrix read'
[[ $(timeline "$candidate_room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length') == "$posts_before" ]] ||
  fail 'forged comment reference posted a Matrix event'

# Both historical and new receipts survive candidate restart; the old event
# still proves the historical fallback+mention contract after recovery.
hold_and_stop "$candidate"
start_pair "$candidate"
[[ $("$candidate/bin/communication-meta" ReadIntake | tr -d '[:space:]') == 'IntakeRead.{Held[][]CheckpointKept[]}' ]] ||
  fail 'candidate restart lost its settled checkpoint'
"$candidate/bin/communication-meta" ResumeIntake | grep -q '^IntakeResumed' || fail 'candidate restart could not resume'
mcp "VerifyReply.$legacy_receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == "ReplyVerified.{ $legacy_receipt $legacy_handle }" ]] || fail 'restart lost legacy receipt verification'
mcp "VerifyReply.$candidate_receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == "ReplyVerified.{ $candidate_receipt $candidate_handle }" ]] || fail 'restart lost candidate receipt verification'
assert_reply_event "$legacy_event" "$legacy_room" "$legacy_root" "$legacy_target" "$legacy_answer" true
assert_reply_event "$candidate_event" "$candidate_room" "$candidate_root" "$candidate_target" "$candidate_answer"
echo 'GCSM_TUWUNEL_OK: 0.8.4 legacy reply, candidate direct thread target, isolated readback refusals, scoped no-effects and restart receipts'
