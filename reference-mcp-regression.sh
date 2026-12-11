# Sourced in an isolated Tuwunel fixture, after changing the configured
# living. All Matrix IDs here belong to the independent synthetic oracle.
set -euo pipefail
room=$room_three
liv=$out
subject='tkxg synthetic reference regression'
inbound='tkxg synthetic threaded question'
outbound='tkxg synthetic threaded answer'
argv='{ { direction_matrix «View and answer Matrix messages without raw routing IDs.» «Inbox.<limit>, Reply.{ <reference> <subject> <text> }, or VerifyReply.<receipt>.» } { Direction System } }'

answer=$("$package/bin/communication" "Communicate.{ { Direction System } «$subject» «Independent fixture root» }")
[[ $answer == Communicated.* ]] || fail "tkxg fixture did not create its root: $answer"
root=${answer#Communicated.}
root=${root#«}; root=${root%»}
incoming=$(api PUT "/_matrix/client/v3/rooms/$room/send/m.room.message/tkxg-fixture" "$liv" \
  "$(jq -nc --arg root "$root" --arg body "$inbound" \
     '{msgtype:"m.text",body:$body,"m.relates_to":{rel_type:"m.thread",event_id:$root}}')" | jq -er .event_id)
line=''
for _ in $(seq 1 60); do
  line=$(grep -F "$inbound" "$state/flow.log" | tail -1 || true)
  [[ -n $line ]] && break
  sleep .5
done
reference=$(sed -nE 's/^Send\.\{ \{ Direction System \} Living\.\{ «MatrixMessage\.\{ (m[0-9a-f]{8}) .*$/\1/p' <<<"$line")
[[ $line == "Send.{ { Direction System } Living.{ «MatrixMessage.{ $reference «$subject» }» «$inbound» } }" \
   && $reference =~ ^m[0-9a-f]{8}$ ]] || fail 'tkxg Flow envelope leaked IDs, changed the body or missed Direction'

# Registered stdio MCP, not a CLI or a shell inside the tool under test.
mcp() {
  if [[ -n ${DIRECTION_CODEX:-} ]]; then
    python3 "$CODEX_REFERENCE_ADAPTER" "$DIRECTION_CODEX" \
      "$package/bin/communication-reference-mcp" "$argv" "$1"
    return
  fi
  local calls replies
  calls=$(jq -nc --arg request "$1" '
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"tkxg-fixture",version:"1"}}},
    {jsonrpc:"2.0",method:"notifications/initialized"},
    {jsonrpc:"2.0",id:2,method:"tools/list"},
    {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:"direction_matrix",arguments:{request:$request}}}')
  replies=$(printf '%s\n' "$calls" | "$package/bin/communication-reference-mcp" "$argv")
  jq -se 'any(.[]; .id==2 and ([.result.tools[].name]==["direction_matrix"]))' <<<"$replies" >/dev/null
  jq -er 'select(.id==3) | .result.content[0].text' <<<"$replies"
}
inbox=$(mcp 'Inbox.10')
[[ $inbox == "InboxListed.[ { $reference «$subject» «$inbound» Unanswered } ]" ]] \
  || fail "tkxg inbox changed after mock Flow admission: $inbox"
answer=$(mcp "Reply.{ $reference «$subject» «$outbound» }")
[[ $answer =~ ^Replied\.(m[0-9a-f]{8})$ ]] || fail "tkxg Reply failed: $answer"
receipt=${BASH_REMATCH[1]}
[[ $(mcp 'Inbox.10') == *"ReplyPosted.$receipt"* ]] || fail 'tkxg inbox claimed a verified answer before homeserver readback'
[[ $(mcp "VerifyReply.$receipt") == "ReplyVerified.{ $receipt $reference }" ]] || fail 'tkxg verification did not name both short references'
[[ $(mcp 'Inbox.10') == *"Answered.$receipt"* ]] || fail 'tkxg inbox did not keep verified answer status'

# Read back the actual bot post independently, not the inbound fixture event
# and not the result of the tool's verifier.
timeline() { api GET "/_matrix/client/v3/rooms/$room/messages?dir=b&limit=100" "$liv"; }
event=$(timeline | jq -cer --arg text "$outbound" '
  [.chunk[] | select(.sender=="@bot:localhost" and .content.body==$text)]
  | if length==1 then .[0] else error("no unique synthetic bot reply") end')
jq -e --arg root "$root" --arg target "$incoming" '
  .content["m.relates_to"]=={rel_type:"m.thread",event_id:$root,
    is_falling_back:true,"m.in_reply_to":{event_id:$target}}' \
  <<<"$event" >/dev/null || fail 'tkxg bot reply has the wrong thread or reply target'
before=$(timeline | jq -c '[.chunk[].event_id]')
for invalid in "$incoming" "${reference%?}"; do
  answer=$(mcp "Reply.{ «$invalid» «bad» «must not post» }")
  [[ $answer == 'Unknown message reference.' ]] || fail 'tkxg invalid reference was accepted or echoed'
done
[[ $(mcp "VerifyReply.$reference") == CommunicateRefused.UnknownReplyReceipt ]] \
  || fail 'tkxg incoming reference was used as an outbound receipt'
[[ $(timeline | jq -c '[.chunk[].event_id]') == "$before" ]] || fail 'tkxg invalid tool request posted'
echo 'REFERENCE_MCP_OK: tkxg synthetic Tuwunel inbox, shell-free reply, verified receipt, and exact independent Matrix readback'

if [[ -n ${DIRECTION_CODEX:-} ]]; then echo CODEX_FIRST_REFERENCE_OK; fi
