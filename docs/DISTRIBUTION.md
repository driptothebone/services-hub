# Developer ID distribution (separate from local builds)

`build.sh`, the Xcode project and the bounded local builder retain their existing
manual signer and designated requirement. **Do not change them to distribute.**
A Developer ID signature has a different designated requirement and does not
preserve the local installation's permission grants. No install, launch, service
control, account setup or publication is part of this route.

`notarize.sh` accepts an **explicit existing app**, not an assumed `dist` artifact.
It copies into an exclusively created output directory before signing. Existing
output, symlinks/hardlinks, input/output overlap, installed/source/managed output
locations and unrecognized executable/nested code are refused. It never modifies
the source app, `dist`, a bounded registry/current artifact or installed app. Keep
all output outside source checkouts, managed stores and Applications. Failed
candidates remain there for diagnosis; there is no automatic cleanup or retry
that overwrites them. Follow the workspace storage preflight before real packaging;
the script also enforces the portable 20 GiB floor plus an estimated copy/package
reserve, warning below 30 GiB. No native build is invoked.

## Explicit prerequisites

- A reviewed, complete app containing the widget, discovery bridge and CLI.
- A valid **Developer ID Application** certificate with private key, already
  available in the current keychain search list. `--identity` is its exact 40-hex
  certificate SHA-1; no first-identity selection, alternate-keychain search or
  credential/account configuration occurs. `--team` is the matching 10-character
  Apple team ID. Apple Development, ad-hoc and another team's identities fail.
- For submission only, an **already configured** notarytool keychain profile,
  selected explicitly using `--profile`. Use Apple's interactive credential
  workflow separately; do not put account passwords or tokens in shell commands,
  documents, logs or chat. The script never stores credentials.
- Apple command-line tools and Python 3. The strict bundle privacy policy described
  in [PUBLIC-EXPORT.md](PUBLIC-EXPORT.md) must be present and pass; no missing-policy
  fallback exists. App/CLI executables are never launched by this script.

## Signing-only preparation (default; no notary upload)

Replace the placeholder values with the reviewed artifact and certificate values:

```sh
./notarize.sh --app '/path/to/reviewed/Services Hub.app' \
  --output-dir '/path/to/new-distribution-candidate' \
  --identity "$DEVELOPER_ID_CERT_SHA1" --team "$APPLE_TEAM_ID"
```

The staged bundle is `Services Hub.app`; the version inside it names the ZIP and DMG when created.
The two helper executables are signed first, then widget, then app, using secure
timestamps and hardened runtime. Existing widget entitlements are extracted,
explicitly applied if nonempty, and compared after signing; no new entitlements
are introduced. Every component is independently verified for strict signature,
exact leaf-certificate fingerprint, Developer ID authority, team, runtime and
secure timestamp in both arm64 and x86_64 slices. A verification requirement also
enforces the Apple trust anchor and Developer ID Application certificate marker,
not just the certificate's name; a deep bundle verification follows. The strict privacy scan
runs on the staged signed app before any archive/upload.

Signing-only still accesses the selected signing key and Apple's timestamp service;
**no notary submission** does not mean offline signing. The offline test suite uses
stub tools instead and needs no key, account, network, native compilation or GUI.
`SUCCESS.txt` explicitly says `NOT SUBMITTED, NOT NOTARIZED`. Adding `--dmg` also
packages/signs a versioned DMG but still does not notarize, staple or assess it.

## Explicitly authorized notarization and optional DMG

Only after approval for real Apple uploads, add `--submit` and an explicit profile
to a signing command with a **new** output directory. Include `--dmg` for the image:

```sh
./notarize.sh --app '/path/to/reviewed/Services Hub.app' \
  --output-dir '/path/to/new-notarized-candidate' \
  --identity "$DEVELOPER_ID_CERT_SHA1" --team "$APPLE_TEAM_ID" \
  --submit --profile "$NOTARY_PROFILE" --dmg
```

The app is zipped and submitted with `notarytool --wait --output-format json`.
Both exit status and JSON must indicate success: only `Accepted` with a valid
submission UUID proceeds. Invalid/pending/malformed responses and transport failures
stop the route, retaining raw JSON/stderr and attempting a rejection log when an
ID is available. A log retrieval failure never hides the original failure.

The accepted app is stapled, staple-validated and Gatekeeper-assessed before DMG
creation. The DMG contains a byte/mode-checked copy of that app, license/notices,
status-correct installation text and an Applications link. This route does **not**
call the local `make-dmg.sh`. The staging script names the image `Services Hub-<version>.dmg`; the GitHub asset is named `Services-Hub-1.3.19.dmg` for this release.
The new image is verified by `hdiutil`, signed with an explicit secure timestamp,
and its actual certificate/authority/team checked. It is separately submitted,
stapled, validated and assessed as an image. Any packaging, signing, notary,
stapler, privacy or assessment failure prevents a success receipt. A partial route
can leave an accepted app and failed DMG; do not mistake either log for full success.

Only distribute the final versioned app/DMG. The ZIP is the pre-stapling upload,
not the final downloadable app. Evidence files, payload directories, extracted
public certificates and raw Apple responses are private preparation output, not
release assets. After a real run, independently mount/read back the final DMG,
verify its contained app/signatures/privacy and test Gatekeeper on a clean Mac;
`hdiutil verify` and stubs do not prove those real-system gates.

## Focused offline checks

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_distribution -v
```

These tests execute the real entrypoint and staging flow against synthetic plist/
executable fixtures. All signing, keychain, timestamp, archive, image, privacy and
Apple submission/assessment commands are stubs. They prove control flow, argument
contracts, refusal/preservation behavior and failure handling, **not** actual Apple
certificate trust, universal Mach-O integrity, widget runtime compatibility,
notarization acceptance, stapling tickets or clean-machine first-open behavior.
