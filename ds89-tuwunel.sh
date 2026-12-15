#!/usr/bin/env bash
# Exact packaged Direction MCP and independent client against a throwaway
# Tuwunel. This check is run in a Nix network sandbox.
set -Eeuo pipefail
trap 'printf "DS89 fixture stopped at line %s\n" "$LINENO" >&2' ERR

package=${1:?candidate package}
incumbent=${2:?old package}
scratch=$(mktemp -d)
hs=http://127.0.0.1:8008
homeserver_pid=
pair_pid=
cleanup() {
  for pid in "$pair_pid" "$homeserver_pid"; do
    if [[ -n $pid ]]; then
      kill "$pid" 2>/dev/null || :
      wait "$pid" 2>/dev/null || :
    fi
  done
}
trap cleanup EXIT
fail() { echo "DS89: $*" >&2; exit 1; }

# This account and password exist only inside this check.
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
chmod +x "$scratch/secret"
env_program=$(command -v env)
export COMMUNICATION_INGRESS_ROUTES_FILE=$scratch/routes
printf '{ «%s» FLOW_SOCKET «%s» ShortReference }\n' "$env_program" "$scratch/no-flow.sock" > "$COMMUNICATION_INGRESS_ROUTES_FILE"
export HOME=$scratch/home XDG_CONFIG_HOME=$scratch/config XDG_RUNTIME_DIR=$scratch/run
run=$XDG_RUNTIME_DIR/nexus/p
place=$scratch/place
mkdir -p "$XDG_CONFIG_HOME/nexus" "$run" "$place"
printf '{ p }\n' > "$XDG_CONFIG_HOME/nexus/communication.datom"

start_pair() {
  "$package/bin/communication-pair" "{ p «$run» «$place» }" > "$scratch/pair.log" 2>&1 &
  pair_pid=$!
  for _ in $(seq 1 200); do
    if [[ -S $run/communication-meta-translator.sock ]] &&
       "$package/bin/communication-meta" Show 2>/dev/null | grep -q '^Shown'; then
      return
    fi
    kill -0 "$pair_pid" 2>/dev/null || fail 'packaged pair stopped before readiness'
    sleep .05
  done
  fail 'packaged pair not ready'
}
start_pair
for setting in \
  'Credential.Password.machine' "SecretReader.«$scratch/secret»" 'Living.«@living:localhost»' \
  'Device.DS89' "FlowProgram.«$env_program»" Listening.2 CallTimeout.30 Pause.1 Choosing.Everyone \
  "Renderer.{ «$package/bin/communication-render» [ «{ default white 2 16 }» ] }" \
  "MatrixClient.«$package/bin/communication-matrix»" OutputLimit.8388608
do
  answer=$("$package/bin/communication-meta" "Configure.$setting")
  [[ $answer == Configured.* ]] || fail "fixture configuration failed: ${setting%%.*}"
done

observer_token=$(curl -fsS -H 'Content-Type: application/json' --data-binary @- \
  "$hs/_matrix/client/v3/login" <<'JSON' | jq -er .access_token
{"type":"m.login.password","identifier":{"type":"m.id.user","user":"living"},"password":"fixture-living-password"}
JSON
)
observer() {
  curl -fsS -H 'Content-Type: application/json' -H @- -X "$1" \
    "$hs/_matrix/client/v3/$2" ${3:+--data-binary} ${3:+"$3"} \
    <<<"Authorization: Bearer $observer_token"
}

tool_configuration='{ { direction_matrix «Start a brief Matrix thread and post under it.» «Send.Thread.<description>, Send.InThread.{ <thread> <text> }, VerifyThreadPost.<receipt>.» } { Direction System } }'
mcp() {
  local request=$1 executable=${2:-$package/bin/communication-reference-mcp}
  jq -nc --arg request "$request" '
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"ds89-tuwunel",version:"1"}}},
    {jsonrpc:"2.0",method:"notifications/initialized"},
    {jsonrpc:"2.0",id:2,method:"tools/list"},
    {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:"direction_matrix",arguments:{request:$request}}}' |
    "$executable" "$tool_configuration" |
    jq -ers 'select(any(.[]; .id==2 and ([.result.tools[].name]==["direction_matrix"]))) |
      .[] | select(.id==3) | .result.content[0].text'
}

brief='Deployment summary'
text=$'The detailed result is **inside** the thread.\nSecond line.'
started=$(mcp "Send.Thread.«$brief»")
[[ $started =~ ^ThreadStarted\.([0-9a-f]+)$ ]] || fail "thread start returned: $started"
thread=${BASH_REMATCH[1]}
room=$(observer GET 'sync?timeout=0' | jq -er '.rooms.invite | keys | select(length==1) | .[0]')
observer POST "rooms/$room/join" '{}' >/dev/null
timeline() { observer GET "rooms/$room/messages?dir=b&limit=100"; }
event_for() {
  timeline | jq -cer --arg body "$1" '
    [.chunk[] | select(.type=="m.room.message" and .sender=="@bot:localhost" and .content.body==$body)]
    | select(length==1) | .[0]'
}
message_ids() { timeline | jq -ec '[.chunk[] | select(.type=="m.room.message") | .event_id]'; }
root=$(event_for "$brief") || fail 'no unique brief-only root in Tuwunel'
root_id=$(jq -er .event_id <<<"$root")
observer GET "rooms/$room/event/$root_id" |
  jq -e --arg body "$brief" '
    .sender=="@bot:localhost" and .content.body==$body and
    (.content | has("m.relates_to") | not) and
    .content["m.mentions"]=={user_ids:["@living:localhost"]}' >/dev/null ||
  fail 'root is not the brief standalone post'
[[ $(message_ids | jq length) == 1 ]] || fail 'start posted more than one message'

posted=$(mcp "Send.InThread.{ $thread «$text» }")
[[ $posted =~ ^ThreadPosted\.([0-9a-f]+)$ ]] || fail "thread post returned: $posted"
receipt=${BASH_REMATCH[1]}
child=$(event_for "$text") || fail 'no unique body inside thread'
child_id=$(jq -er .event_id <<<"$child")
observer GET "rooms/$room/event/$child_id" |
  jq -e --arg root "$root_id" --arg body "$text" '
    .sender=="@bot:localhost" and .content.body==$body and
    .content["m.mentions"]=={} and .content["m.relates_to"]==
    {rel_type:"m.thread",event_id:$root,is_falling_back:true,"m.in_reply_to":{event_id:$root}}' >/dev/null ||
  fail 'child is not the expected content, relation or audience'
[[ $(message_ids | jq length) == 2 ]] || fail 'content added a loose or duplicate post'

# A different faculty's named root and a plain-room post are real handles
# but cannot authorize the Direction tool to append.
foreign=$("$package/bin/communication" 'StartThread.{ { Code Communication } «Another faculty’s root» }')
[[ $foreign =~ ^ThreadStarted\.([0-9a-f]+)$ ]] || fail 'foreign root fixture not created'
other=${BASH_REMATCH[1]}
direct=$(mcp 'Send.Room.«Separate room message in the fixture.»')
[[ $direct =~ ^CommunicatedReferenced\.([0-9a-f]+)$ ]] || fail 'room send changed'
room_post=${BASH_REMATCH[1]}
before=$(message_ids)
[[ $(mcp 'Send.Thread.« »') == CommunicateRefused.EmptyThreadDescription ]] || fail 'blank root was accepted'
for invalid in "$other" "$room_post" "$receipt" ffffffff; do
  [[ $(mcp "Send.InThread.{ $invalid «Do not post this.» }") == CommunicateRefused.UnknownThread ]] ||
    fail 'an unowned or non-root handle was accepted'
done
[[ $(mcp "VerifySend.$receipt") == CommunicateRefused.UnknownSendReceipt ]] || fail 'child verified as root'
[[ $(mcp "VerifyThreadPost.$thread") == CommunicateRefused.UnknownReplyReceipt ]] || fail 'root verified as child'

# Close and reopen the matched pair, then independently prove its kept
# receipt and the pre-reload client's read-only compatibility.
"$package/bin/communication-meta" HoldIntake >/dev/null
intake() { "$package/bin/communication-meta" ReadIntake | tr -d '[:space:]'; }
settled='IntakeRead.{Held[][]CheckpointKept[]}'
for _ in $(seq 1 100); do
  if [[ $(intake) == "$settled" ]]; then break; fi
  sleep .05
done
[[ $(intake) == "$settled" ]] || fail 'fixture intake did not settle'
kill "$pair_pid"
status=0
wait "$pair_pid" || status=$?
# This pinned shared launcher reports a requested TERM as exit 1 after
# reaping both children. Do not mistake an unrelated child failure for it.
[[ $status == 1 ]] && grep -qF 'launcher told to end: SIGTERM' "$scratch/pair.log" ||
  fail 'fixture launcher did not acknowledge the requested stop'
pair_pid=
start_pair
[[ $(intake) == "$settled" ]] || fail 'settled intake was not kept across restart'
"$package/bin/communication-meta" ResumeIntake | grep -q '^IntakeResumed' ||
  fail 'fixture intake did not resume'
[[ $(mcp "VerifyThreadPost.$receipt") == "ThreadPostVerified.{ $receipt $thread }" ]] || fail 'child verification did not name its exact root'
[[ $(mcp "VerifySend.$thread" "$incumbent/bin/communication-reference-mcp") == "SendVerified.$thread" ]] ||
  fail 'pre-reload client cannot verify the new root'
[[ $(mcp 'Inbox.10' "$incumbent/bin/communication-reference-mcp") == 'InboxListed.[]' ]] ||
  fail 'pre-reload client cannot read the inbox'
[[ $(message_ids) == "$before" ]] || fail 'verification or a refusal posted another message'
echo 'DS89_TUWUNEL_OK: brief-only root, silent threaded content, independent event/receipt readback, scoped refusals, restart, incumbent reads'
