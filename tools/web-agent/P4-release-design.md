# P4 release design — review required (base 07b2f5ad1)

**Status: proposal only.** P3 remains source-only. Neither the installer
nor the fixed probe executable is currently delivered in the App. Do not
advertise an install button or model connection on this basis.

## Existing build boundary

- `src/build/GhosttyResources.zig` copies the source plugin directory to
  `share/ghostty/polter/plugins/web-agent` using the generic SHIPPED list.
  It does not build a separate program or establish publisher trust.
- `tools/web-agent/build.zig` builds the existing fixed one-frame host; it
  has no connection to the main build. The source-only allowlist and
  trusted SHA inventory in `pack.py` / `PACKAGED.json` deliberately reject
  additional files. Do not put a locally built executable in that directory
  or change that verifier to accept arbitrary extras.
- `src/build/GhosttyXcodebuild.zig` passes optional
  `POLTER_CODESIGN_IDENTITY` / `POLTER_DEVELOPMENT_TEAM` to Xcode.
  The normal project has automatic signing, an empty development team and
  an ad-hoc identity; the optional identity is a generic Apple Development
  identity, not a pinned distribution publisher. The application bundle identifier alone is not a trust anchor.
- `tools/release-check.sh` explicitly does not attest to release artifacts
  or their signatures. There is no checked-in distribution-signing policy
  specifying a stable publisher requirement and verifying it on the final
  artifact. The release steps outside the repository are not evidence of
  that policy. A signature valid against its own designated requirement,
  the current executable's team, or an identity supplied by an untrusted
  bundle is not sufficient.

**Release prerequisite:** the release owner must establish the approved
stable Developer ID Application team ID and designated requirements for
the release bundle and both helpers, with a signed/notarized final artifact
and an independently reviewed trust policy. This is intentionally not an
environment-variable trust-on-first-use decision at runtime. Ad-hoc/debug
builds must remain source-only and must not advertise P4. Until this is
established, implement neither an unpinned signing fallback nor a
runtime source build. No private signing material belongs in the tree.

## Proposed publisher-side assembly

1. Retain source-only P3 pack verification unchanged. Build the existing
   standalone fixed Zig target in an isolated publisher build directory
   for the macOS architectures the App ships. Build a dedicated Swift
   macOS 13 helper from reviewed plugin installer sources at release time.
   It uses only Foundation, Security and Darwin; no runtime compiler,
   interpreter, package manager, checkout, arbitrary child process or
   network. Keep implementation and tests in the plugin's release tools.
2. Stage the two Mach-O programs as signed nested code in a fixed
   plugin-specific subdirectory of `Contents/Helpers` (not a user plugin
   directory and not executable data under Resources). Keep the existing
   plugin resource directory, extension and P3 SHA inventory unchanged.
   The precise staged path and Xcode copy/sign ordering require review
   against the authoritative release pipeline. Use a generic pre-sign
   nested-helper staging hook if needed, not application runtime code.
3. Sign each helper before sealing the enclosing App. Produce separately
   signed release metadata under the plugin resource directory (or a
   sibling release namespace so that P3's exact inventory remains valid).
   Bind immutable host and installer identifiers, both SHA-256 digests,
   plugin/protocol version, monotonic release revision, architectures,
   source commit, and the literal relative helper paths. Generate metadata
   from the final signed bytes, not unsigned intermediates. The outer
   signature seals this metadata. No post-sign edits, no ad-hoc fallback.
   Notarize/staple and verify the final distributable; validate the actual
   helpers with the approved pinned requirements, not merely the fact of
   a successful signing command. A missing helper, incorrect hash,
   wrong signer, mismatched architecture/version or unsealed resource
   aborts release rather than silently enabling P4.
4. Runtime helper locates its own enclosing App via its executable path,
   never through plugin discovery, environment variables, argv-supplied
   locations or a user-copy directory. Verify its actual path and signed
   enclosing App with Security.framework (strict validity, all architectures,
   nested code), then inspect sealed metadata, check both helpers'
   identifiers and pinned publisher requirements, and compare bytes on
   securely opened files. Do not execute the host for verification, and
   never reuse an arbitrary binary selected by the caller. Verify the
   exact bytes to be published, including after staging. Never infer
   publisher from the untrusted signed object.

## Explicit user operation (proposed, not currently available)

The static plugin Page can explain where the signed helper lives in the
actual release bundle; the user launches it directly with a fixed
`status`, `install`, `update`, or `uninstall` action, and confirms mutation
interactively after seeing scope and destination. No core agent launcher,
roles, RPC, callbacks, shell-script execution or bridge. No autonomous
operation when enabling the plugin, when Chrome starts, when Polter updates,
or when the extension opens. No path, origin, host name, command, URL or
profile parameter; no root/effective-root operation. Noninteractive
mutation refuses. A display of status never initiates an install. The
user's ordinary Chrome extension remains separately manually loaded.

Keep exactly the P3 host name, origin and stable per-user path:

- `com.polter.gemini_web.probe`
- `chrome-extension://kfncngcfohmfhebnnpfickijiefheieb/`
- `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.polter.gemini_web.probe.json`
- `~/Library/Application Support/Polter Web Agent Probe/chrome-gemini-web-native-host`

Use the real account's home from the OS user database. Default ordinary
Chrome user data location only (all its profiles); custom profiles/variants
and system-wide installs unsupported. Status reports absent, verified
local registration, update available, legacy/foreign/partial conflict, or
unverifiable; never reports browser reachability and never implies a
model connection. Leave the extension permission and protocol unchanged:
only the existing version/status probe, status not-connected. P2 manual
workspace remains the primary popup entry.

## Filesystem and migration review

Use P3's semantics as the baseline, but do not treat the P3 unsigned
self-consistent receipt as proof of publisher ownership. A complete source
P3 registration is a legacy conflict for P4; ask the user to explicitly
remove it using their trusted P3 checkout before installing P4. Never
automatically adopt it or delete a same-name object. A release receipt
must additionally contain the signed host digest and release identity,
with local receipt/manifest exact-match, publisher requirement and strict
signature checks on the installed code. Keep the release receipt schema
distinct from P3. For updates verify the existing signed host and all
owned objects, and require a supported monotonically newer release
revision; same exact release is a no-op. Do not trust a hash-only receipt
or implement automatic downgrade/repair. Removal only removes verified
owned files, never shared Chrome directories or extension data.

Implementation review requirements:
- Validate all ancestors top-down (owner, no group/world write, exact
  case/normalization, no symlink); use anchored directory descriptors and
  no-follow opens for checks and writes where possible. Reject nonregular
  objects, multiple file links, unexpected contents, unsafe ACLs including
  inherited mutating allows, lookup errors, and same-name system
  registration. No permission repair, traversal through user-specified
  paths, or sudo.
- Serialize cooperating invocations; preflight before writing. Stage
  private temporary files on the destination filesystem with exact modes
  (host 0700, receipt/manifest 0600, private new dirs 0700), validate
  ownership/ACLs and size/hash/signature, sync, then publish atomically
  without clobbering new entries. On update recheck owned objects and
  preserve the validated originals until success. Register last on install;
  unregister first on removal. Record each successful namespace operation
  before any fallible cleanup. Independently attempt each rollback and
  cleanup, reporting all failures explicitly. Atomic per file, not a
  cross-directory transaction: interrupted partial state must refuse
  further changes and report conflict, not be adopted. No arbitrary
  filesystem cleanup. State clearly that the same OS user's malicious
  processes are not an isolation boundary.
- Never launch Chrome or inspect any profile, webpage, account, credentials,
  or send model traffic. Do not add a command or message type to the
  existing fixed host.

## Release acceptance matrix and negative controls

All implementation tests use private ordinary fixture directories under the
designated poltertest account. Inject only test-local filesystem and trust
fixtures at internal seams, not public production CLI switches. No real
registration or profile access during development. Each test category has
an empty-filter baseline and a targeted count; intentionally weaken the
specific production guard, see the expected assertion fail (not compile
error), restore, retest.

| Category | Fixture pass and floor |
|---|---|
| Publisher policy | trusted requirement + sealed metadata passes; ad-hoc/wrong team/identifier/signature/hash/path/revision refuse; bypass pinned requirement and expect wrong-team assertion red |
| Explicit entry | status read-only; unknown options, root/effective-root, omitted interactive confirmation refuse; bypass confirm guard and expect no-mutation assertion red |
| Ownership | unsafe ancestor, mutable ACL, aliases, symlinks/hardlinks, system collision, foreign/legacy/partial directory refuse; bypass ACL guard and expect refusal assertion red |
| Lifecycle | absent/install/idempotent/status/update/uninstall; same revision with differing bytes and old revision fail; bypass exact installed digest check and expect modified-host assertion red |
| Recovery | fail each staging/publication/cleanup step and check independent restoration, no-clobber, rollback-incomplete diagnostic; move journal record below cleanup and expect leftover-file assertion red |
| Compatibility | unchanged P3 Python source tool, exact source pack inventory, unchanged P2 Node workspace and fixed host tests; fixed version/status synthetic frames only |

Only the mac release/test seat builds the full App, verifies the actual
artifact's nested paths, Mach-O slices, signature requirements, sealed
metadata/hash, signing order, minimum OS and notarization, then independently
checks installation and removal in ordinary Chrome in the authorized test
account. Any real Chrome test is separate and explicitly authorized.
No pass count or actual binary is claimed by this design.

## Scoped follow-up: offline artifact inventory

`release_inventory.py` and `test_release_inventory.py` implement the
independent byte-inventory slice only. They do not implement the installer,
signing requirement verification, release build integration, actual Mach-O
inspection, or a browser registration. The inventory tool's success is
strictly a byte-match result, explicitly not a publisher/signature approval.
An external asserted signature proof is not accepted as cryptographic proof.
For the local development candidate the authorized mac seat may independently
verify a preapproved pinned Apple Development identity; this is distinct
from public distribution and does not change the formal release requirements
above. See README for the read-only interface and fixture/floor handoff.
