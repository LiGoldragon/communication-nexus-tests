# Communication Nexus tests

## Matrix event-prefix references (mint)

`checks.x86_64-linux.mint-tuwunel` starts the exact released 0.10.0 pair,
creates counter handles, then opens that same stopped store with the
released 0.11.0 pair. The test independently reads real Matrix event IDs
and relations to prove that Inbox, reply receipts, and named threads use
the new prefixes without losing their original links or reply state.
It reopens the pair without replaying notices, verifies that a resident
0.10.0 scoped MCP can read and verify 0.11.0 references, and checks that
the new CLI and MCP reject the raw operations while the same three
machine Signal operations still work through the 0.10.0 client. A
disposable copy of the closed, migrated store proves 0.10.0 refuses the
new family. Collision, case and leading-zero cases are also covered by
the production gate.

## Historical round trip

The round trip of the [Communication Nexus](https://github.com/LiGoldragon/communication-nexus),
proved by `checks.x86_64-linux.round-trip` inside the build sandbox:

```sh
nix build --no-link -L .#checks.x86_64-linux.round-trip
```

The check runs a throwaway Matrix homeserver (Tuwunel), the Nexus pair
(`communication-pair`: the daemon and the translator), a fake secret reader
`gopass` keeping a password entry and an access-token entry, a fake Flow program `flow` that records its one argument, and the
living, driven by curl. It proves:

1. The Nexus is configured one value at a time on the meta socket; every answer is `Configured.…`.
2. `Communicate.{ { Code Communication } «The reset rule» «…» }` answers `Communicated.<event id>`.
3. The living is invited to the room, joins, and the root pings him
   (`unread_notifications.highlight_count >= 1`); the root's body holds the subject and the text,
   and does not name the faculty.
   The second root is handed over through `communication-mcp`, as a thread without a shell
   hands it: the server lists its one tool with the texts it was started with, and its call
   answers `Communicated.<event id>`.
4. His words come back through the Flow program, exactly:
   - a reply in the Matrix thread of the root reaches the thread that asked, with its subject;
   - a reply (`m.in_reply_to`) to the root does the same;
   - a message in no thread reaches the configured `Unthreaded` faculty with an empty subject;
   - a reply in the thread of the root handed over through the MCP comes back the same way.
5. A faculty the configured `Choosing` does not let through is answered `CommunicateRefused.Unchosen.…`.
6. The logs of the daemon and the translator hold no password text.
7. A second pair, at a place of its own, configured `Credential.AccessToken.«token»`, signs
   in with an access token of the bot's whose entry holds no password: its root reaches the
   living as the bot's post, in a room of its own, and no log holds the token.

8. The text is Markdown: a root's `formatted_body` holds the subject in bold, then the text as
   HTML, and neither body holds a chart's source. Each fenced `mermaid` block is
   drawn by the configured renderer (`communication-render`, Mermaid in headless Chromium) and
   shown as an `m.image` event right after the root, its media a PNG of `info.size` bytes; his
   reply in the picture's thread reaches Flow for the same faculty and subject. A chart that does
   not draw refuses the Communicate, `CommunicateRefused.Undrawn.…`, and nothing is posted.
9. The machine acts on the living alone. A third account, the outsider, invites the bot to a
   room of its own and speaks there, and the bot joins nothing. Let into his room, its message
   in no thread, its thread reply, its reply and its reaction reach no Flow, and its three
   messages are reported in the pair's log; while it is invited or joined, each Communicate is
   answered `CommunicateRefused.Overheard.[ Account.@outsider:localhost ]` and the bot posts
   nothing. His word after the outsider's reaches Flow alone, and once the outsider leaves, a
   Communicate posts again.
10. The living is a setting: set to the outsider, the next Communicate opens a room inviting it
    alone, the room of the living before gains nothing, and its word in its own thread reaches
    Flow as the living's.

11. Flow exposes only short references and does not alter his words. The
    scenario reuses an incoming reference, an MCP root receipt, a reply
    receipt and a file receipt. An independent Tuwunel readback checks the
    exact canonical root and `m.in_reply_to.event_id` of every reply. The
    common prefix of two issued references, a truncated handle and a raw
    Matrix ID all fail before any post. The exact-ID CLI and MCP operations
    are also read back: sender, canonical root, reply fallback and body.

12. An edit to a threaded message and one to a timeline message are read back from
    the homeserver. Flow must receive each complete replacement, identified as an
    edit of the original and addressed to the faculty which received the first
    version, even after the unthreaded faculty changes.

13. The same MCP, started with a Tool datom named `communicate_file`, lists just
    that tool and takes a file-posting request. The living reads back one
    short root (subject and summary, no faculty), then text, a rendered Mermaid PNG,
    more text, a local PNG and the
    closing text. Each part points to that root and falls back to the previous event;
    none adds a mention. The local image downloads byte-for-byte, and his reply to
    the last part reaches the sender with the file's subject. A missing final image
    refuses the whole file without adding even the root to the room.
14. A file's opening YAML front matter (closed by `---` or `...`) is not sent, even
    if it mentions an image. A later thematic break, an unclosed opening delimiter,
    and a first-line break followed by a blank line remain in the posted text.

The Nexus is the flake input `communication-nexus`; the check uses its
`packages.x86_64-linux.default`.

## Matrix process wire

`checks.x86_64-linux.matrix-wire` runs the packaged `communication-matrix` as
a fresh process per call against a loopback HTTP fixture. It exercises all eight
verbs: credentials and requests on stdin, Matrix payloads on the correct HTTP
endpoints, extension fields untouched in state/sync/event, and distinct
transaction IDs for separate sends. HTTP refusals, malformed successes and
truncated responses must give the three distinct failure answers. Neither test
contacts production.

## Direct Direction tool and restart proofs

The isolated Tuwunel scenario also provisions a synthetic short-reference
Direction inbox and calls the real stdio `communication-reference-mcp`.
The fixture checks that Flow notification does not mark a reply, the Matrix
send yields a short receipt, verification transitions its status, and an
independent Matrix readback has the exact thread and immediate target. No
production text or Matrix IDs are used.

`checks.x86_64-linux.checkpoint-restore` uses stopped 0.4.7 and 0.5.1 fixture
stores. It checks candidate migration, restart over stale sockets without
unlink, byte-checked restoration, and readback by the original package.

To exercise the same Tuwunel test through a specific Codex First binary
already realized on the builder, override the round trip derivation with
`DIRECTION_CODEX = "${builtins.storePath codexStorePath}/bin/codex"` in an
impure Nix expression. The fixture uses the native `mcpServer/tool/call`
request in a throwaway read-only, shell-free Codex home with no model turn
or credentials. The ordinary pure gate always exercises the real stdio
server directly.

For the outbound Direction surface, run the independent stdio oracle on
the candidate package and, optionally, the exact 0.8.2 incumbent:

```sh
python3 direction-send.py "$candidate" "$(command -v bash)" "$(command -v env)" "$incumbent"
python3 ne42-matrix-reply.py "$candidate"
```

The outbound oracle runs the packaged pair against a private Matrix event
ledger. It checks both standalone post shapes, independent receipt reads,
refusals, reply compatibility, shortest handles, and persistence across a
restart. Supplying the incumbent also checks that its legacy handle still
names the exact same event. Neither scenario contacts a live service.
# Direction thread placement (ds89)

`nix build .#checks.x86_64-linux.ds89-tuwunel --no-link` runs the
published 0.8.4 and the incumbent 0.8.3 read client against an isolated
Tuwunel. The scoped MCP starts a brief root and adds a child; a separate
Matrix client reads both events and checks the bodies, mentions and exact
thread relation. The check also verifies scoped refusals without a post,
held/restarted receipt verification, and incumbent read compatibility.

## Direct replies and upgraded receipts (gcsm)

`checks.x86_64-linux.gcsm-tuwunel` uses the pinned 0.8.4 and 0.9.0
packages in one fresh, isolated Tuwunel room. It creates a reply with
0.8.4, stops the pair with intake held and settled, and opens the same
store with 0.9.0. An independent observer reads both the historical
fallback reply (which mentioned the living) and the candidate direct
reply (with explicit empty mentions) from Tuwunel.

The oracle checks exact root and target, unchanged thread and file
continuations, refusal of incorrect readback, and the same receipt
handles after restart. Negative readback cases skew only the packaged
Matrix client's returned copy of a successful GET; no mutation is
written to the homeserver. A scratch Flow responder settles the
synthetic inbox deliveries; the fixture never contacts a live service.

## Kept Inbox after a held recovery (rwtd)

`checks.x86_64-linux.rwtd-held-inbox` creates a real addressed message
in an isolated Tuwunel instance, then reopens the same Communication
store held on an unsettled Matrix batch. The 0.9.0 scoped client
cannot read from its original service while held, but reads the
kept message from 0.9.1 without any change to the intake journal.
A separate sandbox-only send confirms the posting fence stays closed.

### Offline held MatrixBatch reconciliation

`nix build '.#checks.x86_64-linux.xizd-reconciliation'` runs two
independent, private Tuwunel rehearsals with the exact released
0.9.1 incumbent. It interrupts a real sync before a checkpoint
write and a real Flow delivery after a checkpoint write. In each
rehearsal the candidate opens the orphan's sealed image, settles
the exact batch with an atomic disposition, and starts on the
reconciled output still Held. The test checks the unchanged seal
and Inbox, repeat/refusal behavior, the first actual sync from
the retained cursor on a separate resume, no old notice replay,
unchanged reply readback, and a new post to the fixture room.

### Named public outcome unknown (0.12.0)

The `public-unknown` gate uses released 0.11.0 and 0.12.0 pairs and a
recording Matrix/Flow fixture. Two ambiguous public requests remain
unsettled; the candidate records each by its own ID while Held. No
request is posted again. The fixture verifies that the first resumed
poll starts from the old cursor and that a message returned during
orderly shutdown reaches the Inbox and Flow once. A second start
declared Open polls without manual resume. The old pair reopens the
original seal Held, then separately reopens the latest bytes and
continues the cursor without repeating any delivery; the new pair
still reads the durable unknown dispositions afterward. This gate
does not use the live store, homeserver or credentials.
