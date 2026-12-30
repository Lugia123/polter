# macOS Web Debugger broker

From the native-host directory, `install-mac-release` stages the
LaunchAgent, broker and all three Host binaries together. The narrower
`zig build install-broker --prefix /path/to/staged/Polter.app -Dmac-bootstrap-policy=/path/to/approved-header.h`
stages only the broker at `Contents/Helpers/polter-web-debugger-broker`.
The publisher completes release signing and the App handles explicit
SMAppService registration. See [the release build instructions](../README.md).

The reviewed C build header supplies `POLTER_WEB_DEBUGGER_APP_MACH_SERVICE`
and `POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE`, and the five distinct
`POLTER_WEB_DEBUGGER_*_REQUIREMENT` values for `BROKER`, `APP`, `HOST`,
`DEBUG_HOST` and `ATTACH_HOST`. The broker checks its running signature
and requires a non-root audit session. Ordinary MCP is a separate entry point.

## App C interface

Compile `../control/mach_control.c` with blocks support, link
Security.framework, CoreFoundation.framework and libbsm, and expose
`../control/mach_control.h` to the App. The two clients use public
`bootstrap_look_up`. The broker uses public `bootstrap_check_in`.
Each endpoint receives an audit trailer through `mach_msg` and checks the
sender's exact role with Security.framework using that message's
`audit_token_t`. All endpoints check the kernel effective UID and audit
session. Clients bind subsequent replies to the complete audit token of
the verified broker that acknowledged the initial transport handshake.
The App's registered socket path is sent only after that handshake.

Serialize calls per client. `open_app` returns NULL on local setup failure.
`send` queues a copy and returns 1, returns 0 if a previous command still
owns the slot, or returns -1 on invalid input or a closed transport.
`poll` returns 1 for a verified message, 0 when there is no message,
or -1 on terminal transport failure. Call `close` exactly once.
Lookup, receive and signature checks run on workers. Client close drops
the receive rights without waiting for an in-progress signature check.
An absolute application deadline still belongs to the caller.

The fixed message structure has `version = 1`. Requests set
`operation` and the fields below and zero unused fields. Tagged replies
set `reply_to` to the corresponding request opcode. `STATUS` uses
`ok = 0` or `1`. The App deadline fields use absolute
`clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` nanoseconds. `socket_path` has
104 bytes including the terminating NUL.

| App operation | Request fields | Expected behavior |
| --- | --- | --- |
| `REGISTER` | `generation`, `socket_path` | Register the existing same-user Unix listener. Generations increase on this control client. |
| `CHOOSE` | `request`, `generation` | Send only from the user's explicit native action in this instance. On success receive `GRANT` with `request`, `role`, `generation`, `deadline_uptime_ns`, `host_audit_token`, `app_proof`, and `host_proof`. |
| `ARMED` | `request`, `generation` | Send after the App records the grant on the exact listener generation and prepares the original-stream verifier. The broker sends App `STATUS` and Host `SELECTED`. Their arrival order can differ. |
| `CANCEL` | `request`, `generation` | The selected App abandons its outstanding grant. |
| `UNREGISTER` | `generation` | Retire the listener's registration and cancel any selected grant. |

The broker pushes `OFFER` with `request`, `role`, `generation`, and
`deadline_uptime_ns` to registered App instances in this login session.
It pushes `CANCEL` with `request` and `generation` when an offer or grant
is withdrawn. It accepts the first valid explicit choice and denies a
second concurrent Host selection request while an offer or grant is live.

The App compares all 32 bytes of `host_audit_token` against the kernel's
`LOCAL_PEERTOKEN` on its accepted Unix descriptor and verifies the exact
role signature. It binds that descriptor to the granted listener
generation, sends `app_proof`, compares `host_proof`, and consumes the
grant before acknowledging with `0x01`. Later broker cancellation applies
only to unconsumed grants. The App's separate browser-operation permission
prompt follows this transport exchange.

## Host binding and lifetime

The Host requests one `SELECT` with its signed role and original
`deadline_uptime_ns`. The broker holds that request until the selected
App arms the grant. Its `SELECTED` carries the same role and deadline plus
`socket_path`, `app_proof`, and `host_proof`. The Host connects once and
checks the running App's signature against the original Unix peer token
before exchanging proofs. The broker opens no Unix data socket.

The broker checks the original deadline on each transition, expires
offers after at most 30 seconds, checks dead reply-port names and cleans
up after unregister or cancel. Its workers cap signature checks and the
state queue separately. Each client also has bounded queues. A kernel
no-senders notification on a private port closes a client when the broker
loses its reply right. The App rejects expired grants locally and clears
unconsumed grants on close. The Host uses the smaller of one second and
its remaining approval time for direct connect, signature and proof
exchange.
