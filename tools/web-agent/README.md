# Polter Web Agent

The official Chrome extension provides local connection status and Native Host
diagnostics. The Polter Codex Gemini launcher uses the AppleScript shim under
[`shim/`](shim/) and can run independently of the extension and Native Host.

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
  it in the Chrome extension manager, and remove any manually registered external host (none is registered or
  installed by this work). Do not overwrite a directory in use; verify a
  fresh directory and replace only with explicit user approval. Existing
  generic user settings stay untouched. Chrome extension load/reload and
  lifecycle are covered by the mac acceptance below.

## Resource artifact and manual loading

`plugins/web-agent/PACKAGED.json` is the SHA-256 manifest for 18
resource files plus the manifest itself. `pack.py` has the
literal allowlist and rejects extra/missing files/directories, symlinks,
manifest tampering and payload tampering. The host is **source only**:
reviewed fixed one-frame Zig implementation, and the inert manifest template.
No host executable, registration, tests, build files, Node dependencies,
private keys, caches, or installers ship. The module-type package.json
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
manifest key. The host template authorizes that single origin. The extension
requests only `nativeMessaging`. The popup links to Settings and both pages
offer a manual probe. A successful probe reports protocol 1, host component
0.1.0 and the fixed status `not-connected`.

The P3 development work does not open Chrome or create an actual user registration. The fixed host can be compiled **separately** by a
test worker, with no App build, and run against synthetic stdin/stdout only:
```sh
cd tools/web-agent
taskpolicy -b nice -n 19 zig build -j4 --summary all -Doptimize=ReleaseSafe
# actual standalone exe: tools/web-agent/zig-out/bin/chrome-gemini-web-native-host
```
No binary from this step belongs in the generic plugin directory.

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

The installer's status checks the registration on disk. Use the Chrome test
below to verify that the installed host answers both requests.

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
Restore the source after each control.

## #3705 offline verification

Run under `poltertest` on the same reviewed tree used to create the bundle.
Record its HEAD and the SHA-256 of the packaged inventory.

First, in a disposable copy, add
`<a href="workspace.html">人工交接</a>` to the popup. Run the static audit
filter below. Expect the popup link-list assertion in the named test to fail.
Restore the popup before the positive runs. To check the pack guard, change
`if files != expected or directories != expected_dirs:` to `if False:`
in that copy and run the Python filter below. Expect
`test_retired_workspace_rejected` to fail. Restore the guard.

```sh
(cd tools/web-agent && taskpolicy -b nice -n 19 node --test --test-name-pattern='popup and settings expose' tests/static-audit.test.js)
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -k test_retired_workspace_rejected -v
```

Then run from the repository root:

```sh
(cd tools/web-agent && taskpolicy -b nice -n 19 npm run test:baseline)
(cd tools/web-agent && taskpolicy -b nice -n 19 npm test)
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -k zz-nothing -v
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent -p test_pack.py -v
taskpolicy -b nice -n 19 node --test --test-name-pattern=zz-nothing tools/web-agent/shim/test/server.test.js
taskpolicy -b nice -n 19 node --test tools/web-agent/shim/test/server.test.js
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent/shim/test -p test_codex_task_launch.py -k zz-nothing -v
taskpolicy -b nice -n 19 python3 -B -m unittest discover -s tools/web-agent/shim/test -p test_codex_task_launch.py -v
taskpolicy -b nice -n 19 python3 -B tools/the-files-a-plugin-names-can-be-started.py
```

Report baseline and positive counts. Node may report files with no matching
subtests in the baseline. Create and verify the bundle with `pack.py` as
shown above. Use the resulting directory for the Chrome test.

## #3705 mac acceptance

The designated mac tester runs both checks serially as `poltertest`. Record
the reviewed source commit, package hash, extension version/ID, Chrome version
and the host executable hash and path. Keep the report free of account details.

1. **Packaged extension → Chrome → Native Host.** Open ordinary Chrome in the
   test account with its dedicated profile in the default Chrome data directory
   (the P3 installer targets that directory). Load the verified artifact's
   `chrome-extension/` unpacked. Check the fixed extension ID and
   `nativeMessaging` permission. Open the popup, follow Settings and inspect
   both extension page consoles for JS errors. Both pages should show idle
   connection status until the probe is clicked. Click in each page and
   record the resulting status and detail. For an additional check of the
   automatic diagnostic entry, open
   `chrome-extension://kfncngcfohmfhebnnpfickijiefheieb/diagnostic.html#request=<fresh lowercase UUID>`
   in the same profile and observe `#result=<same UUID>:ready:<extension version>`.
   The manual result should show protocol 1, version 0.1.0 and status
   `not-connected`. If the host is absent, record the failure state, review
   the P3 installer target as above, install from the same reviewed tree in the
   test account, and repeat. If testing an actual Polter app build too, use
   its Web Agent settings diagnostic button and inspect the returned version
   and state.
2. **Polter → Codex → Gemini → task channel.** Use the existing authorized
   Gemini configuration and the reusable Codex launcher from
   [CODEX-TASK-LAUNCH.md](shim/CODEX-TASK-LAUNCH.md). Use a dedicated acceptance
   task and worker with the launcher pointing to this reviewed tree. Keep a
   single Chrome instance with an authorized Gemini anchor tab during this
   pass. After the worker connects, use `task_dispatch` to submit exactly
   `请只回复 POLTER-3705-<fresh ASCII nonce>` with a newly chosen nonce and no
   other data. Observe the send and matching reply on the shim-owned Gemini
   tab, then check the same assistant reply in Codex and a receipt authored by
   the worker in that acceptance task channel. Record the nonce, observed reply,
   receipt, Codex version and launcher/shim source revision. If the request
   fails, capture the error and note the stage without resending until the
   tester has checked whether Chrome already sent the original message.

## P4 scoped offline candidate inventory (development only)

There is **no bundled installer or automatic registration** in this change.
The release-side handoff is described in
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
