# MCP OAuth — deferred

Bundled OAuth support is outside the [initial MCP scope](IDEAS_MCP.md).
Streamable HTTP accepts a Bearer token from a configured command; that command
can already use an external OAuth implementation.

## Direction

Credentials are another command's output, not an interactive subsystem inside
the agent loop.

* Login is an explicit operator action.
* Credential retrieval is noninteractive.
* The MCP transport consumes a token without owning its acquisition.
* Service configuration composes the transport and credential command.
* A bundled helper must remain replaceable by a script or password manager.
  * Removing it must not prevent MCP from using other token-producing commands.

## Possible commands

These are design sketches, not commands promised by the initial implementation.

```sh
m8 oauth login PROFILE --resource https://example.com/mcp
m8 oauth token PROFILE
m8 oauth logout PROFILE
```

* `login` performs discovery and explicit authorization.
  * Authorization code with PKCE and a temporary loopback callback is a natural fit.
  * Print the authorization URL; opening a browser is only a convenience.
* `token` writes a valid access token to stdout.
  * Refresh noninteractively where possible.
  * Fail clearly when another operator login is required.
  * Never unexpectedly open a browser or ask the model to authorize access.
* `logout` removes locally stored credentials.
  * Attempt server-side revocation where supported.
  * Do not imply that local deletion guarantees server-side revocation.

## Authority and storage

* Store credentials in restricted files, separate from definitions and ledgers.
* Bind credentials to their authorization server, resource, and granted scopes.
* Discovery metadata is information, not permission to send existing credentials
  to a newly advertised endpoint.
* Credential values travel to the transport, not into ordinary tool receipts.
* Authentication failure does not initiate interactive login inside a tool call.
* Reconnection must not silently replay an uncertain, potentially side-effecting call.

## Later implementation

Discovery, registration, refresh, and session recovery can be designed when this
feature is taken up. Their complexity does not belong in the initial MCP adapter.
The boundary remains useful even if m8 never ships its own OAuth commands.
