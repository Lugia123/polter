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

## Ordinary Chrome setup

The unpacked extension in this bundle has ID
`ndopgobkodggfeacepanidgncdbbcjid`. Compare it with the ID in
`chrome://extensions` after loading. For an older unpacked copy with a
different ID, remove that Chrome entry and load the updated folder.
The public manifest key supplies a stable ID. The signed release and the
authenticated App–host connection supply trust.

Version 0.2.1 requires Chrome's `debugger` permission and keeps
`nativeMessaging` optional. Preview the operator's intended `prepare` or
`update` with `setup/extension.py`. After the user confirms the permission
change, run the same command with `--apply --accept-debugger` and follow the
Chrome load or reload prompt. Attaching to a tab requires a separate
explicit authorization for the current tab and document.

Run `python3 -B setup/native_host_registration.py register --app /path/to/Polter.app`
to preview the per-user registration in ordinary Chrome's default profile
location. Use `--host debug` or `--host attach` for an independently signed host.
After approval, repeat with `--apply`. `rollback` previews the
removal and `rollback --apply` removes a registration only when its bytes and
ownership marker match the registration generated for the verified App.
Keep that release in place until rollback. For a different release path,
roll back the old registration before registering the new one.

A publisher-owned build must supply `_PUBLISHER_POLICY` and
`_VERIFY_SIGNED_RELEASE` in `setup/native_host_preflight.py`. The verifier
checks the candidate App and embedded host against independently pinned
release signing requirements and supplies the trusted inventory for that
release. A candidate path and a generated plan are never trust inputs.
Without the publisher configuration, the registration helper reports
missing trust for all operations.
