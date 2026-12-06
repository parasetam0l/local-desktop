# Releasing LocalDesktop

Releases are built by the **Release** GitHub Actions workflow
(`.github/workflows/release.yml`). It runs only when started by hand, builds
both apps from the same commit with the same version, runs the unit tests, and
creates a **draft** GitHub release with:

- `LocalDesktop-<version>.dmg`: the Mac app (macOS 14 or later), signed with a
  Developer ID certificate and notarized by Apple.
- `LocalDesktop-<version>.ipa`: the iPhone and iPad app (iOS 17 or later), an
  Ad Hoc build for the devices registered with the developer team.

Publishing the draft starts the **Appcast** workflow
(`.github/workflows/appcast.yml`): it signs the DMG with the update key and
attaches `appcast.xml`, the feed installed Mac apps check for updates. After
that, the **Install page** workflow (`.github/workflows/install-page.yml`)
publishes the IPA on GitHub Pages, with the page iPhones and iPads install from
and the `manifest.plist` the iPhone app checks for updates.

```
Release (run by hand) → draft release → you publish it → Appcast → Install page
```

Both apps offer new versions by themselves: the Mac app asks before installing
(menu bar icon → gear → Check for Updates…), and the iPhone and iPad app shows
a banner. Use the same version of both apps, since the workflows build them
from the same commit with the same version and build number.

The URLs the apps read live in `project.yml`: `SUFeedURL` (the Mac update
feed), `LDUpdateManifestURL` (what the iPhone and iPad app checks) and
`LDReleasesURL` (where it opens release downloads). They must point at this
repository's GitHub Pages site; the Install page workflow fails if the manifest
URL it publishes is not the one in `project.yml`.

## One-time setup

You need the paid Apple Developer Program membership of the team the project
signs with, a repository where Actions can run, and the secrets below.

### Secrets

Add these under Settings → Secrets and variables → Actions. The workflows never
print them, and a missing one fails the run with its name.

| Secret | Holds |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | the Developer ID Application certificate and its private key, exported as `.p12` and base64-encoded |
| `DEVELOPER_ID_P12_PASSWORD` | the password chosen for that `.p12` |
| `NOTARY_APPLE_ID` | the Apple ID email notarization submits with |
| `NOTARY_PASSWORD` | an app-specific password for that Apple ID |
| `APP_STORE_CONNECT_KEY` | the contents of an App Store Connect API key (`.p8`) |
| `APP_STORE_CONNECT_KEY_ID` | that key's key ID |
| `APP_STORE_CONNECT_ISSUER_ID` | the issuer ID shown next to the key |
| `SPARKLE_PRIVATE_KEY` | the EdDSA private key that signs each DMG for Sparkle |

### 1. Developer ID certificate (Mac app)

Create a **Developer ID Application** certificate in the developer account,
then export it from Keychain Access (My Certificates → the certificate →
Export) as a `.p12` with a password. Never commit it; only the two secrets
above carry it.

`project.yml` pins the Mac app's signing identity with `CODE_SIGN_IDENTITY`,
set to the certificate's SHA-1 hash, because a team can have more than one
certificate with the same name. Point it at the certificate you export, and
`DEVELOPER_ID_P12_BASE64` must be that same certificate: the Release workflow
compares the two and stops with a mismatch error otherwise. Set
`ENABLE_HARDENED_RUNTIME` and the Release configuration's `--timestamp` code
sign flags (both already in `project.yml`) if you set the project up from
scratch.

### 2. Notarization credentials

`Scripts/notarize.sh` submits with `xcrun notarytool` and waits for the
verdict, printing Apple's log when it is not accepted. It reads
`NOTARY_APPLE_ID` and `NOTARY_PASSWORD` (an app-specific password from
account.apple.com → Sign-In and Security → App-Specific Passwords) and takes
the team ID from `DEVELOPMENT_TEAM` in `project.yml` unless `TEAM_ID` is set.

### 3. App Store Connect API key (iPhone and iPad app)

The IPA is archived unsigned and signed only on export, with an automatic
signing identity and an Ad Hoc profile. That needs an API key from App Store
Connect → Users and Access → Integrations → App Store Connect API, with the
App Manager role; store its `.p8` contents, key ID and issuer ID in the three
`APP_STORE_CONNECT_*` secrets.

`Packaging/ios/ExportOptions.plist` holds the export method (`release-testing`,
which is Ad Hoc), `signingStyle: automatic` and the team ID; keep its team ID
equal to `DEVELOPMENT_TEAM` in `project.yml`.

### 4. Sparkle update key

The Mac app verifies an update with the EdDSA public key in `SUPublicEDKey`
(`project.yml`), so the DMG must be signed with the matching private key. To
create a fresh pair, download the Sparkle release the Appcast workflow pins,
run `bin/generate_keys`, put the private key in `SPARKLE_PRIVATE_KEY` and the
public one in `SUPublicEDKey`.

**Keep the private key.** Nothing else can sign updates that installed copies
accept: if it is lost, they have to be reinstalled by hand with a build that
carries the new public key.

The Appcast workflow downloads Sparkle's tools at a pinned `SPARKLE_VERSION`
and refuses the archive unless it matches `SPARKLE_SHA256`; bump both together
when you upgrade Sparkle.

### 5. GitHub Pages

Settings → Pages → Build and deployment → Source: **GitHub Actions**. The
Install page workflow deploys from the default branch, into the
`github-pages` environment, on the URLs the repository already publishes to.

## Making a release

1. Land everything on the default branch. Both apps are built from that commit,
   and release notes list its commits since the previous release.
2. Go to Actions → **Release** → Run workflow, and enter the version as
   `1.2` or `1.2.3`. It becomes tag `v1.2.3`; a tag or release that already
   exists fails the run.
3. The workflow checks the version and the secrets, installs XcodeGen,
   generates the project, runs the unit tests, imports the certificate into a
   temporary keychain, and archives the Mac app.
4. It checks the Mac app: Developer ID signatures and secure timestamps on the
   app and on Sparkle's helpers, the hardened runtime flag, and that
   `SUPublicEDKey` is a 32-byte Sparkle key.
5. It archives the iPhone and iPad app unsigned, exports it as an Ad Hoc IPA,
   and checks that it is signed for distribution, carries the right version,
   has an Ad Hoc profile rather than a development one, and that the profile
   lists devices.
6. It notarizes the app and the DMG, staples both, and creates the draft
   release with install instructions and the changes since the last release.
7. Read the notes, edit them if you like, and **publish** the release.
8. Appcast attaches `appcast.xml` to it, then Install page publishes the IPA,
   `manifest.plist` and the feed to Pages. Installed apps see the new version
   only after that: drafts and releases without an `appcast.xml` are never
   offered.
9. Check it: open the install page in Safari on a device, and use Check for
   Updates on a Mac.

Build numbers are `date +%s` at release time, so every release is higher than
the one before and Sparkle sees it as newer. The version is the input; both
apps get both values.

## Scripts

| Script | Does |
| --- | --- |
| `Scripts/notarize.sh` | submits a zip, DMG or pkg to Apple's notary service, waits, and prints the log on failure |
| `Scripts/make-dmg.sh` | builds the installer DMG with dmgbuild (packages pinned by hash in `Packaging/dmg/requirements.txt`); it does not sign |
| `Scripts/sparkle-sign.sh` | build phase that re-signs Sparkle's helpers with the app's identity, so notarization accepts them |
| `Scripts/verify-update-signature.swift` | checks an EdDSA signature the way an installed copy does, before the feed is published |
| `Scripts/install-page.py` | builds the Pages site: `index.html`, `manifest.plist`, the IPA and icons |

## Troubleshooting

- **Missing secrets**: the run stops with the names of the ones that are unset.
- **Certificate mismatch**: the imported `.p12` is not the certificate
  `CODE_SIGN_IDENTITY` pins; export that one, or update the pin.
- **Ad Hoc profile expiring**: the release warns when the profile has under 60
  days left, because Xcode reuses it until then and releases signed with it
  stop opening afterwards. Delete the profile in the developer account and run
  a release to get a new one.
- **Notarization rejected**: the run prints Apple's log; the usual causes are a
  helper that is not signed with a secure timestamp, or a missing hardened
  runtime.
- **Install page fails**: it needs the newest published release to carry a
  `LocalDesktop-*.ipa`, and some published release to carry an `appcast.xml`.
- **Failed build**: the `xcodebuild-log` artifact on the run holds the full log.

## Building locally

`./build.sh` builds both apps; `./build.sh --test` runs the unit tests;
`./build.sh --client --install` installs the iOS app on a cabled iPhone or iPad
(`DEVICE=<UDID>` picks another device, `--team <TEAM_ID>` signs with a
different team). After adding or removing files, run `xcodegen generate`, which
`build.sh` does itself.
