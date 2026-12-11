# A thread hands the file to the MCP; the living reads the homeserver, not
# the Nexus's reply, to check what was posted. Sourced by check.sh in its
# own subshell with the configured pair and joined room.
fixture=$state/file-posting
mkdir -p "$fixture/assets"
base64 -d > "$fixture/assets/pixel.png" <<'PNG'
iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMofrMKAAPfAgr3UU7YAAAAAElFTkSuQmCC
PNG
cat > "$fixture/sequence.md" <<'MARKDOWN'
---
title: Do not post these notes
preview: '![Private preview](assets/not-a-posted-image.png)'
---

Read **the steps**.

```mermaid
flowchart LR
  read --> draw
```

Between the two pictures.

---

After the break.

![The reference pixel](assets/pixel.png)

That is _everything_.
MARKDOWN

file_subject='The illustrated sequence'
summary='How the two pictures fit.'
file_tool_name=communicate_file
file_tool_description='Post a Markdown file to the living as a Matrix thread.'
file_request_description='One CommunicateFile datom with a subject, short summary and absolute Markdown file path.'
file_tool="{ $file_tool_name «$file_tool_description» «$file_request_description» }"
post_file() {
  local request calls response
  request="CommunicateFile.{ { { Code Communication } «$file_subject» «$summary» } «$1» }"
  calls=$(jq -nc --arg name "$file_tool_name" --arg r "$request" '
    {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"check",version:"0"}}},
    {jsonrpc:"2.0",method:"notifications/initialized"},
    {jsonrpc:"2.0",id:2,method:"tools/list"},
    {jsonrpc:"2.0",id:3,method:"tools/call",params:{name:$name,arguments:{request:$r}}}')
  response=$(printf '%s\n' "$calls" | "$package/bin/communication-mcp" "$file_tool") || return 1
  jq -se --arg name "$file_tool_name" --arg desc "$file_tool_description" --arg req "$file_request_description" '
    any(.[] | select(.id==2) | .result.tools;
      length==1 and (.[0] | .name==$name and .description==$desc
        and (.inputSchema.properties.request | .type=="string" and .description==$req)))' \
    <<<"$response" > /dev/null || { echo "file tool is not listed" >&2; return 1; }
  jq -ce 'select(.id==3) | .result' <<<"$response"
}

room_events() {
  api GET "/_matrix/client/v3/rooms/$room/messages?dir=b&limit=100" "$liv" | jq -c '.chunk | reverse'
}
posted_events() { # all new events, beginning with the root the tool returned
  local anchor result answer root
  anchor=$(room_events | jq -er 'last.event_id') || return 1
  result=$(post_file "$1") || fail "the file tool did not answer"
  answer=$(jq -er 'select(.isError!=true) | .content[] | select(.type=="text") | .text' <<<"$result") \
    || fail "the file MCP call failed: $result"
  [[ $answer == CommunicatedFile.* ]] || fail "file tool answered: $answer"
  root=${answer#CommunicatedFile.}; root=${root#«}; root=${root%»}
  room_events | jq -ce --arg anchor "$anchor" --arg root "$root" '
    (map(.event_id) | index($anchor)) as $i
    | if $i == null then error("missing pre-post room event") else .[$i+1:] end
    | if .[0].event_id==$root then . else error("returned root is not the first new event") end'
}
events=$(posted_events "$fixture/sequence.md")
file_root=$(jq -r 'first.event_id' <<<"$events")

jq -e --arg root "$file_root" --arg s "$file_subject" --arg summary "$summary" '
  def trim: sub("^\\s+";"") | sub("\\s+$";"");
  def textpart($plain; $html):
    .content | (.body | trim)==$plain and .format=="org.matrix.custom.html"
    and (.formatted_body | trim) == $html;
  . as $events
  | map(.content.msgtype)==["m.text","m.text","m.image","m.text","m.image","m.text"]
  and all(.[]; .type=="m.room.message" and .sender=="@bot:localhost")
  and (.[0].content | (has("m.relates_to") | not)
    and .body==($s+"\n\n"+$summary)
    and .format=="org.matrix.custom.html"
    and (.formatted_body | trim)==("<p><strong>"+$s+"</strong></p>\n<p>"+$summary+"</p>")
    and .["m.mentions"].user_ids==["@living:localhost"])
  and all(range(1; length); . as $i
    | $events[$i].content
    | (.["m.mentions"].user_ids // [])==[] and .["m.mentions"].room!=true
      and all(.body, (.formatted_body // ""); (contains("@living:localhost") or contains("{ Code Communication }")) | not)
      and .["m.relates_to"]=={rel_type:"m.thread", event_id:$root,
        is_falling_back:true, "m.in_reply_to":{event_id:$events[$i-1].event_id}})
  and (.[1] | textpart("Read **the steps**."; "<p>Read <strong>the steps</strong>.</p>"))
  and (.[3] | textpart("Between the two pictures.\n\n---\n\nAfter the break."; "<p>Between the two pictures.</p>\n<hr />\n<p>After the break.</p>"))
  and (.[5] | textpart("That is _everything_."; "<p>That is <em>everything</em>.</p>"))
  and (.[2].content | .body==$s and (.info | .mimetype=="image/png" and .w>1 and .h>1))
  and (.[4].content | .body=="The reference pixel" and .info.mimetype=="image/png"
                      and .info.w==1 and .info.h==1)' \
  <<<"$events" > /dev/null || fail "wrong file root, parts or thread relations: $events"

download_png "$(jq -c '.[2]' <<<"$events")" "$fixture/chart-readback.png"
download_png "$(jq -c '.[4]' <<<"$events")" "$fixture/local-readback.png"
cmp "$fixture/assets/pixel.png" "$fixture/local-readback.png" || fail "the embedded picture changed"
if cmp -s "$fixture/chart-readback.png" "$fixture/local-readback.png"; then
  fail "the chart is a second copy of the embedded picture"
fi

# A reply to the last part follows the file root back to its sender.
file_last=$(jq -r 'last.event_id' <<<"$events")
words='Both pictures are in place.'
reply=$(send file-reply "$(jq -nc --arg root "$file_root" --arg last "$file_last" --arg words "$words" \
  '{msgtype:"m.text",body:$words,"m.mentions":{},"m.relates_to":{
    rel_type:"m.thread",event_id:$root,"m.in_reply_to":{event_id:$last}}}')")
printf 'Send.{ { Code Communication } Living.{ «MatrixThread.{ { %s %s %s } «%s» }» «%s» } }\n' \
  "$room" "$file_root" "$reply" "$file_subject" "$words" >> "$state/expected"
for _ in $(seq 1 60); do
  cmp -s "$state/expected" "$state/flow.log" && break
  sleep 0.5
done
diff -u "$state/expected" "$state/flow.log" || fail "the reply did not return through the file thread"

# Fail on the *last* image: even the valid prefix must not appear in Matrix.
cp "$fixture/sequence.md" "$fixture/unreadable.md"
printf '\n![Missing picture](assets/missing.png)\n' >> "$fixture/unreadable.md"
before=$(room_events | jq -c 'map(.event_id)')
result=$(post_file "$fixture/unreadable.md") || fail "no refusal from file tool"
answer=$(jq -er '.content[] | select(.type=="text") | .text' <<<"$result")
[[ $answer == CommunicateRefused.Unloaded.* && $answer == *missing.png* ]] \
  || fail "unreadable picture answered: $answer"
after=$(room_events | jq -c 'map(.event_id)')
[[ $before == "$after" ]] || fail "the refused file changed the room timeline"
echo "file via MCP: short root, ordered parts, both PNGs, thread reply, and no post on Unloaded"

# Only a complete opening YAML block is metadata. Read both the plain and
# formatted text back so a delimiter cannot disappear just in one view.
single_text() { # source file, expected Markdown, expected HTML
  local events
  events=$(posted_events "$1") || fail "could not post $1"
  jq -e --arg plain "$2" --arg html "$3" '
    length==2 and .[0].content.msgtype=="m.text"
    and (.[0].event_id as $root | .[1] | .sender=="@bot:localhost"
      and (.content | .msgtype=="m.text" and .body==$plain
        and .format=="org.matrix.custom.html" and (.formatted_body | rtrimstr("\n"))==$html
        and .["m.relates_to"]=={rel_type:"m.thread",event_id:$root,
          is_falling_back:true,"m.in_reply_to":{event_id:$root}}))' \
    <<<"$events" > /dev/null || fail "wrong text thread for $1: $events"
}

cat > "$fixture/dotted.md" <<'MARKDOWN'
---
draft: omit this too
...

The dotted closer worked.
MARKDOWN
single_text "$fixture/dotted.md" 'The dotted closer worked.' '<p>The dotted closer worked.</p>'

unclosed=$'---\nKeep this unclosed line.\n\nAnd the next paragraph.'
printf '%s\n' "$unclosed" > "$fixture/unclosed.md"
single_text "$fixture/unclosed.md" "$unclosed" $'<hr />\n<p>Keep this unclosed line.</p>\n<p>And the next paragraph.</p>'

blank=$'---\n\nBetween ordinary breaks.\n\n---'
printf '%s\n' "$blank" > "$fixture/blank.md"
single_text "$fixture/blank.md" "$blank" $'<hr />\n<p>Between ordinary breaks.</p>\n<hr />'
echo "file front matter: both closing delimiters omitted; later break, unclosed opener and blank second line preserved"
