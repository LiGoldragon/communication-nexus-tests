# Upgrades
## 0.8.0

The independent picture scenario runs the 0.13.0 matched pair and Matrix
client against loopback with a synthetic PNG. It covers exact authenticated
readback, a visible encrypted attachment, corruption, a streamed oversize
attachment, missing media, an edit, and later text. It checks that Inbox and
Flow see the same successful path or the same pathless reason, and that the
setting and Inbox survive restart.

## 0.7.0

The synthetic tkxg scenario checks addressed short-reference inbox, direct
stdio reply, receipt verification and independent exact Matrix readback.
A separate stopped-checkpoint scenario exercises 0.4.7 and 0.5.1 migration,
stale-socket restart and digest-verified restore with no shared store.

## 0.6.0

The Tuwunel scenario checks short references in Flow, stable references for
edits, exact Matrix targets for replies made with incoming references and
root, file and reply receipts, and no posts from ambiguous or invalid
references. The Matrix process wire check remains unchanged.

## 0.5.1

The Matrix wire and Tuwunel round trip now run against Communication Nexus
7ae57d3 (vtdy), which uses the stale-socket reopen fix. The scenarios are unchanged.

## 0.5.0

On Communication Nexus ea362c3 (rs0z, ren0): both test pairs use the packaged
mautrix-go program with an 8388608-byte output limit. The new matrix-wire
check exercises the process interface separately from the Tuwunel round trip.

## 0.4.7

On Communication Nexus 0.4.7 (6bc7b67; apyz): file threads omit a complete
leading YAML block. The room readback checks both closing delimiters and
preserves later thematic breaks, an unclosed opener and a blank second line.

## 0.4.6

On Communication Nexus 0.4.6 (913a68c; ip6l, jce6): the file tool posts a
short root and interleaves Markdown, a rendered chart and a local PNG in
one Matrix thread. The scenario checks each fallback relation, both media
downloads, the route of a reply, and an unreadable final image refusing
without posting any part of the file.

## 0.4.3

On Communication Nexus 0.4.3 (4xv2, srz3): the scenario reads back real Matrix replacements and checks their marked Flow delivery, original recipient, original event and exact multiline replacement text.

## 0.4.2

On Communication Nexus 0.4.2 (grn0, l5vs): a thread can send an answer to the exact Matrix thread that delivered his words. The round trip checks the two-field Flow Living and reads actual CLI and MCP reply relations from Tuwunel.

## 0.4.1

On Communication Nexus 0.4.1 (d4504cc): the machine acts on the living alone
(szc8). A third account, `@outsider:localhost`, invites the bot to a room of
its own and speaks there; the bot joins nothing. Let into his room, its
message in no thread, its thread reply, its reply and its reaction reach no
Flow, its three messages are reported in the pair's log, and while it is
invited or joined every Communicate is refused `Overheard` naming it, with
nothing posted. His word after the outsider's reaches Flow alone, the witness
that the hearing judged what came before it; once the outsider leaves, a
Communicate posts again. Last, the living set to the outsider: a room of its
own is opened inviting it alone, the room of the living before gains nothing,
and its word in its own thread reaches Flow as the living's.

## 0.4.0

On Communication Nexus 0.4.0 (756e922): every pair is configured
`Renderer.{ «<package>/bin/communication-render» [ «{ default white 2 16 }» ] }`,
and a Communicate of Markdown with a Mermaid chart is proved: the root's
formatted body, the chart drawn as an `m.image` event after it (its media
downloaded and checked as a PNG of `info.size` bytes), a reply in the picture's
thread coming back through Flow for the same faculty and subject, and a broken
chart refused `Undrawn` with nothing posted.

## 0.3.0

On Communication Nexus 0.3.0 (22a2968): the first pair is configured
`Credential.Password.«machine»`, and a second pair at its own place signs in
with `Credential.AccessToken.«token»`, an access token of the bot's whose
entry holds no password (ifb9).

## 0.2.1

On Communication Nexus 0.2.1 (f7a088d): the second thing communicated is
handed over through `communication-mcp`, and his reply in its thread is
checked to come back through Flow as well.

## 0.2.0

On Communication Nexus 0.2.0 (e663031): every target is the faculty name
alone, `{ Role Domain }`; the three-field address form is gone (his word,
m81l). The scenario is unchanged.

## 0.1.0

The first scenario: the round trip of the Communication Nexus against a
throwaway Tuwunel homeserver.
