# Sourced after incoming Flow lines were read and matched. The homeserver,
# not Communication or the allocator, supplies exact IDs and relations.
timeline() {
  api GET "/_matrix/client/v3/rooms/$room/messages?dir=b&limit=100" "$liv"
}

reply_request() {
  printf 'Reply.{ «%s» { { Code Communication } «Reference round trip» «%s» } }' "$1" "$2"
}

reply_by_reference() { # short reference, body, exact Matrix root, exact Matrix reply target
  local answer event reference
  answer=$("$package/bin/communication" "$(reply_request "$1" "$2")")
  [[ $answer =~ ^Replied\.(m[0-9a-f]{8})$ ]] || fail "short reply answered: $answer"
  reference=${BASH_REMATCH[1]}
  event=$(timeline | jq -cer --arg body "$2" '
    [.chunk[] | select(.sender=="@bot:localhost" and .content.body==$body)]
    | if length==1 then .[0] else error("no unique bot reply") end')
  jq -e --arg root "$3" --arg target "$4" '
    .content["m.relates_to"]=={rel_type:"m.thread",event_id:$root,
      is_falling_back:true,"m.in_reply_to":{event_id:$target}}' \
    <<<"$event" > /dev/null || fail "short reply targeted the wrong Matrix event: $event"
  jq -cer --arg reference "$reference" '{reference:$reference,event:.event_id}' <<<"$event"
}

# Both incoming references share the prefix m. The Nexus must not pick
# either. A partial handle and an exact raw Matrix ID also fail.
before=$(timeline | jq -c '[.chunk[].event_id]')
for invalid in m "${thread_reference%?}" "$t"; do
  answer=$("$package/bin/communication" "$(reply_request "$invalid" 'This must not post.')")
  [[ $answer == CommunicateRefused.UnknownMessageReference.* ]] || fail "invalid reference answered: $answer"
done
after=$(timeline | jq -c '[.chunk[].event_id]')
[[ $before == "$after" ]] || fail "an ambiguous or invalid reference posted"

reply=$(reply_by_reference "$thread_reference" 'The short incoming reference worked.' "$root" "$t")
reply_reference=$(jq -er .reference <<<"$reply")
reply_event=$(jq -er .event <<<"$reply")
[[ $reply_reference != "$thread_reference" ]] || fail "reply receipt repeated the incoming reference"
reply_by_reference "$reply_reference" 'The reply receipt worked.' "$root" "$reply_event" > /dev/null

# Obtain the root receipt through the MCP; locate its exact ID independently
# in Matrix. Reusing its receipt has to target the root itself.
calls=$(jq -nc --arg r 'CommunicateReferenced.{ { Code Communication } «A referenced root» «The short root receipt.» }' '
  {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"check",version:"0"}}},
  {jsonrpc:"2.0",method:"notifications/initialized"},
  {jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"communicate",arguments:{request:$r}}}')
response=$(printf '%s\n' "$calls" | "$package/bin/communication-mcp" "$tool")
answer=$(jq -er 'select(.id==2 and .result.isError==false) | .result.content[0].text' <<<"$response")
[[ $answer =~ ^CommunicatedReferenced\.(m[0-9a-f]{8})$ ]] || fail "root receipt answered: $answer"
root_reference=${BASH_REMATCH[1]}
ref_root=$(timeline | jq -er --arg body $'A referenced root\n\nThe short root receipt.' '
  .chunk[] | select(.sender=="@bot:localhost" and .content.body==$body) | .event_id')
reply_by_reference "$root_reference" 'The root receipt worked.' "$ref_root" "$ref_root" > /dev/null

# File receipts also name their root, even when the file has another post.
file="$state/short-reference.md"
printf 'A file part following its root.\n' > "$file"
answer=$("$package/bin/communication" "CommunicateFileReferenced.{ { { Code Communication } «A referenced file» «The short file receipt.» } «$file» }")
[[ $answer =~ ^CommunicatedFileReferenced\.(m[0-9a-f]{8})$ ]] || fail "file receipt answered: $answer"
file_reference=${BASH_REMATCH[1]}
file_root=$(timeline | jq -er --arg body $'A referenced file\n\nThe short file receipt.' '
  .chunk[] | select(.sender=="@bot:localhost" and .content.body==$body) | .event_id')
reply_by_reference "$file_reference" 'The file receipt worked.' "$file_root" "$file_root" > /dev/null

echo 'SHORT_REFERENCES_OK: inbound display, root/reply/file receipts, exact Matrix targets, and ambiguous prefixes refused'
