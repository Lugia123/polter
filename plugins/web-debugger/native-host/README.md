# Native Messaging hosts on macOS

The count host and the debug host have separate executables, Chrome ports,
registration manifests, signing identities and authorizations.
`debug-host-manifest.template.json` identifies the debug port
`com.polter.web_debugger.debug` and its fixed Chrome extension origin. Its
path is a placeholder. A publisher prepares the real registration from the
verified release and its exact signed debug executable before any installation.

## Read-only debug protocol

Chrome uses 4-byte native-endian length framing. The selected App uses one
LF-terminated JSON object per message over the verified Unix stream. Each
JSON object is at most 512 bytes. Unknown or duplicate fields, raw CR or LF
in JSON, invalid UTF-8 and invalid field values end the session. A document
token contains 1–128 ASCII letters, digits, underscores or hyphens.

| Direction | JSON fields |
| --- | --- |
| Chrome → App | `{"type":"debug_open","document":"doc"}` after the user's explicit page action |
| App → Chrome | `{"type":"debug_ready","ok":true}` after the App's separate approval. Use `ok:false` to deny. |
| App → Chrome | `{"type":"dom_read","id":1,"document":"doc"}`. ID is a strictly increasing nonzero u32 on the connection. |
| Chrome → App | `{"type":"dom_result","id":1,"document":"doc","ok":true,"elements":0,"links":0,"forms":0}`. Failure uses `ok:false` and omits the three counts. |
| App → host | `{"type":"debug_cancel","id":1,"document":"doc"}` for the outstanding command |
| Either side → host | `{"type":"debug_stop"}` |

Counts are u32 totals for `document.querySelectorAll("*")`, `a[href]` and
`form` in the current top-level document, excluding child documents and
shadow DOM. The document token and ID correlate one request at a time.
Only an authenticated App may approve or issue a read.

Approval lasts at most 30 seconds from opening the native port. The
approved connection lasts at most 60 seconds from approval. Each read
lasts at most 3 seconds from dispatch, within the current session.
Cancel, stop, EOF on either side, mismatched responses and timeouts
close both directions. The browser handler must detach when the port
closes. A new connection requires a new user action and App approval.

## Independent attach protocol

The attach executable uses `com.polter.web_debugger.attach` and its own
approval, signing requirement and Mach role. It shares the codec and relay
implementation with the DOM host. Its message types are `attach_open`,
`attach_ready`, `attach_run`, `attach_result`, `attach_cancel` and
`attach_stop`. A run carries `id`, `document`, `action` and `args`.
A result carries `id`, `document`, `ok` and, on success, the action's
matching `result` object. Limits are 2 KiB for commands and 16 KiB for
results including their envelope. The host enforces the action, argument
and result schemas in `src/attach_protocol.zig`. The extension and App
own tab binding, single-writer approval, visible script and breakpoint
ownership, and detach cleanup. They must not retry on session loss.

## Publisher handoff

Use a single reviewed JSON policy to generate the App's compile-time
header and stage the unsigned LaunchAgent and all four executables:

```sh
zig build prepare-mac-release --prefix /path/to/release-metadata \
  -Dmac-release-policy=/path/to/approved.json
zig build install-mac-release --prefix /path/to/staged/Polter.app \
  -Dmac-release-policy=/path/to/approved.json
```

The metadata output is `include/polter-web-debugger-release.h`. Force-include
that header when compiling the App's `control/mach_control.c`. Use the
same frozen policy for both targets. The bundle output contains the broker
and the three independent Host binaries under `Contents/Helpers`, and
`Contents/Library/LaunchAgents/<launch_agent_label>.plist`. Stage into the
release assembly before nested signing and final App signing.

The policy has these fields:

- `version` is the integer `1`.
- `developer_id_team` is the publisher's approved Developer ID Team ID.
- `signing_identifiers` supplies the five exact, distinct code identifiers
  under `app`, `broker`, `count`, `debug`, and `attach`.
- `launch_agent_label` is the stable release agent label and plist basename
  without the suffix.
- `app_mach_service` and `host_mach_service` are the approved distinct names
  advertised by the LaunchAgent and compiled into all control clients.

The generated header pins the exact code identifier and Team ID to Apple's
Developer ID Application certificate chain. The build does not obtain or
approve these inputs. Missing policy fails the release targets. Default
development hosts continue to reject missing trust. The lower-level
`install-app-helpers` and `install-broker` targets remain available for
independent staging. `-Dmac-bootstrap-policy` is the existing header-only
option for those targets and is incompatible with `-Dmac-release-policy`.

On explicit user enable, the App verifies its packaged release, obtains
the plist basename from `polter_web_control_agent_plist_name()`, and uses
`SMAppService.agent(plistName:)` and `register()`. The bridge requires
`.enabled` status. On explicit disable, revoke browser grants and close the
control client, then call `unregister()`. The LaunchAgent keeps its
bundle-relative executable path and is demand-launched via its two Mach
services. Staging does not modify registration. Chrome Native Messaging
registration is a separate explicit action through the verified registration
helper's `--host count`, `--host debug` and `--host attach` operations.

See [Apple's bundled helper guidance](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos)
and [Developer ID requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements).

The Host sends one v1 Mach `SELECT` after authenticating the broker's
kernel audit trailer on the fixed Host service. It supplies its build
role and original absolute `deadline_uptime_ns` on `CLOCK_UPTIME_RAW`.
The broker authenticates the actual process and role, isolates the login
session, rejects ambiguous grants and returns `SELECTED` only after the
user's selected App arms that grant for its listener generation. The
Host gets a path and a pair of one-shot proofs. The broker never sees the
Chrome document token. See [broker/README.md](broker/README.md) for the
shared App C API and the broker staging target.

The Host connects once and verifies the running App from the kernel
peer token on that stream. The App verifies the corresponding Host
signature and registered process before sending the first 32-byte proof.
The Host compares that proof, sends the distinct 32-byte host proof and
waits for the App's one-byte `0x01` acknowledgement of consumption. The
broker must give each side the same proof pair through its authenticated
Mach control plane. No browser message reaches the data stream before this
exchange. The host-side connect and verification window is no greater
than one second or the remaining approval time, whichever is shorter.

During selection, Chrome EOF, an extra Chrome frame or the original
deadline closes the control client and discards the grant. The descriptor stays with
the asynchronous worker until successful handoff. If the platform
signature check is still running, the host caller can exit without
waiting for it, and a late worker result closes its descriptor. The OS
closes remaining descriptors on process exit. Once handed off, the relay
owns the stream and closes it on cancellation or either side's EOF.

The approved Mach service, broker executable and App registration code
are external release inputs. The host starts no service and changes no
registration by launching.
