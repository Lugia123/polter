# Web Agent · formal manual handoff UI (#3626)

Source-only release resources, plugin and extension version 0.4.0. This is
**not** a Gemini web adapter or model provider. The fixed local probe host
name and public key/ID remain unchanged from #3556. No account or real
browser is involved in the unit tests.

## 0.4.0 release UI

The popup starts with an unknown local host state, not an inferred connection.
Only the explicit fixed version/status probe can report a response; it never
authenticates a host or connects a model. Results are scoped to that open
page, not cached. Settings has six sections: General, Web AI, CLI Support,
Session Management, Connection Diagnostics, About. No provider/CLI is
connected. Active manual records are visible in their own open workspace;
the popup/settings only report the saved metadata count when opened (archived on load), not
live sessions. Reopening the popup or refreshing settings reads a new snapshot. Unavailable or malformed storage remains unknown. No extra
Chrome permissions. The marker uses the same purple visual palette, still
user-initiated, origin-restricted, inert and removed on navigation.

The old demonstration and all synthetic models/assets are kept only under
`tools/web-agent/offline-fixtures/` for offline regression; never load it as
the official extension. The exact pack inventory excludes this directory and
all simulation payload. Native host component version intentionally stays
0.1.0 (protocol 1). No new host binary or installer is shipped.

For #3626 handoff, the dedicated test seat runs Node baseline/suite and Python
pack baseline/suite in an isolated ordinary-account copy, no large builds and
no Chrome/account/install operations.
Negative controls in a disposable test-account copy:
- add a stale `test-page.html` to the candidate package; `pack.py verify`
  must reject unexpected/missing paths.
- put an `href="app.html"` on the popup and rerun the formal entry static
  test; expect its no-fixture assertion, not a syntax error.
- change diagnostics to invoke the controller automatically; the UI fixture
  must flag calls before the click.
- replace the displayed saved count expression `records.length` with `0` (only
  inside the template string); the saved metadata snapshot tests must fail at
  the valid nonempty count assertion. Replace the catch display with the empty
  display; the same tests must fail at the malformed/exception distinction.
- leave the diagnostics button disabled in `onResult`; the host failure and
  incompatible probe tests must fail at the button-enabled assertion. Replace
  the returned incompatible label with the ready label; the incompatible probe
  test must fail at the exact label assertion.
- remove only the call to `summarize()` in record replacement; the UI session
  summary test must fail when an answered record leaves the pending count.
- replace the settings navigation's `#about` with `#missing`; the six-linked-
  sections test must fail at the anchor list equality assertion.
Restore after every control before repeating the positive suite.
Create and separately verify a fresh temporary artifact against the trusted
source PACKAGED.json; list its exact file hashes. The final user directory is
the supervisor's responsibility.

## P2 / #3621: human-only handoff and versioned text exchange

Open the existing primary workspace from the popup. Up to 20 independent
records use worker/task/session labels, review or design intent, an explicit
service (currently only `gemini-web`) and a CLI compatibility **label**
(`codex`, `claude-code`, `opencode`). Each new or resumed record receives
a fresh request ID and a 30-minute deadline. No connection to a CLI or
provider exists. Confirm exact content and destination before producing a
handoff; edits invalidate confirmation. Manually submit only permitted content
to the service yourself, then paste the answer and re-enter worker/task/session/
request or import a matching versioned result. Both require confirmation.
Results are user-provided, never authenticated model messages.

The P1b `src/text-record.js` contract is now used by the workspace, with
version 1 neutral handoff and result envelopes. JSON and `POLTER TEXT 1`
(line-based key + JSON-encoded scalar) are deterministic reversible forms,
not Codex/Claude Code/OpenCode wire messages. Both preserve the question
verbatim, source, review/design intent, all identity fields and timestamps;
a result also includes the verbatim answer. Canonical text framing uses LF;
CRLF framing is accepted and escaped CR/LF inside bodies is preserved.
Manually entered textarea text follows the browser’s newline normalization;
an unchanged imported question retains its original decoded line endings.
Paste either form into the
workspace; imported handoffs are drafts and require new confirmation.
Unknown fields, duplicates, mismatches including the original question,
invalid dates, expired requests and over-limit text are rejected. Each
body has the existing 32,000 UTF-16 code-unit limit; whole exchange input
is bounded to 400,000. No executable fields or identity claims are supported.
The readonly text and explicit local downloads do not interpret markup.

Expiry is checked at confirmation/export, with a visible deadline and explicit
mark-expired action; no polling or background submit occurs. Expiry blocks
local confirmation, selection and handoff downloads, not visibility of text
already displayed, manually copied or sent elsewhere. Completed receipts
remain exportable until archived. Cancel, mark
error, mark expired or archive clears the record's bodies. Recovery allocates
a new request and requires new text/confirmation; collision with any other
current card rejects recovery without changing either card. Old results cannot bind
to recovered or completed requests. This is a local bounded workspace, not
a durable global replay registry: clearing/loading/reopening replaces its
memory, and exported or copied material is outside the lifecycle.

Explicit save/load/delete uses the existing metadata key, now with a
versioned metadata snapshot (legacy P2 metadata migrates as archived;
its CLI compatibility default is not historical source or identity).
Saving never includes text or confirmation. Reload starts empty; loading
archives all saved records, and recovery requires a fresh request. One
workspace tab at a time; saving replaces the prior snapshot. Deleting the
snapshot does not delete current memory. P1 synthetic demo is now isolated in tools/web-agent/offline-fixtures and never shipped. The P3 fixed probe and manual marker remain independent.

No actual model or CLI gateway, transport, network, tool execution, webpage
content access, automated submit, or account integration. Test instructions:
run the Node baseline and unit suite in the designated disposable test user
(`npm run test:baseline`, `npm test` in tools/web-agent), including the actual
workspace module's inert DOM fixture. Negative control: in the workspace
answer guard replace the full identity/question/timestamp comparison with
`true`; the workspace request mismatch test must fail at its missing-exception
assertion. For recovery collision, temporarily replace the filtered current workspace
list passed to workspaceDraft with an empty list; the recovery conflict
negative control must fail at its missing-exception assertion. Restore before
positive suite and pack verification. Real Chrome,
model, CLI, account and native host are not tested by these unit tests.

## Plugin mechanism and limits

- `plugins/web-agent/plugin.json` follows the page-plugin schema. Today
  `Plugin.load` requires an exec or a preview with a nonempty extension list.
  A manifest with only a settings page is rejected. We use the narrow
  `.polter-web-agent-preview` synthetic marker (no MIME claims, file scope,
  no network or edits; the page never actually reads the marker). No exec
  or agent_cli is declared. The same static `ui/index.html` is the general
  Plugins > Page tab and optional marker preview. It does not use either
  bridge. No new menu, RPC, role, launcher, or build option.
- **Marker routing is the existing file-preview contract, not a plugin
  launch command.** A user may create a harmless synthetic file named
  `demo.polter-web-agent-preview` inside an authorized project/workdir and
  explicitly open it with the normal file-preview UI after enabling Web
  Agent. No contents/magic/schema are required or inspected by this plugin;
  it displays the static instruction page. The core
  `App.poltergeistPreviewCandidates` supplies installed manifests and their
  effective enabled states, then `rpc.openPreview` calls `Plugin.previewFor`
  with the path and optional preferred key. The normal files ticket still
  has to succeed (existing scope/access checks); on a match the descriptor
  names key `web-agent`, render `page`, page `ui/index.html`, file scope,
  edits=false and the actual discovered plugin directory. The settings
  Page tab is separate and does not need a marker or file ticket.
  Routing for the supplied manifests:
  - Enabled + marker suffix (case-insensitive, final extension only):
    automatic route or explicit `preferred=web-agent` matches.
  - Disabled: automatic marker route is `none`; explicit key returns
    `specified_disabled`, not a fallback. A missing preferred key returns
    `specified_not_found`. A nonempty explicit key never falls back;
    Web Agent enabled but explicitly selected for an ordinary suffix returns
    `specified_unsupported`. These are plugin-choice statuses inside the
    normal file response, not new file-access refusal codes.
  - Empty preferred key is automatic selection. A bare hidden filename
    `.polter-web-agent-preview` is extensionless; a filename ending in
    `.polter-web-agent-preview.txt` is text. Neither is a marker.
  - With the normal shipped text, Markdown, CSV and image plugins enabled,
    ordinary .txt/.md/.csv/.png and extensionless files keep their existing
    routes. This plugin declares no MIME alternatives. General plugin
    priority/tie-breaking remains unchanged; a user plugin claiming the
    same suffix could compete. This suffix is not an exclusive permission
    or an OS file association, nor a new core type.
  - The selector assertions use the actual five manifest files and
    synthetic paths. Generic files_open regression verifies descriptor and
    ticket semantics; actual host UI routing is still pending mac testing.
- `settings.json` has enabled=false. `Settings.readFirst` prefers the
  user's settings, including explicit off and malformed files. The native
  host is never a plugin resident, even with enabled=true. No events,
  calls, groups or executable dependencies are requested. Wants is
  disclosure, not an OS sandbox. The shipped plugin only displays
  instructions; the settings page cannot dispatch supervisor commands.
- `GhosttyResources.zig` adds the key to the existing generic shipped
  list, which generates SHIPPED and copies its directory to
  `share/ghostty/polter/plugins/web-agent/`. No dedicated build flag.
  The App scan prioritizes user directories and deduplicates both directory
  name and manifest key. A valid user copy wins; a broken same-name
  directory may hide the bundle in the App scan. SHIPPED strays are
  **reported but still loaded**; absence of SHIPPED means unknown.
  Neither generic management nor this preview automatically removes stale
  directories. Do not silently trust same-name user copies.
- The current generic installer copies directories, not a signed allowlist.
  The independent verifier below checks exact paths and every SHA-256;
  macOS acceptance must use it on the **actual** resulting bundle, not
  merely on this tree. No automatic runtime enforcement or signing is
  claimed.
- Browser and Polter settings are separate. Disabled/removed Polter plugin
  cannot remove a manually loaded browser extension. The user must remove
  it in the Chrome extension manager, clear its synthetic state if desired,
  and remove any manually registered external host (none is registered or
  installed by this work). Do not overwrite a directory in use; verify a
  fresh directory and replace only with explicit user approval. Existing
  generic user settings stay untouched. Chrome extension load/reload and
  lifecycle integration are unverified.

## Resource artifact and manual loading

`plugins/web-agent/PACKAGED.json` is the SHA-256 manifest for exactly 29
resource files, plus the manifest itself (30 files). `pack.py` has the
literal allowlist and rejects extra/missing files/directories, symlinks,
manifest tampering and payload tampering. The host is **source only**:
reviewed fixed one-frame Zig implementation, and the inert manifest template.
No host executable, registration, tests, build files, Node dependencies,
private keys, caches, or installers ship. The synthetic test *page* is a
runtime demonstrator, not the test suite. The module-type package.json
lets Node verify the same ES modules without copying them. The source is
needed for standalone host compilation; the App does not compile or launch it.
The existing generic App resource copy is also source-only.

From the repository root, in an isolated test account/worktree:
```sh
out=$(mktemp -d)/web-agent
python3 tools/web-agent/pack.py create "$out"
python3 tools/web-agent/pack.py verify "$out"
# For the actual App resource directory (mac seat, after build):
python3 tools/web-agent/pack.py verify "$ACTUAL_APP/Contents/Resources/ghostty/polter/plugins/web-agent"
```

A verifier must use a trusted manifest from the reviewed source/commit, not a
manifest received from the same untrusted artifact. Supply `--trusted PATH`
when necessary. Checksums are integrity checks, not authenticity signatures.
If resources change, review their diffs and regenerate the manifest via
`pack.metadata(pack.SOURCE)` explicitly; do not regenerate to explain away
an unexpected artifact mismatch.

The plugin settings Page tab includes the human instructions. If approved by
the user, open Chrome's extensions manager, turn on developer mode, select
Load unpacked and point to the verified `chrome-extension/` directory.
Expected ID `kfncngcfohmfhebnnpfickijiefheieb` is derived from the public
manifest key; template origin is exactly that ID. Permissions are nativeMessaging (unchanged fixed probe), activeTab and scripting (explicit current-page marker only). No persistent host permissions, background or content scripts. The popup defaults to the manual workspace and separately
links to the synthetic control page. The fixed version/status button is
manual; no host registered means not connected/unavailable. Even a successful
probe only means the fixed host answered with protocol 1 and component
0.1.0, status not-connected. Unknown component/protocol/status fails closed.
It never means Polter, a web model, or any CLI is connected.

The P3 development work does not open Chrome or create an actual user registration. The fixed host can be compiled **separately** by a
test worker, with no App build, and run against synthetic stdin/stdout only:
```sh
cd tools/web-agent
taskpolicy -b nice -n 19 zig build -j4 --summary all -Doptimize=ReleaseSafe
# actual standalone exe: tools/web-agent/zig-out/bin/chrome-gemini-web-native-host
```
No binary from this step belongs in the generic plugin directory.

## Explicit Gemini page marker (#3617)

In the current official Gemini tab, open the extension popup and explicitly
click **显示本页标记** or **移除本页标记**. The marker is a small,
non-interactive top-center label reading “Polter Web Agent · 本页已标记，模型尚未接入”.
It is not a binding, a model identity assertion, a probe result or a busy status.
Both commands are idempotent. Navigation/pagehide clears the document-local
marker; reopening the popup does not query or automatically restore it. No
storage carries the marker between tabs/documents.

The popup queries only the selected tab in the current window after a trusted
click, uses its ID and HTTPS origin only, and rejects all origins other than
`https://gemini.google.com`. The single fixed main-frame function repeats the
origin check before DOM access to cover navigation races. It owns its DOM
node and closed shadow label; it does not inspect existing content or use
URL paths/parameters. No network, input/send, external payload or CLI forwarding.
The status/error texts are fixed; raw browser errors are not surfaced.
P2 manual workspace and P3 fixed Native Messaging probe are separate and unchanged.

Test in the test account with the offline Node suite and pack fixtures only.
Ground checks: temporarily bypass the injected origin guard and run the
“injected origin guard” test (wrong-origin assertion); temporarily bypass the
preflight guard and run “preflight exact origin” (wrong-origin assertion).
Restore both before running the suite and baseline. For ordinary Chrome,
the user separately reviews the new temporary permissions and manually checks
show twice, remove twice, reload/navigation, non-Gemini rejection, and visual
placement; no real browser/profile/account is exercised by development.

## P3: developer source tool for a local read-only probe on macOS Chrome

From a **trusted reviewed source checkout** (Python 3 and the repository Zig
toolchain on PATH), run:

```sh
python3 -B tools/web-agent/probe_install.py status
python3 -B tools/web-agent/probe_install.py install
# After reviewing the displayed destination, explicitly approve:
python3 -B tools/web-agent/probe_install.py install --confirm
# Later, rebuild/update from the same trusted checkout:
python3 -B tools/web-agent/probe_install.py update --confirm
python3 -B tools/web-agent/probe_install.py uninstall --confirm
```

No paths, keys, tokens, ports or Chrome flags are needed by this source tool.
Ordinary users do not yet have a bundled zero-configuration installer: that
is the separate P4 delivery. This opt-in is not
automatic on plugin activation or browser startup. The installer uses the
account's actual home directory, no sudo, and the default ordinary Google
Chrome user data location (all profiles under that data location, **not**
custom user-data-dir, Canary, Chromium or Chrome for Testing). The only
registration is
`~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.polter.gemini_web.probe.json`.
Its sole origin is `chrome-extension://kfncngcfohmfhebnnpfickijiefheieb/`;
the absolute stable executable is
`~/Library/Application Support/Polter Web Agent Probe/chrome-gemini-web-native-host`.
See [Chrome Native Messaging manifest and locations](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging).

The installer is a repository tool, not browser/extension runtime code; no
installer or binary ships in the plugin resource package. It verifies the
source resource inventory against its reviewed checkout manifest, builds with
the existing standalone Zig target into a temporary prefix, and installs only
that binary. Do not run from an untrusted checkout or with an untrusted Zig
toolchain. Checksums and the private installation receipt are integrity/
ownership consistency checks, not signatures or protection against malicious
processes running as the same OS user. The tool refuses foreign or incomplete
same-name files, aliases, symlinks and hardlinks; it will not repair or delete
an ambiguous installation. Every ancestor is checked top-down: trusted root/
account ownership above the home, account ownership at/below the home,
no group/world write. Darwin extended ACLs with any mutating allow ACE
(including inherited grants) are conservatively refused, even if a deny ACE
might override them; deny-only ACLs are allowed. ACL lookup errors fail closed.
Use a private, non-writable-by-others temp ancestor for the test fixtures. Cooperating invocations are serialized; don't
manually modify the target paths while the tool runs. Writes are atomic per
file, not a global transaction. Publication is journaled before temporary cleanup;
ordinary operation failures attempt every separate restoration and cleanup.
Any recovery failure is explicitly reported as incomplete rollback, with
individual errors. Interrupted/power-loss partial installs are refused, not silently adopted. Uninstall removes only
the verified probe files, leaving shared Chrome directories and the extension
alone. A system-wide same-name host is a conflict, never overwritten.

Status verifies local registration/receipt only; it does not launch Chrome
or test reachability. In Chrome open the extension's popup or Settings > Connection diagnostics and explicitly click the button. “本机固定探针已应答” means it received
the two fixed messages' expected replies, not the identity of the host publisher
or model; the returned status is still
`not-connected` and **Gemini / Polter CLI 未接入**. The default P2 manual
workspace remains unchanged. No website, model, account, CLI, arbitrary
message, or background service is connected by the probe.

P3 fixture tests (test account only; no actual registration):
```sh
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_probe_install.py -k zz-nothing -v
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_probe_install.py -v
```
For the negative control in a disposable test-account copy, bypass the
receipt equality check (replace only that condition with `False or`) and
run `-k test_modified_binary_refused`; expect the missing-exception assertion.
Restore and repeat the fixtures. Additional audit negative controls:
- bypass the account-home ownership/write permission condition and run
  `-k test_writable_home_refused` (missing exception);
- bypass the ACL mutating-allow guard and run
  `-k test_home_acl_write_grant_refused` (missing exception);
- move the publication record below temporary unlink (temporarily emulate the
  previous bug) and run `-k test_post_publication_temp_cleanup_failure_rolls_back`
  (leftover registration);
- make the rollback attempt helper rethrow immediately and run
  `-k test_multiple_restore_failures_still_attempt_all` (expected explicit
  incomplete rollback and independent attempts).
Restore the source after each control. Use the P2 Node and resource test commands
below to check UI and package integrity. Actual installation in ordinary
Chrome is explicitly not part of these automated tests.

## P2 test handoff

Run the Node baseline and complete extension suite below in the isolated
test environment of the account designated by the user. The development
seat writes fixtures only if its role does not authorize execution.
For a genuine ordinary-input negative control in a disposable copy, replace
only the matching-task/session/worker guard in manual.js with
`require(true, 'worker/任务/会话不匹配');`. Run
`node --test --test-name-pattern="manual mismatch" tests/manual.test.js`
from tools/web-agent. Expect failure at the missing-exception assertion,
not a parse failure. Restore before running the suite or pack verification.
Also replace `require(value === true, '需要人工确认');` with
`require(true, '需要人工确认');` and run the "manual confirmations" filter;
restore and retest. No website, network, real model or actual CLI is needed.
The P2 DOM fixture imports the actual workspace module, dispatches ordinary
input/change/click events and intercepts only local storage and Blob download.
It is not a real Chrome test. Test both confirmation phases after field edits.
For a UI negative control in a disposable copy, replace the body of
`invalidate` in `ui/manual.js` with an empty block (leave the snapshot check
intact); run `node --test --test-name-pattern="UI question confirmation" tests/manual-ui.test.js`
and `node --test --test-name-pattern="UI answer rejects" tests/manual-ui.test.js`.
Both should fail at the checkbox-reset assertion, not parsing.
Separately replace only
`fields.every((field, index) => field.value === snapshot[index])` with `true`;
the same filters should fail after the fixture changes a value without an
input/change event, at the missing-confirmation error assertion. Restore
all mutations before the baseline/full suite and trusted package verification.
The UI fixture also interleaves two bindings through handoff, return,
cancel, archive and restore, and checks the actual receipt Blob bytes,
explicit metadata save/load/delete, and reopening without body replay.
Absence of P1 entry and payload is covered by static audit; probe.test.js exercises the fixed
probe transport and click-only trigger, without Chrome.

On an isolated browser, verify multiple custom bindings, manual input/output,
cancel/archive/resume, wrong task/session, save/close/reopen/load/delete,
plain-text download, and the fixed probe in the popup and settings. Use only ordinary
non-sensitive fixture text. No browser/real site or account was opened by
the development seat.

## Test handoff (P1 and P2)

Run only in the user-designated account’s isolated test environment, never during another
build in the same tree. These are targeted, no Chrome, App or whole-tree test.
Report actual SHA, binary path, counts and baselines; historical #3556 test
counts are not evidence for this migrated tree.

From repository root:
```sh
(cd tools/web-agent && taskpolicy -b nice -n 19 npm run test:baseline)
(cd tools/web-agent && taskpolicy -b nice -n 19 npm test)
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -k zz-nothing
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -v
(cd tools/web-agent && taskpolicy -b nice -n 19 ../../tools/zig-test-watchdog --watch native-host-test -- zig build test -j4 --summary all -Dtest-filter=zz-nothing)
(cd tools/web-agent && taskpolicy -b nice -n 19 ../../tools/zig-test-watchdog --watch native-host-test -- zig build test -j4 --summary all)
taskpolicy -b nice -n 19 tools/zig-test-watchdog -- zig build test -j4 -Demit-macos-app=false --summary all -Dtest-filter=zz-nothing
taskpolicy -b nice -n 19 tools/zig-test-watchdog -- zig build test -j4 -Demit-macos-app=false --summary all -Dtest-filter=3565
taskpolicy -b nice -n 19 python3 tools/every-shipped-plugin-string-has-chinese.py
taskpolicy -b nice -n 19 python3 tools/the-files-a-plugin-names-can-be-started.py
```
Standalone host test target covers only the fixed host, not the core. It has
25 declared tests, JS has 122 declared cases across 13 files (including eight
formal UI cases: four per entry), Python pack has 15 declared cases (8 direct
+ 7 actual CLI subprocesses); core filter 3565 adds two declared tests. These
are static counts only. Node no-match may count each test file (13), not actual
subtests.

Existing generic regression filters to run individually against the same
baseline (`zig build test` via watchdog, -j4, --summary all):
- `a bundled plugin directory` (SHIPPED/strays)
- `a plugin in the user's own directory` (user classification)
- `switching a shipped plugin off` and `the user's parameters are not topped up`
- `a resident that subscribes to nothing`
- `2758 S6: files_open names`, `2758 S6: a plugin asked for by name`,
  `2758 S6: a refused path stays refused` (generic ticket/descriptor route)
- `the shipped image plugin claims`, `the shipped markdown plugin wins`
- `agent_cli: the shipped Claude Code adapter`, `a launcher not switched on for the role`

### Assertion negative controls

Use a disposable isolated copy; restore each mutation before next run, read
the failing assertion line and then re-run the original. Do not regenerate
PACKAGED.json after intentionally mutating a resource.

1. Change `plugins/web-agent/settings.json` enabled:false to true. Run core
   filter 3565; red at `testing.expect(!settings.enabled)` (not a parse error).
2. Remove only `"web-agent",` from generic shipped list. Run Python
   `-k test_shipped_list_names_preview_once`; red at the count assertion.
3. In `src/probe.js` (under the extension), weaken
   `if (response.status !== HOST_STATUS.NOT_CONNECTED)` to
   `if (false && response.status !== HOST_STATUS.NOT_CONNECTED)`.
   Run `node --test --test-name-pattern=未知数据 tests/probe.test.js`
   from tools/web-agent; red at expected unavailable.
4. In the same probe, weaken
   `if (version !== COMPONENT_VERSION)` to `if (false && version !== COMPONENT_VERSION)`.
   Run `node --test --test-name-pattern=未知组件版本 tests/probe.test.js`;
   red at expected incompatible.
5. In host source, replace `return error.UnknownKind;` in parseRequest with
   `query = .status;`. Run standalone host target with
   `-Dtest-filter='an unknown query kind is rejected'`; red at expectRejected
   / ExpectedRejection, not compilation. This is the only host mutation;
   never use the result outside the synthetic unit test.
6. In pack.py replace `if metadata(directory) != expected:` with
   `if False and metadata(directory) != expected:`. Run Python
   `-k test_modified_payload_rejected`; red at assertRaisesRegex, not an
   import error. Restore; extra/missing/symlink/self-rehashed tests must also pass.

7. CLI-entry floor (#3566): in pack.py, replace **only** the
   `verify(args.directory, args.trusted)` immediately below
   `if args.command == "verify":` with `pass` (leave create intact).
   Run:
   ```sh
   taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -k test_cli_verify_missing_payload -v
   ```
   It must fail at `assertRejected`'s returncode assertion (0 unexpectedly),
   not merely stderr matching. Run all CLI cases on restored code:
   ```sh
   taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -k test_cli -v
   ```
   Positive verify/create must exit zero; missing directory, missing file,
   modified bytes, self-rehash and explicitly wrong external trust must
   exit nonzero with their specific diagnostics and no success banner.
8. Marker route floor: in `Plugin.zig` temporarily replace only
   `std.ascii.eqlIgnoreCase(declared[1..], ext)` in `previewClaims` with
   `std.mem.eql(u8, declared[1..], ext)`. Run the filter
   `3565: Web Agent marker routes` under the same watchdog command; it must
   fail at the uppercase path's expected Web Agent route (not compilation).
   Restore and run filter 3565 with baseline.

Remaining mac acceptance (isolated config; no Chrome needed for these
checks):
- Actual App resource size/path/hash and SHIPPED; plugin list/default off,
  settings Page UI and explicit toggle with no resident; open the marker
  through the normal file preview route, including disabled/explicit and
  ordinary-file behavior.
- Valid same-name user plugin precedence; damaged same-name user directory
  (invalid manifest) masking bundled copy; remove that directory and rescan
  to recover the bundled row.
- Stray bundled directory omitted from SHIPPED: reported, still loaded by
  existing contract, not silently deleted. A removed user copy exposes the
  bundled copy; pure user removal disappears on rescan. Verify expected
  behavior of an actual residual bundled directory and document cleanup.
- Toggle and retain user's enabled=false and parameter/settings file
  through reinstall/update/removal/reappearance, including malformed user
  settings not falling through to shipped defaults. No automatic browser
  uninstall or host cleanup is claimed.
- Existing plugin/CLI/role regression.
 No Chrome/App startup in the development
seat. Windows/Linux functionality untested; generic resource presence does
not claim platform support. Chrome native messaging/extension loading,
registration, permission confirmation, rollback/reload, actual integration
and site/API approval are not delivered in this preview.

## P4 scoped offline candidate inventory (development only)

There is **no bundled installer or automatic registration** in this change.
The host source, P3 source pack/installer, extension and message protocol are
unchanged. The release-side handoff is described in
[P4-release-design.md](P4-release-design.md).

The existing standalone publisher build remains the producer of the host.
After the authorized build/signing seat has produced the final signed bytes,
stage only the fixed filename `chrome-gemini-web-native-host` in a dedicated
candidate directory. The following development-side tool reads bytes only
and prints its result to stdout (no program execution, profile or network):

```sh
python3 -B tools/web-agent/release_inventory.py inventory CANDIDATE
python3 -B tools/web-agent/release_inventory.py verify CANDIDATE EXTERNAL_REVIEWED_MANIFEST.json
```

The first command produces an **unapproved** SHA-256 inventory, including
the declared fixed component/protocol identifiers and byte count. It does
not establish that the file really implements the protocol, is a Mach-O,
has the expected architectures, is signed, or came from this checkout.
The second command compares the exact schema and bytes against an
independently supplied, reviewed reference outside the candidate. Never
regenerate the reference from a candidate to explain away a mismatch.
The candidate must contain exactly one fixed regular single-link file; an
extra/missing file, symlink, hardlink, empty/changing file, duplicate JSON
key or mismatching inventory is refused. This is an integrity check on a
stable, explicitly selected snapshot, not a defense against malicious
processes modifying its contents concurrently.

**Signature/publisher verification remains a separate mandatory release
gate.** A hash comparison or arbitrary external JSON assertion is not
a cryptographically verified signature proof. Until an approved pinned
publisher requirement and the actual signed artifact are provided and
independently checked, the tool cannot approve signing, installation,
or a release. For the local development candidate, the designated mac
seat may verify an independently approved Apple Development identity;
public distribution still requires the separate release policy. The
tool deliberately does not invoke codesign, launch any binary or accept
a runtime signer assertion.

The ordinary byte fixtures require no real executable or Chrome.
Run in the authorized `poltertest` account only:

```sh
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_release_inventory.py -k zz-nothing -v
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_release_inventory.py -v
```

Negative control in a disposable test-account copy only: temporarily skip
the mismatch exception in `verify`, then run `-k test_modified_bytes_refused`;
expect the missing-exception assertion, not a compile/import failure.
Restore the production guard before any positive run. This is distinct
from and does not change the existing P3 source checks.

## P1 / #3634: experimental Gemini page automation

This is **page automation, not a model protocol or provider connection**.
In ordinary Chrome, sign in yourself and select the official Gemini tab.
Both `/app` and `/u/<n>/app` conversation routes (including subpaths and
query parameters) are recognized. Open the popup, enter a message and click “发送并取回” once to authorize
sending that exact message. Alternatively click “仅抓取当前回答” to read
only the latest recognized response container, without sending. Keep the
popup open. Text and diagnostics are displayed as text only and are not
saved or passed to the native host. No manifest change, permanent site
permission, background script, automatic retry, or periodic polling.

The send operation observes DOM changes only for that request (maximum
120 seconds), with a 2.5-second quiet window and candidate generation
indicators. Same-origin navigation within either app route continues waiting;
leaving the app route or unloading the document aborts the operation. A
quiet window is a heuristic, not proof that the service has finished.
The supervisor observed the real Chinese Gemini UI: a Quill editor under
`rich-textarea` with `role="textbox"` and `aria-label="为 Gemini 输入提示"`,
a `button[aria-label="发送"]` appearing only after native text insertion,
and `model-response message-content` for the answer body. The bridge uses
selection-based native insertion and prefers the body over the enclosing
response. It keeps observing DOM mutations while waiting for the button.
Other fallback selectors, generation indicators and the complete popup
workflow remain unverified. If
recognition fails, inspect the bounded visible candidate summaries
(tag, role, aria-label, class; no surrounding page text). If CAPTCHA,
verification or rate limiting appears, stop; there is no bypass. Do not
resend after timeout without first checking whether the message was sent.

Only the user can perform the actual ordinary Chrome acceptance: in an
existing conversation, click once and check one sent message and the
returned plain-text answer; record the screenshot or pasted result.
Also check capture-only, internal SPA navigation and navigation interruption.
The selectors above were observed independently; the extension's complete
send-and-capture path, streaming indicators, sign-in and popup lifetime
remain unverified on the real site.

Offline verification measured by the supervisor **before the real-DOM revision**
(ordinary account, isolated
APFS clone of the #3634 candidate based on `6b86f4893`; the development
worktree was not mutated):

| Command / control | Measured result |
| --- | --- |
| `npm run test:baseline` | 14 file-level container results, no subtests, 0 fail; confirms the empty filter is effective |
| `npm test` | 132/132 subtests pass, 0 fail; includes 10 new P1 subtests (0.4.0 had 122) |
| A: replace `if (!event.isTrusted || pending) return;` with `if (pending) return;` | 1 fail, AssertionError in trusted-click fixture: “untrusted click must not query or send” |
| B: replace the `answer` selector's final `return null;` with `return document.body;` | 1 fail, AssertionError in capture-only fixture expecting `no-answer` |
| Restore each mutation and rerun its targeted fixture | 1/1 pass each |

The negative controls were performed only on the isolated clone, not the
development worktree. These are offline measurements; they do not establish
the actual Gemini DOM selectors or a successful real-page interaction.

Real-DOM revision: three additional fixtures are declared (internal SPA
transition, external navigation/document unload, failed native insertion).
The existing normal send fixture now also verifies deferred button
appearance, native editor insertion and response-body priority. Proposed
additional negative controls: unconditionally abort the `navigate` callback
(the same-app transition must fail); replace native insertion with direct
text assignment (the native insertion/deferred-send assertions must fail);
return the latest wrapper without checking its body (the normal reply
assertion must fail because it contains the wrapper heading). These
revision-specific controls and the revised suite are awaiting execution.
