# Notes for AI agents

MCP is part of the Mojolicious project and follows the same rules. Read the
[notes for AI agents](https://github.com/mojolicious/mojo/blob/main/AGENTS.md) in the Mojolicious repository for
design, code, test and documentation conventions. The most important ones are repeated here.

AI-assisted contributions are welcome. A human submits every contribution and takes full responsibility for it.

- Do not open issues or pull requests yourself, and do not push to a repository of the project.
- Do not list yourself as author or co-author of a commit. Leave out the `Co-Authored-By` line, even if you add one by
  default.
- Tell your human what you did not test or are not sure about, so they can verify it before they submit.
- Security issues are never reported in public. Follow the [security policy](SECURITY.md) instead.

## Running the tests

    prove -l t
    TEST_POD=1 TEST_STDIO=1 prove -l t
    perltidy --pro=.perltidyrc -b -bext='/' lib/MCP/Tool.pm t/lite_app.t

The first command is the quick check. The second one is what our CI runs on Linux, it needs the optional modules
`Test::Pod` and `Test::Pod::Coverage`. Every file you touch has to be clean after `perltidy`, CI rejects anything else.

## Design

- Before you design something new, look at how the official SDKs for
  [TypeScript](https://github.com/modelcontextprotocol/typescript-sdk),
  [Python](https://github.com/modelcontextprotocol/python-sdk), [Go](https://github.com/modelcontextprotocol/go-sdk) and
  [C#](https://github.com/modelcontextprotocol/csharp-sdk) solve the same problem, and name what you found in your
  summary. Read their code, not only their documentation. Port the behaviour, but write it like Mojolicious.
- A change has to fit the API as if it had always been there. If it needs a special case, a hardcoded list or a
  workaround in an unrelated place, it is not the right fix yet.

## Protocol

- When behaviour is in doubt, follow the [MCP specification](https://modelcontextprotocol.io/specification), and name
  the section in your summary. Use the revision in `PROTOCOL_VERSION` in `lib/MCP/Constants.pm`, not what you remember.
- The protocol is stateless since revision `2026-07-28`. Older revisions had an `initialize` handshake and sessions, do
  not bring them back. `MCP::Server::Legacy` is a temporary fallback for old clients, and gets no new features.
- Everything has to work with a pre-forking web server. Features that need per-process state are opt-in, like
  `streaming`.
- This module is still in development, so existing features may change to follow the specification. Breaking changes are
  clearly marked in `Changes`.
