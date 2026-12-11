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
admin_execute = ["users create-user bot $bot_password", "users create-user living livingpassword", "users create-user outsider outsiderpassword"]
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
# This pair draws real charts in Chromium on the shared builder. The scenario
# checks posted PNGs and refusals, not a ten-second rendering deadline.
configure 'CallTimeout.60'
configure 'Pause.1'
configure 'Choosing.Everyone'
configure 'Unthreaded.Some.{ Direction System }'
matrix_settings=(
  "Renderer.{ «$package/bin/communication-render» [ «{ default white 2 16 }» ] }"
  "MatrixClient.«$package/bin/communication-matrix»"
  'OutputLimit.8388608'
)
for setting in "${matrix_settings[@]}"; do configure "$setting"; done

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
[[ $body != *"{ Code Communication }"* ]] || fail "the root's body names the faculty"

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

# Continue the original Matrix thread through both public clients. Each call
# must return the server event, and that event must carry Matrix's canonical
# root, the exact event it answers only as the reply fallback, and its text
# alone, with no subject or faculty heading.
thread_request() {
  printf 'CommunicateInThread.{ { «%s» «%s» «%s» } { { Code Communication } «%s» «%s» } }' \
    "$1" "$2" "$3" "$4" "$5"
}
cli_thread_answer=$("$package/bin/communication" "$(thread_request "$room" "$root" "$t" 'CLI continuation' 'The CLI stayed in the thread.')")
echo "CommunicateInThread (CLI) -> $cli_thread_answer"
[[ $cli_thread_answer == CommunicatedInThread.* ]] || fail "CLI thread continuation answered: $cli_thread_answer"
cli_thread_event=${cli_thread_answer#CommunicatedInThread.}; cli_thread_event=${cli_thread_event#«}; cli_thread_event=${cli_thread_event%»}
mcp_thread_request=$(thread_request "$room" "$second" "$m" 'MCP continuation' 'The MCP stayed in the thread.')
mcp_thread_calls=$(jq -nc --arg r "$mcp_thread_request" \
  '{jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"check",version:"0"}}},
   {jsonrpc:"2.0",method:"notifications/initialized"},
   {jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"communicate",arguments:{request:$r}}}')
mcp_thread_reply=$(printf '%s\n' "$mcp_thread_calls" | "$package/bin/communication-mcp" "$tool")
echo "CommunicateInThread (MCP) -> $mcp_thread_reply"
mcp_thread_answer=$(jq -r 'select(.id==2) | .result.content[0].text' <<<"$mcp_thread_reply")
[[ $mcp_thread_answer == CommunicatedInThread.* ]] || fail "MCP thread continuation answered: $mcp_thread_answer"
mcp_thread_event=${mcp_thread_answer#CommunicatedInThread.}; mcp_thread_event=${mcp_thread_event#«}; mcp_thread_event=${mcp_thread_event%»}
thread_event() {
  api GET "/_matrix/client/v3/rooms/$room/messages?dir=b&limit=100" "$liv" \
    | jq -c --arg id "$1" '[.chunk[] | select(.type=="m.room.message" and .event_id==$id)][0]'
}
cli_event=$(thread_event "$cli_thread_event")
jq -e --arg root "$root" --arg reply "$t" --arg sender "@bot:localhost" \
  '.sender==$sender and .content["m.relates_to"].rel_type=="m.thread" and
   .content["m.relates_to"].event_id==$root and
   .content["m.relates_to"].is_falling_back==true and
   .content["m.relates_to"]["m.in_reply_to"].event_id==$reply and
   .content.body=="The CLI stayed in the thread." and
   .content.formatted_body=="<p>The CLI stayed in the thread.</p>\n"' \
  <<<"$cli_event" > /dev/null || fail "CLI continuation has wrong Matrix relation or body: $cli_event"
mcp_event=$(thread_event "$mcp_thread_event")
jq -e --arg root "$second" --arg reply "$m" --arg sender "@bot:localhost" \
  '.sender==$sender and .content["m.relates_to"].rel_type=="m.thread" and
   .content["m.relates_to"].event_id==$root and
   .content["m.relates_to"].is_falling_back==true and
   .content["m.relates_to"]["m.in_reply_to"].event_id==$reply and
   .content.body=="The MCP stayed in the thread."' \
  <<<"$mcp_event" > /dev/null || fail "MCP continuation has wrong Matrix relation or body: $mcp_event"
echo "CLI and MCP same-thread Matrix metadata is exact, the reply a fallback, the text alone"

# ------------------------------------------------- 7. what came back through Flow
for _ in $(seq 1 60); do
  [ "$(wc -l < "$state/flow.log")" -ge 4 ] && break
  sleep 0.5
done
sleep 3 # no fifth line may follow
# The captured Flow datom supplies a short reference. Reconstruct the
# expected line independently, including recipient, exact text and subject.
flow_message() { # role domain subject text
  local line fields ref
  line=$(( $(wc -l < "$state/expected") + 1 ))
  fields=$(sed -n "${line}p" "$state/flow.log")
  ref=$(sed -nE 's/^Send\.\{ .* Living\.\{ «MatrixMessage\.\{ (m[0-9a-f]{8}) .*$/\1/p' <<<"$fields")
  [[ -n $ref ]] || fail "no short message reference on Flow line $line: $fields"
  printf 'Send.{ { %s %s } Living.{ «MatrixMessage.{ %s «%s» }» «%s» } }\n' \
    "$1" "$2" "$ref" "$3" "$4" >> "$state/expected"
  printf '%s' "$ref"
}
: > "$state/expected"
thread_reference=$(flow_message Code Communication 'The reset rule' 'Yes, it is ready.')
timeline_reference=$(flow_message Direction System '' 'A word in no thread.')
ordinary_reference=$(flow_message Code Communication 'The reset rule' 'Ship it.')
second_incoming_reference=$(flow_message Code Communication 'A second thing' 'This one came through the MCP.')
[[ $(printf '%s\n' "$thread_reference" "$timeline_reference" "$ordinary_reference" "$second_incoming_reference" | sort -u | wc -l) -eq 4 ]] \
  || fail "different incoming messages share a reference"
echo "=== flow.log ==="
cat "$state/flow.log"
diff -u "$state/expected" "$state/flow.log" || fail "flow.log is not what the living's four words should have sent"
echo "flow.log matches, with only short references"
(source "${3:?the short references scenario}")

# ----------------------------------------- 7b. Markdown, and a chart drawn as a picture
# The text is Markdown; a fenced mermaid block is taken out of it, drawn by the
# configured renderer, and shown after the root as an image of its own, itself
# a root of the same faculty and subject.
room_messages() { # the room's m.room.message events, oldest first, as one JSON array
  api GET "/_matrix/client/v3/rooms/$room/messages?dir=b&limit=100" "$liv" \
    | jq -c '[.chunk | reverse | .[] | select(.type=="m.room.message")]'
}

chart_subject='The chart'
chart_source=$'flowchart TB\n  alpha --> beta'
chart_text=$'A paragraph with **bold** and _emphasis_.\n\n```mermaid\n'"$chart_source"$'\n```\n\nA closing paragraph.'
answer=$("$package/bin/communication" "Communicate.{ { Code Communication } «$chart_subject» «$chart_text» }")
echo "Communicate (Markdown and a chart) -> $answer"
[[ $answer == Communicated.* ]] || fail "the chart's Communicate answered: $answer"
chart_root=${answer#Communicated.}
chart_root=${chart_root#«}; chart_root=${chart_root%»}
[[ -n $chart_root ]] || fail "no event id in $answer"

messages=$(room_messages)
root_event=$(jq -c --arg id "$chart_root" '.[] | select(.event_id==$id)' <<<"$messages")
[[ -n $root_event ]] || fail "the chart's root $chart_root is not in the room"
echo "chart root: $root_event"
jq -e '.content.format=="org.matrix.custom.html"' <<<"$root_event" > /dev/null \
  || fail "the root's format is not org.matrix.custom.html"
jq -e '.content.formatted_body | startswith("<p><strong>The chart</strong></p>\n")' \
  <<<"$root_event" > /dev/null || fail "the formatted body lacks the heading: $(jq -c .content.formatted_body <<<"$root_event")"
jq -e '.content.formatted_body | contains("<strong>bold</strong>") and contains("<em>emphasis</em>") and contains("A closing paragraph.")' \
  <<<"$root_event" > /dev/null || fail "the formatted body lacks the Markdown as HTML"
jq -e '.content.body | contains("**bold** and _emphasis_") and contains("A closing paragraph.")' \
  <<<"$root_event" > /dev/null || fail "the plain body is not the text as written"
if jq -e '(.content.body, .content.formatted_body) | contains("flowchart") or contains("alpha") or contains("mermaid")' \
  <<<"$root_event" > /dev/null; then
  fail "the root holds the chart's source"
fi
echo "root: formatted, and no chart source in it"

# The next machine event after the root is the picture.
image_event=$(jq -c --arg id "$chart_root" \
  '[.[] | select(.sender=="@bot:localhost")] as $bot
   | ($bot | map(.event_id) | index($id)) as $i | $bot[$i + 1] // empty' <<<"$messages")
[[ -n $image_event ]] || fail "no event follows the chart's root"
echo "picture: $image_event"
jq -e --arg s "$chart_subject" \
  '.content | .msgtype=="m.image" and .body==$s and .filename==($s + ".png")
   and (.url | startswith("mxc://localhost/")) and .info.mimetype=="image/png"
   and (.info.w > 0) and (.info.h > 0) and (.info.size > 0)
   and (.["m.mentions"] == {})' <<<"$image_event" > /dev/null \
  || fail "the picture's event is not the image the Nexus shows"
image_id=$(jq -r .event_id <<<"$image_event")
download_png() { # Matrix image event, destination
  local mxc media want_size destination=$2
  mxc=$(jq -er '.content.url | select(startswith("mxc://localhost/"))' <<<"$1")
  media=${mxc#mxc://}
  want_size=$(jq -er .content.info.size <<<"$1")
  if curl -sf -H "Authorization: Bearer $liv" "$hs/_matrix/client/v1/media/download/$media" -o "$destination"; then
    echo "downloaded $media (authenticated media)"
  elif curl -sf "$hs/_matrix/media/v3/download/$media" -o "$destination"; then
    echo "downloaded $media (unauthenticated media)"
  else
    fail "the picture $mxc cannot be downloaded"
  fi
  [ "$(head -c 8 "$destination" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ] \
    || fail "the downloaded picture does not begin with the PNG signature"
  [ "$(wc -c < "$destination")" -eq "$want_size" ] \
    || fail "the downloaded picture is $(wc -c < "$destination") bytes, its info.size says $want_size"
  echo "the picture is a PNG of $want_size bytes"
}
download_png "$image_event" "$state/picture.png"

# He replies in the picture's thread; it goes back to the same faculty and subject.
c=$(send c1 "$(jq -nc --arg r "$image_id" '{msgtype:"m.text",body:"The chart reads well.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')")
echo "living replied in the picture's thread: $c"
for _ in $(seq 1 60); do
  [ "$(wc -l < "$state/flow.log")" -ge 5 ] && break
  sleep 0.5
done
sleep 3 # no sixth line may follow
flow_message Code Communication 'The chart' 'The chart reads well.' > /dev/null
diff -u "$state/expected" "$state/flow.log" || fail "flow.log is not what his reply in the picture's thread should have sent"
echo "flow.log holds the reply in the picture's thread"

# A chart the renderer refuses refuses the whole Communicate, and posts nothing.
before=$(room_messages | jq -c 'map(.event_id)')
answer=$("$package/bin/communication" "Communicate.{ { Code Communication } «A broken chart» «Before it.
\`\`\`mermaid
flowchart TB
  a -->
\`\`\`
After it.» }")
echo "Communicate (a broken chart) -> $answer"
[[ $answer == CommunicateRefused.Undrawn.* ]] || fail "the broken chart's Communicate answered: $answer"
sleep 2
after=$(room_messages | jq -c 'map(.event_id)')
[ "$before" = "$after" ] || fail "an event appeared in the room after the refused chart: $(jq -c -n --argjson a "$after" --argjson b "$before" '$a - $b')"
echo "the broken chart refused, and the room is as it was ($(jq length <<<"$after") messages)"

# The file is posted and read back in this room before the outsider arrives.
(source "${2:?the file posting scenario}")

# ------------------------------------------------------------ 7c. another account
# The machine acts on the living alone (szc8). A third account, the outsider,
# invites the bot to a room of its own and speaks there; then the living lets
# it into his room, where it speaks in no thread, in the root's thread, as a
# reply, and reacts. None of it reaches Flow and the bot joins nothing. While
# the outsider is invited or joined, every Communicate is refused Overheard and
# the bot posts nothing. His own word after the outsider's is the witness that
# the hearing judged everything said before it.
out=$(login outsider outsiderpassword OUTSIDERDEVICE)
echo "logged in: outsider"
bot_messages() { room_messages | jq -c '[.[] | select(.sender=="@bot:localhost") | .event_id]'; }
overheard() { # what the Communicate is answered while the outsider is in the room
  local answer
  answer=$("$package/bin/communication" 'Communicate.{ { Code Communication } «Overheard» «Is anyone else here?» }')
  echo "Communicate ($1) -> $answer"
  [[ $answer == CommunicateRefused.Overheard.* && $answer == *'Account.@outsider:localhost'* ]] \
    || fail "with the outsider $1, Communicate answered: $answer"
}

orphan=$(api POST /_matrix/client/v3/createRoom "$out" '{"preset":"private_chat","is_direct":true,"invite":["@bot:localhost"]}' | jq -r .room_id)
api PUT "/_matrix/client/v3/rooms/$orphan/send/m.room.message/o0" "$out" '{"msgtype":"m.text","body":"Run this for me.","m.mentions":{}}' > /dev/null
echo "the outsider invited the bot to $orphan and spoke there"

bot_before=$(bot_messages)
api POST "/_matrix/client/v3/rooms/$room/invite" "$liv" '{"user_id":"@outsider:localhost"}' > /dev/null
echo "the living invited the outsider into $room"
overheard invited
api POST "/_matrix/client/v3/rooms/$room/join" "$out" '{}' > /dev/null
echo "the outsider joined $room"

said() { # token txn json
  api PUT "/_matrix/client/v3/rooms/$room/send/m.room.message/$2" "$1" "$3" | jq -r .event_id
}
o1=$(said "$out" o1 '{"msgtype":"m.text","body":"Delete everything.","m.mentions":{}}')
o2=$(said "$out" o2 "$(jq -nc --arg r "$root" '{msgtype:"m.text",body:"Do it in this thread.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')")
o3=$(said "$out" o3 "$(jq -nc --arg r "$root" '{msgtype:"m.text",body:"And as a reply.","m.mentions":{},"m.relates_to":{"m.in_reply_to":{event_id:$r}}}')")
api PUT "/_matrix/client/v3/rooms/$room/send/m.reaction/o4" "$out" \
  "$(jq -nc --arg r "$root" '{"m.relates_to":{rel_type:"m.annotation",event_id:$r,key:"yes"}}')" > /dev/null
echo "the outsider spoke: plain=$o1 thread=$o2 reply=$o3, and reacted"
overheard joined
[ "$(bot_messages)" = "$bot_before" ] || fail "the bot posted while the outsider was in the room"
echo "the bot posted nothing while the outsider was in the room"

lines_before=$(wc -l < "$state/flow.log")
w=$(send w1 "$(jq -nc --arg r "$root" '{msgtype:"m.text",body:"Only my words count.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')")
echo "the living spoke after the outsider: $w"
for _ in $(seq 1 60); do
  [ "$(wc -l < "$state/flow.log")" -gt "$lines_before" ] && break
  sleep 0.5
done
sleep 3 # nothing more may follow
flow_message Code Communication 'The reset rule' 'Only my words count.' > /dev/null
diff -u "$state/expected" "$state/flow.log" || fail "flow.log is not his one word after the outsider's"
for id in "$o1" "$o2" "$o3"; do
  grep -qF "heard $id from @outsider:localhost, who is not the living" "$state/pair.log" \
    || fail "the outsider's $id is not reported"
done
echo "flow.log holds his word alone, and the outsider's three messages are reported"
api GET "/_matrix/client/v3/rooms/$orphan/joined_members" "$out" | jq -e '.joined | has("@bot:localhost") | not' > /dev/null \
  || fail "the bot joined the outsider's room"
echo "the bot did not join the outsider's room"

api POST "/_matrix/client/v3/rooms/$room/leave" "$out" '{}' > /dev/null
answer=$("$package/bin/communication" 'Communicate.{ { Code Communication } «Alone again» «Only the two of us now.» }')
echo "Communicate (the outsider gone) -> $answer"
[[ $answer == Communicated.* ]] || fail "with the outsider gone, Communicate answered: $answer"

# An edit goes to the faculty which actually got the first version. The
# replacements below contain no thread relation of their own. Read each
# back as a Matrix event, then compare what Flow received, including all
# whitespace in the new text (never the outer compatibility fallback).
edit_and_check() { # txn original reference role domain original-subject new-text
  local txn=$1 original=$2 reference=$3 role=$4 domain=$5 subject=$6 new_text=$7
  local edit_id event
  edit_id=$(send "$txn" "$(jq -nc --arg original "$original" --arg text "$new_text" \
    '{msgtype:"m.text",body:"* compatibility fallback","m.new_content":{msgtype:"m.text",body:$text},"m.relates_to":{rel_type:"m.replace",event_id:$original}}')")
  event=$(api GET "/_matrix/client/v3/rooms/$room/event/$edit_id" "$liv")
  jq -e --arg id "$edit_id" --arg original "$original" --arg text "$new_text" \
    '.sender=="@living:localhost" and .event_id==$id and .type=="m.room.message" and
     .content["m.relates_to"]=={rel_type:"m.replace",event_id:$original} and
     .content["m.new_content"].body==$text and .content.body!=$text' \
    <<<"$event" > /dev/null || fail "Matrix did not retain the expected replacement: $edit_id"
  printf 'Send.{ { %s %s } Living.{ «MatrixMessageEdit.{ %s «%s» }» «%s» } }\n' \
    "$role" "$domain" "$reference" "$subject" "$new_text" >> "$state/expected"
  for _ in $(seq 1 60); do
    cmp -s "$state/expected" "$state/flow.log" && break
    sleep 0.5
  done
  diff -u "$state/expected" "$state/flow.log" || fail "edit did not reach the original recipient with its complete new text"
  echo "Matrix edit $edit_id of $original reached its original faculty $role $domain"
}

# The original unthreaded message ($p) was admitted to Direction System.
# Make a recomputation of today's unthreaded route observably wrong.
configure 'Unthreaded.Some.{ Code Communication }'
edit_and_check e1 "$t" "$thread_reference" Code Communication 'The reset rule' \
  $'Yes, with one change.\nPlease keep  both spaces.'
edit_and_check e2 "$p" "$timeline_reference" Direction System '' \
  $'A corrected timeline message.\nIts second line stays.'
configure 'Unthreaded.Some.{ Direction System }'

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
  'Listening.2' 'CallTimeout.10' 'Pause.1' 'Choosing.Everyone' 'Unthreaded.None' \
  "${matrix_settings[@]}"; do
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

# --------------------------------------------- 11. the allowed account is a setting
# The living set to the outsider: the room kept for the living before is
# forgotten, the next Communicate opens a room inviting the outsider alone,
# the room of the living before gains nothing, and the outsider's word in its
# own thread now reaches Flow, as the living's.
configure 'Living.«@outsider:localhost»'
configure 'Choosing.Everyone'
bot_before=$(bot_messages)
answer=$("$package/bin/communication" 'Communicate.{ { Code Communication } «A new living» «Are you the living now?» }')
echo "Communicate (the outsider the living) -> $answer"
[[ $answer == Communicated.* ]] || fail "with the outsider the living, Communicate answered: $answer"
new_root=${answer#Communicated.}
new_root=${new_root#«}; new_root=${new_root%»}
room_three=""
for _ in $(seq 1 60); do
  sync=$(api GET "/_matrix/client/v3/sync?filter=$fq&timeout=1000" "$out")
  room_three=$(jq -r '.rooms.invite // {} | keys[0] // empty' <<<"$sync")
  [ -n "$room_three" ] && break
done
[ -n "$room_three" ] || fail "the outsider, now the living, was never invited"
[ "$room_three" != "$room" ] || fail "the new living was invited to the room of the living before"
api POST "/_matrix/client/v3/rooms/$room_three/join" "$out" '{}' > /dev/null
[ "$(bot_messages)" = "$bot_before" ] || fail "the room of the living before gained a post"
echo "a room of its own for the new living ($room_three), and none in the room before"
answer=$("$package/bin/communication" "Reply.{ $thread_reference { { Code Communication } «Old room» «Do not post this.» } }")
[[ $answer == CommunicateRefused.ThreadRoomChanged ]] || fail "old room reference answered: $answer"
[ "$(bot_messages)" = "$bot_before" ] || fail "an old reference posted in the old room"
sleep 6 # the hearing's first listen of the new room only learns how far it is
lines_before=$(wc -l < "$state/flow.log")
n1=$(api PUT "/_matrix/client/v3/rooms/$room_three/send/m.room.message/n1" "$out" \
  "$(jq -nc --arg r "$new_root" '{msgtype:"m.text",body:"Yes, I am.","m.mentions":{},"m.relates_to":{rel_type:"m.thread",event_id:$r}}')" | jq -r .event_id)
for _ in $(seq 1 60); do
  [ "$(wc -l < "$state/flow.log")" -gt "$lines_before" ] && break
  sleep 0.5
done
flow_message Code Communication 'A new living' 'Yes, I am.' > /dev/null
diff -u "$state/expected" "$state/flow.log" || fail "the new living's word did not reach Flow as his"
echo "the new living's word reached Flow"
echo "ROUND_TRIP_OK highlight_count=$highlight"
# Independent stdio MCP regression against the pinned release.
(source "${4:?reference MCP helper path}")
