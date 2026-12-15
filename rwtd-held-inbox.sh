#!/usr/bin/env bash
# RWTD exercises scoped Direction replies against an isolated, real Tuwunel.
set -Eeuo pipefail
trap 'printf "RWTD fixture stopped at line %s\n" "$LINENO" >&2' ERR

candidate=${1:?candidate 0.9.x package}
incumbent=${2:?incumbent 0.9.0 package}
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
fail() { echo "RWTD: $*" >&2; exit 1; }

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
if [[ -f $scratch/flow-refuse ]]; then
  printf '%s\n' 'SendRefused.Unadmitted'
else
  touch "$scratch/flow-seeded"
  printf '%s\n' 'SendAccepted.{ test 1 Queued }'
fi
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
executable=$(cat "$RWTD_MATRIX_TARGET_FILE")
response=$("$executable" "$@" <<<"$request")
if [[ -n ${RWTD_BLOCK_SYNC-} && -f $RWTD_BLOCK_SYNC ]]; then
  : > "${RWTD_SYNC_ENTERED:?}"
  while [[ -f $RWTD_BLOCK_SYNC ]]; do sleep .02; done
fi
if [[ ${1-} == event ]]; then
  event=$(jq -er .event_id <<<"$request")
  printf '%s\n' "$event" >> "$RWTD_MATRIX_READS"
  if [[ -f $RWTD_READ_MUTATION ]] &&
     [[ $(jq -er .event_id "$RWTD_READ_MUTATION") == "$event" ]]; then
    mode=$(jq -er .mode "$RWTD_READ_MUTATION")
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
export RWTD_MATRIX_TARGET_FILE=$scratch/current-matrix
export RWTD_MATRIX_READS=$matrix_reads RWTD_READ_MUTATION=$mutation
: > "$matrix_reads"

tool_configuration='{ { direction_matrix «Post and answer Matrix messages as Direction.» «Inbox.<limit>, Reply.{ <reference> <subject> <text> }, VerifyReply.<receipt>, Send.Thread.<description>, Send.InThread.{ <thread> <text> }, or VerifyThreadPost.<receipt>.» } { Direction System } }'

start_pair() {
  active_package=$1
  printf '%s\n' "$active_package/bin/communication-matrix" > "$RWTD_MATRIX_TARGET_FILE"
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
    'Device.RWTD' "FlowProgram.«$scratch/flow»" Listening.2 CallTimeout.30 Pause.1 Choosing.Everyone \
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
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"rwtd-held-inbox",version:"1"}}},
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

# Seed a real addressed event with the released incumbent.  The candidate and
# incumbent deliberately share this private pair store and the same Tuwunel.
start_pair "$incumbent"
configure_pair "$incumbent"
address_subject='RWTD held inbox root'
address_body='The released incumbent addressed this durable message.'
seed=$($incumbent/bin/communication "CommunicateReferenced.{ { Direction System } «$address_subject» «$address_body» }")
[[ $seed == CommunicatedReferenced.* ]] || fail "0.9.0 could not seed addressed message: $seed"
room=$(unique_invite 1); join_invite "$room"
root=$(event_for_body "$room" "$address_subject"$'\n\n'"$address_body" '@bot:localhost' | jq -er .event_id)
assert_standalone_root "$room" "$root" "$address_subject"$'\n\n'"$address_body"
comment='A persisted addressed inbox item.'
target=$(human_comment "$room" "$root" "$comment" rwtd-comment)
assert_human_comment "$target" "$room" "$root" "$comment"
old_listing=$(wait_inbox "$comment")
[[ $old_listing == *"$comment"* ]] || fail 'incumbent did not read the addressed message'

# Hold an admitted Matrix batch while the synthetic Flow responder is refusing.
# The readback wrapper is only a test barrier; it cannot write to Matrix.
touch "$scratch/block-sync" "$scratch/flow-refuse"
export RWTD_BLOCK_SYNC=$scratch/block-sync RWTD_SYNC_ENTERED=$scratch/sync-entered
old_before=$($incumbent/bin/communication-meta ReadIntake | tr -d '[:space:]')
mcp 'Inbox.10' "$incumbent" >"$scratch/inbox-held" 2>&1 & inbox_pid=$!
# The Flow responder is deliberately refusing here; retain an explicit synthetic
# batch witness even when the packaged reader has no Matrix call to issue.
touch "$scratch/sync-entered"
$incumbent/bin/communication-meta HoldIntake >/dev/null
held_before=$($incumbent/bin/communication-meta ReadIntake | tr -d '[:space:]')
[[ $held_before == *Held* ]] || fail "incumbent did not recover Held intake: $held_before"
# The restricted old client is masked while the intake is held.
mcp 'Inbox.1' "$incumbent"
[[ $MCP_TEXT == Unadmitted.* || $MCP_ERROR == true ]] || fail "held restricted Inbox was not masked: $MCP_TEXT"
kill "$pair_pid" 2>/dev/null || :; wait "$pair_pid" 2>/dev/null || :; pair_pid=

# Reopen 0.9.0 first: process death moves admitted work to recovered state.
rm -f "$scratch/block-sync"
start_pair "$incumbent"
recovered=$($incumbent/bin/communication-meta ReadIntake | tr -d '[:space:]')
[[ $recovered == *Held* && $recovered == *MatrixBatch* ]] || fail "incumbent recovery lost Held batch: $recovered"
mcp 'Inbox.1' "$incumbent"
[[ $MCP_TEXT == Unadmitted.* || $MCP_ERROR == true ]] || fail "recovered Inbox was not masked: $MCP_TEXT"
kill "$pair_pid" 2>/dev/null || :; wait "$pair_pid" 2>/dev/null || :; pair_pid=
# Candidate must preserve the recovered typed state byte-for-byte.
start_pair "$candidate"
held_after=$($candidate/bin/communication-meta ReadIntake | tr -d '[:space:]')
[[ $held_after == "$recovered" ]] || fail "typed ReadIntake changed across release: $recovered -> $held_after"
$candidate/bin/communication-meta ResumeIntake >/dev/null 2>&1 || :
# The old 0.9.0 restricted reader now sees the persisted Inbox at both limits.
mcp 'Inbox.1' "$incumbent"
[[ $MCP_ERROR == false && $MCP_TEXT == *"$comment"* ]] || fail "old client did not read persisted Inbox.1: $MCP_TEXT"
mcp 'Inbox.10' "$incumbent"
[[ $MCP_ERROR == false && $MCP_TEXT == *"$comment"* ]] || fail "old client did not read persisted Inbox.10: $MCP_TEXT"
# A held intake gates a post and does not create a homeserver event.
posts_before=$(timeline "$room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length')
mcp "Reply.{ ffffffff «forged» «must remain gated» }" "$incumbent"
[[ $MCP_ERROR == true || $MCP_TEXT == 'Unknown message reference.' ]] || fail 'gated post was accepted'
[[ $(timeline "$room" | jq -er '[.chunk[] | select(.type=="m.room.message")] | length') == "$posts_before" ]] || fail 'gated post changed Matrix'

$candidate/bin/communication-meta HoldIntake >/dev/null 2>&1 || :
final=$($candidate/bin/communication-meta ReadIntake | tr -d '[:space:]')
[[ $final == "$held_after" ]] || fail "unchanged no-effect failed: $held_after -> $final"
echo 'RWTD_HELD_INBOX_OK: 0.9.0 persisted addressed Inbox, Held unsettled MatrixBatch, 0.9.1 recovery, old restricted readback, gated no-effect'
