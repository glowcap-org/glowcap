# Agent Client Protocol

These files are copied unchanged from the
[Agent Client Protocol](https://github.com/agentclientprotocol/agent-client-protocol)
repository. The [ACP manifest](../../docs/rooms/acp-conformance.md) holds a
Rooms bot to them.

- `schema/v2/schema.json` is the protocol's schema for version 2, from a
  tagged release.
- Each file in `proposals/` is the text of one proposal from a commit of its
  pull request. The file's name is the proposal's row in the manifest, which
  links the pull request.

| File | Commit |
| --- | --- |
| `schema/v2/schema.json` | `840484ff59b3deb1314d1a74e351cd16ef052b30` |
| `proposals/error-classification.mdx` | `4d5301a1a7b6e1a9d977a41b7ae08bc9a42462e0` |
| `proposals/prompt-delivery.mdx` | `0ecd247b7379b3efd1c127a6b4897ef4ba71a200` |

To move a file, copy it from a newer commit, update its commit here, run
`zig build source-check`, and review each row the check names.
`source-check` holds this table to the files beside it. The files are
Apache-2.0, as `LICENSE-THIRD-PARTY` records.
