# macOS peer signature gate

The App passes `POLTER_WEB_DEBUGGER_PEER_HOST` for its accepted Unix stream.
The native host passes `POLTER_WEB_DEBUGGER_PEER_APP` for its connected Unix
stream. The process role and descriptor come from local control flow. The
gate reads the kernel's `LOCAL_PEERTOKEN` and checks the running peer through
Security.framework. The caller keeps ownership of the descriptor.

A trusted publisher build supplies `POLTER_WEB_DEBUGGER_APP_REQUIREMENT` and
`POLTER_WEB_DEBUGGER_HOST_REQUIREMENT` as C string literals and links Security
and CoreFoundation. Each requirement must constrain the approved Developer ID
Application publisher and the exact code signing identifier for its role.
Both must be present and parse. The expected role must match and the other
role must fail its requirement. Development builds without this policy fail
closed. No runtime configuration source supplies signing conditions.

`POLTER_WEB_DEBUGGER_SIGNATURE_MATCHED` passes only the signature gate. The
caller must still bind this exact connection to the instance the user selected
through trusted bootstrap before opening a Web Debugger session. The component
has no production caller. Release requirements, bootstrap, and verification of
the socket and Security API behavior on the minimum macOS version are pending.
