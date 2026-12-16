#!/usr/bin/env bash
# Real released 0.9.1, synthetic Matrix room and Flow receiver, real successor.
set -Eeuo pipefail
trap 'printf "XIZD fixture stopped at line %s\n" "$LINENO" >&2' ERR
candidate=${1:?candidate package}
incumbent=${2:?incumbent 0.9.1 package}
boundary=${3:?before|after}
[[ $boundary == before || $boundary == after ]]
scratch=$(mktemp -d)
hs=http://127.0.0.1:8008
homeserver_pid=
pair_pid=
active_package=
fail() { echo "XIZD: $*" >&2; exit 1; }
stop_pair() {
  if [[ -n $pair_pid ]]; then
    kill "$pair_pid" 2>/dev/null || :
    wait "$pair_pid" 2>/dev/null || :
    pair_pid=
  fi
}
cleanup() {
  stop_pair
  if [[ -n $homeserver_pid ]]; then
    kill "$homeserver_pid" 2>/dev/null || :
    wait "$homeserver_pid" 2>/dev/null || :
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT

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
set -eu
printf '%s\n' "\$1" >> "$scratch/flow-calls"
if [[ -e $scratch/block-flow ]]; then
  touch "$scratch/flow-entered"
  while [[ -e $scratch/block-flow ]]; do sleep .02; done
fi
printf '%s\n' 'SendAccepted.{ fixture 1 Queued }'
FLOW
chmod +x "$scratch/flow"
: > "$scratch/flow-calls"

# Test-only barriers on the real sync invocation and the real Flow
# request, respectively. Never manufacture a barrier marker.
export XIZD_SYNC_FENCE=$scratch
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'WRAPPER'
set -Eeuo pipefail
request=$(cat)
client=$(cat "$XIZD_MATRIX_TARGET_FILE")
fence=$XIZD_SYNC_FENCE
if [[ ${1-} == sync ]]; then
  since=$(jq -r '.since // ""' <<<"$request")
  printf '%s\n' "$since" >> "$fence/sync-positions"
  if [[ -e $fence/block-sync ]]; then
    printf '%s\n' "$since" > "$fence/sync-entered"
    while [[ -e $fence/block-sync ]]; do sleep .02; done
  fi
  response=$("$client" "$@" <<<"$request")
  if [[ -e $fence/target-event ]] && jq -e --arg id "$(cat "$fence/target-event")" \
       '.answered.rooms.join[]?.timeline.events[]? | select(.event_id==$id)' <<<"$response" >/dev/null; then
    jq -er '.answered.next_batch' <<<"$response" > "$fence/after-cursor"
    printf '%s\n' "$since" > "$fence/before-cursor"
  fi
  printf '%s\n' "$response"
else
  exec "$client" "$@" <<<"$request"
fi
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
export XIZD_MATRIX_TARGET_FILE=$scratch/current-matrix

tool_configuration='{ { direction_matrix «Post and answer Matrix messages as Direction.» «Inbox.<limit>, Reply.{ <reference> <subject> <text> }, VerifyReply.<receipt>, Send.Thread.<description>, Send.InThread.{ <thread> <text> }, or VerifyThreadPost.<receipt>.» } { Direction System } }'

start_pair() {
  active_package=$1
  printf '%s\n' "$active_package/bin/communication-matrix" > "$XIZD_MATRIX_TARGET_FILE"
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
    'Device.XIZD' "FlowProgram.«$scratch/flow»" Listening.2 CallTimeout.30 Pause.1 Choosing.Everyone \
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
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"xizd-reconciliation",version:"1"}}},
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

meta() { "$active_package/bin/communication-meta" "$1"; }
compact_intake() { meta ReadIntake | tr -d '[:space:]'; }
wait_for_file() {
  local f=$1
  for _ in $(seq 1 250); do
    [[ -e $f ]] && return
    sleep .05
  done
  fail "barrier not reached: ${f##*/}"
}
digest() { b3sum "$1" | cut -d' ' -f1; }

start_pair "$incumbent"
configure_pair "$incumbent"
mcp 'Send.Thread.«XIZD fixture root»'
[[ $MCP_ERROR == false && $MCP_TEXT == ThreadStarted.* ]] || fail "thread seed: $MCP_TEXT"
reference=${MCP_TEXT#ThreadStarted.}
room=$(unique_invite 1)
join_invite "$room"
root=$(event_for_body "$room" 'XIZD fixture root' '@bot:localhost' | jq -er .event_id)
mcp "Send.InThread.{ $reference «XIZD fixture receipt» }"
[[ $MCP_ERROR == false && $MCP_TEXT == ThreadPosted.* ]] || fail "receipt seed: $MCP_TEXT"
receipt=${MCP_TEXT#ThreadPosted.}
mcp "VerifyThreadPost.$receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == ThreadPostVerified.* ]] || fail "receipt readback: $MCP_TEXT"
receipt_readback=$MCP_TEXT

human_comment "$room" "$root" 'XIZD earlier Inbox item.' seed >/dev/null
wait_inbox 'XIZD earlier Inbox item.' >/dev/null
for _ in $(seq 1 200); do
  [[ -s $scratch/flow-calls ]] && break
  sleep .05
done
[[ -s $scratch/flow-calls ]] || fail 'seed did not reach synthetic Flow'
if [[ $boundary == before ]]; then
  touch "$scratch/block-sync"
  wait_for_file "$scratch/sync-entered"
  expected_cursor=$(cat "$scratch/sync-entered")
else
  # Publish the event ID before allowing its actual blocked sync to run.
  touch "$scratch/block-sync" "$scratch/block-flow"
  wait_for_file "$scratch/sync-entered"
  human_comment "$room" "$root" 'XIZD cursor-written Inbox item.' later > "$scratch/target-event"
  rm -f "$scratch/block-sync"
  wait_for_file "$scratch/flow-entered"
  [[ -s $scratch/before-cursor && -s $scratch/after-cursor ]] || fail 'missing actual Matrix cursor transition'
  expected_cursor=$(cat "$scratch/after-cursor")
  [[ $expected_cursor != "$(cat "$scratch/before-cursor")" ]] || fail 'Matrix did not advance'
fi
[[ -n $expected_cursor ]] || fail 'no earlier checkpoint was kept'

meta HoldIntake >/dev/null
held=$(compact_intake)
call_pattern='^IntakeRead\.\{Held\[\{([0-9]+)MatrixBatch\}\]\[\]CheckpointKept\[\]\}$'
[[ $held =~ $call_pattern ]] || fail "wrong active held call: $held"
id=${BASH_REMATCH[1]}
flow_attempts=$(wc -l < "$scratch/flow-calls")
stop_pair
rm -f "$scratch/block-sync" "$scratch/block-flow"

start_pair "$incumbent"
[[ $(compact_intake) == "IntakeRead.{Held[][{${id}MatrixBatch}]CheckpointKept[]}" ]] ||
  fail "reopened incumbent did not keep the exact orphan: $(compact_intake)"
mcp 'Inbox.10'
[[ $MCP_ERROR == false && $MCP_TEXT == InboxListed.* ]] || fail "held Inbox unavailable"
kept_inbox=$MCP_TEXT
if [[ $boundary == after ]]; then
  [[ $kept_inbox == *'XIZD cursor-written Inbox item.'* ]] || fail 'cursor-written event was not kept'
fi
stop_pair

source=$scratch/sealed.matrix
output=$scratch/reconciled.matrix
cp "$place/communication.matrix" "$source"
chmod 0400 "$source"
original=$(digest "$source")
recovery=$candidate/bin/communication-reconcile
inspection=$("$recovery" "Inspect.{ «$source» $id }")
[[ $inspection == Inspected.*"$expected_cursor"* ]] || fail "wrong private inspected cursor: $inspection"
seal=${inspection#Inspected.}
[[ $seal == *"$original"* ]] || fail 'seal digest diff'
witness=$scratch/witness
printf 'Synthetic inspected %s checkpoint boundary, retained cursor %s, received notice count %s.\n' \
  "$boundary" "$expected_cursor" "$flow_attempts" > "$witness"
witness_digest=$(digest "$witness")
request() {
  "$recovery" "Reconcile.{ «$1» «$2» «$witness» { $3 $4 } }"
}
[[ $(request "$source" "$output" "$seal" "$original") == RecoveryRefused.WitnessChanged ]] ||
  fail 'tampered witness accepted'
[[ ! -e $output ]] || fail 'witness refusal created output'
wrong_seal=${seal/"$original"/"$witness_digest"}
[[ $(request "$source" "$output" "$wrong_seal" "$witness_digest") == RecoveryRefused.SealChanged ]] ||
  fail 'wrong seal accepted'
[[ ! -e $output ]] || fail 'seal refusal created output'
wrong_cursor=${seal/"$expected_cursor"/different-fixture-cursor}
[[ $(request "$source" "$output" "$wrong_cursor" "$witness_digest") == RecoveryRefused.BoundaryChanged ]] ||
  fail 'changed cursor was not refused'
[[ ! -e $output ]] || fail 'boundary refusal created output'
[[ $("$recovery" "Inspect.{ «$source» $((id + 1)) }") == RecoveryRefused.NotExactHeldBatch ]] ||
  fail 'inspected wrong call'
typed=$(request "$source" "$output" "$seal" "$witness_digest")
[[ $typed == Reconciled.* && -s $output ]] || fail "reconciliation did not produce an image: $typed"
result_digest=$(digest "$output")
[[ $(request "$output" "$scratch/repeat.matrix" "$seal" "$witness_digest") == AlreadyReconciled.* ]] ||
  fail 'idempotent readback did not return the receipt'
[[ $(request "$source" "$output" "$seal" "$witness_digest") == RecoveryRefused.CannotWrite ]] ||
  fail 'existing output was not protected'
[[ $(digest "$output") == "$result_digest" && $(digest "$source") == "$original" &&
   ! -e $scratch/repeat.matrix ]] || fail 'a repeat or refusal changed the sealed bytes'
conflict=$scratch/conflict
cp "$witness" "$conflict"
printf 'Conflicting review.\n' >> "$witness"
conflicting_digest=$(digest "$witness")
[[ $(request "$output" "$scratch/conflict.matrix" "$seal" "$conflicting_digest") == RecoveryRefused.ConflictingReceipt ]] ||
  fail 'changed approval was treated as the published receipt'
[[ ! -e $scratch/conflict.matrix ]] || fail 'conflicting approval wrote an image'

cp "$output" "$place/communication.matrix"
chmod 0600 "$place/communication.matrix"
start_pair "$candidate"
[[ $(compact_intake) == 'IntakeRead.{Held[][]CheckpointKept[]}' ]] ||
  fail "adopted image is not Held and clear: $(compact_intake)"
mcp 'Inbox.10'
[[ $MCP_ERROR == false && $MCP_TEXT == "$kept_inbox" ]] || fail 'Inbox changed during reconciliation'
: > "$scratch/sync-positions"
resume=$(meta ResumeIntake)
[[ $resume == IntakeResumed.* ]] || fail "resume: $resume"
for _ in $(seq 1 250); do
  [[ -s $scratch/sync-positions ]] && break
  sleep .05
done
[[ $(head -1 "$scratch/sync-positions") == "$expected_cursor" ]] ||
  fail 'first actual sync did not use the retained cursor'
mcp "VerifyThreadPost.$receipt"
[[ $MCP_ERROR == false && $MCP_TEXT == "$receipt_readback" ]] || fail 'existing reply receipt changed'
mcp "Send.InThread.{ $reference «Fresh post after XIZD synthetic recovery» }"
[[ $MCP_ERROR == false && $MCP_TEXT == ThreadPosted.* ]] || fail 'new posting remained gated'
event_for_body "$room" 'Fresh post after XIZD synthetic recovery' '@bot:localhost' >/dev/null
[[ $(wc -l < "$scratch/flow-calls") == "$flow_attempts" ]] || fail 'existing Matrix event became a new Flow notice'
echo "XIZD_RECOVERY_OK $boundary: authentic 0.9.1, immutable seal, exact retained cursor, held atomic settle, repetition/refusals, no replay, prior receipt+Inbox preserved, new post after separate resume"
