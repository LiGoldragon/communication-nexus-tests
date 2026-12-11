# The round trip of the Communication Nexus, in the build sandbox.
# A throwaway Tuwunel homeserver, the Nexus pair, and a "living" driven by curl.
# The pair signs in with the bot's password; a second pair, at a place of its
# own, signs in with an access token of the bot's.
set -euo pipefail

package=${1:?the Communication Nexus package}
state=$(mktemp -d)
port=8008
hs=http://127.0.0.1:$port
bot_password=botpassword

pids=()
cleanup() {
  set +e
  for pid in "${pids[@]:-}"; do
    [[ -n $pid ]] && kill "$pid" 2>/dev/null
  done
  wait 2>/dev/null
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# ---------------------------------------------------------------- 1. Tuwunel
cat > "$state/tuwunel.toml" <<TOML
[global]
server_name = "localhost"
database_path = "$state/db"
address = ["127.0.0.1"]
port = $port
allow_federation = false
dns_servers = ["127.0.0.1"]
rocksdb_direct_io = false
allow_registration = false
admin_execute = ["users create-user bot $bot_password", "users create-user living livingpassword"]
admin_execute_errors_ignore = false
log = "warn"
TOML

tuwunel -c "$state/tuwunel.toml" > "$state/tuwunel.log" 2>&1 &
tuwunel_pid=$!
pids+=("$tuwunel_pid")

ready=""
for i in $(seq 1 1200); do
  if curl -sf "$hs/_matrix/client/versions" > /dev/null; then ready=1; break; fi
  kill -0 "$tuwunel_pid" 2>/dev/null || { echo "tuwunel exited"; cat "$state/tuwunel.log"; exit 1; }
  sleep 0.1
done
[ -n "$ready" ] || { echo "tuwunel never answered"; cat "$state/tuwunel.log"; exit 1; }
echo "homeserver ready ($i polls)"

# POST/PUT/GET with JSON; prints the body; fails on a non-2xx answer
api() { # method path token [body]
  local m=$1 p=$2 t=$3 b=${4:-}
  local args=(-sS -X "$m" "$hs$p" -H 'Content-Type: application/json' -w '\n%{http_code}')
  [ -n "$t" ] && args+=(-H "Authorization: Bearer $t")
  [ -n "$b" ] && args+=(--data-binary "$b")
  local out code
  out=$(curl "${args[@]}")
  code=${out##*$'\n'}; out=${out%$'\n'*}
  if [ "${code:0:1}" != 2 ]; then echo "HTTP $code on $m $p: $out" >&2; return 1; fi
  printf '%s' "$out"
}

login() { # user password device
  local body r
  body=$(jq -nc --arg u "$1" --arg p "$2" --arg d "$3" \
    '{type:"m.login.password",identifier:{type:"m.id.user",user:$u},password:$p,device_id:$d,initial_device_display_name:$d}')
  for _ in $(seq 1 100); do
    if r=$(api POST /_matrix/client/v3/login "" "$body" 2>"$state/login.err"); then
      jq -r .access_token <<<"$r"; return 0
    fi
    sleep 0.1
  done
  cat "$state/login.err" >&2; cat "$state/tuwunel.log" >&2; return 1
}

# The bot's own session is the Nexus's, signed in by it; only the living is driven here.
liv=$(login living livingpassword LIVINGDEVICE)
echo "logged in: living"

# ------------------------------------------------- 2. the fake gopass and flow
# The entry `machine` keeps the bot's password, the entry `token` an access
# token of the bot's (written in step 10) and no login.
cat > "$state/gopass" <<GOPASS
#!$(command -v bash)
case "\$*" in
  'show -o machine') printf '%s\n' '$bot_password' ;;
  'show machine login') printf '%s\n' '@bot:localhost' ;;
  'show machine homeserver' | 'show token homeserver') printf '%s\n' '$hs' ;;
  'show -o token') cat '$state/token' ;;
  *) exit 1 ;;
esac
GOPASS
cat > "$state/flow" <<FLOW
#!$(command -v bash)
printf '%s\n' "\$1" >> '$state/flow.log'
printf '%s\n' 'SendAccepted.{ test 1 Queued }'
FLOW
chmod +x "$state/gopass" "$state/flow"
: > "$state/flow.log"

# ------------------------------------------------------------- 3. the pair
export XDG_RUNTIME_DIR=$state/run
export HOME=$state/home
export XDG_CONFIG_HOME=$state/config
mkdir -p "$XDG_CONFIG_HOME/nexus"
printf '{ one }\n' > "$XDG_CONFIG_HOME/nexus/communication.datom"
directory=$XDG_RUNTIME_DIR/nexus/one
place_state=$HOME/.local/state/nexus/one
mkdir -p "$directory" "$place_state"

"$package/bin/communication-pair" "{ one $directory $place_state }" > "$state/pair.log" 2>&1 &
pair_pid=$!
pids+=("$pair_pid")

for _ in $(seq 1 200); do
  [[ -S $directory/communication-meta-translator.sock ]] && break
  kill -0 "$pair_pid" 2>/dev/null || { echo "the pair exited"; cat "$state/pair.log"; exit 1; }
  sleep 0.05
done
[[ -S $directory/communication-meta-translator.sock ]] || fail "no meta socket at $directory"
echo "pair up"

report_logs() {
  echo "=== the pair's stderr (daemon and translator) ==="
  cat "$state/pair.log"
  echo "=== tuwunel log ==="
  cat "$state/tuwunel.log"
}
trap 'report_logs; cleanup' EXIT

configure() { # datom, such as Credential.Password.«machine»
  local answer
  answer=$("$package/bin/communication-meta" "Configure.$1")
  echo "Configure.$1 -> $answer"
  [[ $answer == Configured.* ]] || fail "Configure.$1 answered: $answer"
}

configure 'Credential.Password.«machine»'
configure "SecretReader.«$state/gopass»"
configure 'Living.«@living:localhost»'
configure 'Device.CommunicationNexus'
configure "FlowProgram.«$state/flow»"
configure 'Listening.2'
configure 'CallTimeout.10'
configure 'Pause.1'
configure 'Choosing.Everyone'
configure 'Unthreaded.Some.{ Direction System }'

# ------------------------------------------------------- 4. a thread hands it over
subject='The reset rule'
text='Is the reset rule ready?'
answer=$("$package/bin/communication" "Communicate.{ { Code Communication } «$subject» «$text» }")
echo "Communicate -> $answer"
[[ $answer == Communicated.* ]] || fail "Communicate answered: $answer"
root=${answer#Communicated.}
root=${root#«}; root=${root%»}
[[ -n $root ]] || fail "no event id in $answer"
echo "root event id: $root"

# --------------------------------------------- 5. the living: invite, join, ping
filter='{"presence":{"types":[]},"account_data":{"types":[]},"room":{"ephemeral":{"types":[]},"account_data":{"types":[]},"state":{"lazy_load_members":true},"timeline":{"limit":50,"types":["m.room.message","m.room.encrypted","m.room.encryption"],"unread_thread_notifications":true}}}'
fq=$(jq -rn --arg f "$filter" '$f|@uri')

room=""
since=""
for _ in $(seq 1 60); do
  q="filter=$fq&timeout=1000"
  [ -n "$since" ] && q="$q&since=$since"
  sync=$(api GET "/_matrix/client/v3/sync?$q" "$liv")
  since=$(jq -r .next_batch <<<"$sync")
  room=$(jq -r '.rooms.invite // {} | keys[0] // empty' <<<"$sync")
  [ -n "$room" ] && break
done
[ -n "$room" ] || fail "the living was never invited"
echo "invited to: $room"

api POST "/_matrix/client/v3/rooms/$room/join" "$liv" '{}' > /dev/null
echo "living joined"

# The living's counts as of now; the root was posted before he joined, and a
# Matrix server counts no event from before the join, so this is reported only.
sync=$(api GET "/_matrix/client/v3/sync?filter=$fq&timeout=0" "$liv")
echo "unread_notifications after joining, first root (posted before the join): $(jq -c --arg r "$room" '.rooms.join[$r].unread_notifications' <<<"$sync")"

body=$(jq -r --arg r "$room" --arg id "$root" \
  '.rooms.join[$r].timeline.events[] | select(.event_id==$id) | .content.body' <<<"$sync")
echo "root body: $body"
[[ -n $body ]] || fail "the root $root is not in the living's timeline"
[[ $body == *"$subject"* ]] || fail "the root's body lacks the subject"
[[ $body == *"$text"* ]] || fail "the root's body lacks the text"

# A root posted while he is in the room pings him. This one is handed over
# through the MCP, as a thread without a shell hands it: its texts are the
# one datom it is started with, and its tool carries the request datom.
tool='{ communicate «Hand the living something through the Communication Nexus.» «One Communication Nexus Input datom.» }'
calls=$(jq -nc --arg r 'Communicate.{ { Code Communication } «A second thing» «Does this one ping?» }' \
  '{jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"check",version:"0"}}},
   {jsonrpc:"2.0",method:"notifications/initialized"},
   {jsonrpc:"2.0",id:2,method:"tools/list"},
   {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:"communicate",arguments:{request:$r}}}')
mcp=$(printf '%s\n' "$calls" | "$package/bin/communication-mcp" "$tool")
echo "=== the MCP's answers ==="
echo "$mcp"
[ "$(wc -l <<<"$mcp")" -eq 3 ] || fail "the MCP did not answer its three requests alone"
jq -e 'select(.id==2) | .result.tools[0] | .name=="communicate" and .description=="Hand the living something through the Communication Nexus." and .inputSchema.properties.request.description=="One Communication Nexus Input datom."' \
  <<<"$mcp" > /dev/null || fail "the MCP does not list its tool with the texts it was started with"
jq -e 'select(.id==3) | .result.isError==false' <<<"$mcp" > /dev/null || fail "the MCP's call is an error"
answer=$(jq -r 'select(.id==3) | .result.content[0].text' <<<"$mcp")
echo "Communicate through the MCP -> $answer"
[[ $answer == Communicated.* ]] || fail "the second Communicate answered: $answer"
second=${answer#Communicated.}
highlight=0
for _ in $(seq 1 20); do
  sync=$(api GET "/_matrix/client/v3/sync?filter=$fq&timeout=0" "$liv")
  highlight=$(jq -r --arg r "$room" '.rooms.join[$r].unread_notifications.highlight_count // 0' <<<"$sync")
  [ "$highlight" -ge 1 ] && break
  sleep 0.5
done
echo "unread_notifications after the second root: $(jq -c --arg r "$room" '.rooms.join[$r].unread_notifications' <<<"$sync")"
echo "HIGHLIGHT_COUNT=$highlight"
jq -e --arg r "$room" --arg id "$second" \
  '.rooms.join[$r].timeline.events[] | select(.event_id==$id and (.content["m.mentions"].user_ids // [] | index("@living:localhost")))' \
  <<<"$sync" > /dev/null || fail "the second root does not mention the living"
[ "$highlight" -ge 1 ] || fail "the second root did not ping the living (highlight_count $highlight)"

# ------------------------------------------------------------- 6. the living speaks
# The hearing's first listen of a room only learns how far the room is, and
# what is said before it is never delivered: leave it time (Listening is 2 s).
sleep 6

send() { # txn json
  api PUT "/_matrix/client/v3/rooms/$room/send/m.room.message/$1" "$liv" "$2" | jq -r .event_id
}
t=$(send t1 "$(jq -nc --arg r "$root" '{msgtype:"m.text",body:"Yes, it is ready.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')")
sleep 1
p=$(send p1 '{"msgtype":"m.text","body":"A word in no thread.","m.mentions":{}}')
sleep 1
y=$(send y1 "$(jq -nc --arg r "$root" '{msgtype:"m.text",body:"Ship it.","m.mentions":{},"m.relates_to":{"m.in_reply_to":{event_id:$r}}}')")
m=$(send m1 "$(jq -nc --arg r "$second" '{msgtype:"m.text",body:"This one came through the MCP.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')")
echo "living sent: thread=$t plain=$p reply=$y second-thread=$m"

# ------------------------------------------------- 7. what came back through Flow
for _ in $(seq 1 60); do
  [ "$(wc -l < "$state/flow.log")" -ge 4 ] && break
  sleep 0.5
done
sleep 3 # no fifth line may follow
cat > "$state/expected" <<'EXPECTED'
Send.{ { Code Communication } Living.{ «The reset rule» «Yes, it is ready.» } }
Send.{ { Direction System } Living.{ «» «A word in no thread.» } }
Send.{ { Code Communication } Living.{ «The reset rule» «Ship it.» } }
Send.{ { Code Communication } Living.{ «A second thing» «This one came through the MCP.» } }
EXPECTED
echo "=== flow.log ==="
cat "$state/flow.log"
diff -u "$state/expected" "$state/flow.log" || fail "flow.log is not what the living's four words should have sent"
echo "flow.log matches"

# ---------------------------------------------- 8. a target the choosing refuses
configure 'Choosing.Listed.[ { Direction Code } ]'
answer=$("$package/bin/communication" 'Communicate.{ { Code Communication } «Another» «Is this let through?» }')
echo "Communicate -> $answer"
[[ $answer == 'CommunicateRefused.Unchosen.{ Code Communication }' ]] \
  || fail "the unchosen Communicate answered: $answer"

# ------------------------------------------------------- 9. the logs hold no secret
if grep -rqF "$bot_password" "$state/pair.log" "$state/flow.log"; then
  fail "the bot's password text is in the logs"
fi
echo "no password text in the logs"

# --------------------------------------- 10. a pair signed in with an access token
# A second place with its own store and its own clients' configuration. Its
# credential is an access token of the bot's, made by a login of the check's
# own: the entry holds no password, so only the token signs it in, and the
# homeserver names the account it belongs to.
bot_token=$(login bot "$bot_password" TOKENDEVICE)
printf '%s\n' "$bot_token" > "$state/token"
config_two=$state/config-two
mkdir -p "$config_two/nexus"
printf '{ two }\n' > "$config_two/nexus/communication.datom"
directory_two=$XDG_RUNTIME_DIR/nexus/two
place_state_two=$HOME/.local/state/nexus/two
mkdir -p "$directory_two" "$place_state_two"

"$package/bin/communication-pair" "{ two $directory_two $place_state_two }" > "$state/pair-two.log" 2>&1 &
pair_two_pid=$!
pids+=("$pair_two_pid")
for _ in $(seq 1 200); do
  [[ -S $directory_two/communication-meta-translator.sock ]] && break
  kill -0 "$pair_two_pid" 2>/dev/null || { echo "the second pair exited"; cat "$state/pair-two.log"; exit 1; }
  sleep 0.05
done
[[ -S $directory_two/communication-meta-translator.sock ]] || fail "no meta socket at $directory_two"
echo "second pair up"
trap 'report_logs; echo "=== the second pair ==="; cat "$state/pair-two.log"; cleanup' EXIT

two() { # client datom
  XDG_CONFIG_HOME=$config_two "$package/bin/$1" "$2"
}
for setting in 'Credential.AccessToken.«token»' "SecretReader.«$state/gopass»" \
  'Living.«@living:localhost»' 'Device.CommunicationNexus' "FlowProgram.«$state/flow»" \
  'Listening.2' 'CallTimeout.10' 'Pause.1' 'Choosing.Everyone' 'Unthreaded.None'; do
  answer=$(two communication-meta "Configure.$setting")
  echo "two: Configure.$setting -> $answer"
  [[ $answer == Configured.* ]] || fail "two: Configure.$setting answered: $answer"
done

answer=$(two communication 'Communicate.{ { Code Communication } «A token» «Signed in with an access token?» }')
echo "two: Communicate -> $answer"
[[ $answer == Communicated.* ]] || fail "the token's Communicate answered: $answer"
token_root=${answer#Communicated.}
token_root=${token_root#«}; token_root=${token_root%»}

room_two=""
for _ in $(seq 1 60); do
  sync=$(api GET "/_matrix/client/v3/sync?filter=$fq&timeout=1000" "$liv")
  room_two=$(jq -r '.rooms.invite // {} | keys[0] // empty' <<<"$sync")
  [ -n "$room_two" ] && break
done
[ -n "$room_two" ] || fail "the token's pair never invited the living"
[ "$room_two" != "$room" ] || fail "the token's pair invited to the first pair's room"
api POST "/_matrix/client/v3/rooms/$room_two/join" "$liv" '{}' > /dev/null
sync=$(api GET "/_matrix/client/v3/sync?filter=$fq&timeout=0" "$liv")
posted=$(jq -c --arg r "$room_two" --arg id "$token_root" \
  '.rooms.join[$r].timeline.events[] | select(.event_id==$id) | {sender, body: .content.body}' <<<"$sync")
echo "the token's root: $posted"
jq -e '.sender=="@bot:localhost" and (.body | contains("Signed in with an access token?"))' \
  <<<"$posted" > /dev/null || fail "the token's root is not the bot's post of the text"
if grep -rqF "$bot_token" "$state/pair.log" "$state/pair-two.log" "$state/flow.log"; then
  fail "the bot's access token is in the logs"
fi
echo "no token text in the logs"
echo "ROUND_TRIP_OK highlight_count=$highlight"
