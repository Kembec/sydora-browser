# Submitting Sydora for iPhone and iPad

Bundle ID: `SYDORA_IOS_BUNDLE_ID` of `iOS/Identity.xcconfig` (`scripts/ios-bundle-id.sh` prints it; a fork overrides it in `iOS/Identity.local.xcconfig`), team `5QAM4Z73EV`, version `1.0`, German only.

## In the repo

- Texts: `fastlane/metadata/` (name, subtitle, description, keywords, URLs, categories, notes for App Review)
- Privacy manifest: `iOS/Sydora/PrivacyInfo.xcprivacy`
- Privacy policy: `website/datenschutz/`, published with the site once merged

To send the texts (needs an App Store Connect login or API key; submits nothing):

```bash
fastlane deliver --app_identifier "$(scripts/ios-bundle-id.sh)" --skip_binary_upload true --skip_screenshots true --submit_for_review false
```

## Made locally, not in the repo

`build/` is ignored. Recreate with `scripts/app-preview.py` (a debug build, status bar set to 9:41):

| Slot | Files | Required |
|---|---|---|
| iPhone, 6.3" (iPhone 18 Pro) | `build/app-store/screenshots/iphone-6.3/` (1206x2622) | yes |
| iPhone, 6.9" | `build/app-store/screenshots/iphone/` (1320x2868) | no |
| iPad, 13" | `build/app-store/screenshots/ipad/` (2064x2752) | yes |
| iPhone Duo, outer | `build/app-store/screenshots/duo-aussen/` (1398x2034) | from April 2027 |
| iPhone Duo, inner | `build/app-store/screenshots/duo-innen/` (2853x2007) | from April 2027 |
| Preview, iPhone | `build/app-preview/Sydora-Preview-iPhone-886x1920.mp4` | no |
| Preview, iPhone Duo | `build/app-preview/Sydora-Preview-iPhoneDuo-886x1920.mp4` | no; format unconfirmed |

Poster frame for the previews: the logo at the end, about 23 s.

App Store Connect asks for the medium iPhone ("iPhone with Dynamic Island", 6.1" or 6.3") and does not take the 6.9" size there, so the iPhone shots come from an iPhone 18 Pro. On a fresh simulator, the first keyboard brings up an English tip about slide typing; turn it off before taking the shots:

```bash
xcrun simctl spawn <udid> defaults write com.apple.Preferences DidShowContinuousPathIntroduction -bool true
```

To upload the iPhone 6.3" and iPad shots in place of the ones in App Store Connect (an API key with at least the App Manager role, its `.p8` in `~/.appstoreconnect/private_keys/`):

```bash
ASC_KEY_ID=<key id> ASC_ISSUER_ID=<issuer id> scripts/upload-screenshots.sh
```

## Before submitting

1. `website/datenschutz/`: have the text checked, merge, and open https://sydora.kembec.com/datenschutz/.
2. Create the app record in App Store Connect, with primary language German.
3. Archive with Xcode 27.1 or later, and upload: the iOS workflow does this for a tag `ios-v<version>` (see below).

## TestFlight from GitHub Actions

`.github/workflows/ios.yml` tests every push that touches `iOS/` or `Shared/`. Once the tests pass, it uploads to TestFlight:

- **Nightly:** every such push to main. The version is the one after the newest `ios-v*` tag (1.0.3 after `ios-v1.0.2`), or `MARKETING_VERSION` from the project if that is higher.
- **Release:** a tag with the version, which App Store Connect then gets submitted for review:

  ```bash
  git tag ios-v1.0.2 && git push origin ios-v1.0.2
  ```

- **By hand:** Actions → iOS → Run workflow, with a version or, left empty, as a nightly.

The build number is the run number. Once a version is out, App Store Connect refuses further builds of it; with the release tagged, the nightlies go on with the next version by themselves. The Mac app's tags are `v*`, so neither triggers the other. Without the secrets the upload is skipped.

All jobs run on the `xcode-27` runner image with Xcode 27, as in Hackler. Older Xcodes leave out the iPhone Duo layout (`ReservedLayout.swift`, Swift 6.4 / iOS 27.1 SDK) without an error, so the archive step fails if the SDK is older than iOS 27.1. From April 2027 App Store Connect takes only builds made with the iOS 27 SDK anyway.

Repo secrets:

- `ASC_API_KEY_ID`, `ASC_API_ISSUER_ID`, `ASC_API_KEY_P8` (contents of the `.p8`): the team key "Sydora GitHub Actions" (`9ZLCU383CU`, role Admin, so Xcode may create the distribution certificate and profiles itself).
- `IOS_CERTIFICATE_P12` (`base64 -i ios-ci.p12`), `IOS_CERTIFICATE_PASSWORD`: the "Apple Development" certificate `28Y6W75MBZ` the archive signs with, valid until 2027-11-09. Without it every fresh runner would make a new development certificate until the team's limit is reached.

Key, CSR and certificate are in `Sydora-Signing/` (`ios-ci.*`), next to this repo. To renew, make a certificate from the CSR with the API key (`POST /v1/certificates`, `certificateType` `DEVELOPMENT`) or on developer.apple.com, then:

```bash
openssl x509 -inform DER -in ios-ci.cer -out ios-ci.pem
PW=$(openssl rand -base64 24)
openssl pkcs12 -export -legacy -inkey ios-ci.key -in ios-ci.pem -out ios-ci.p12 -passout pass:"$PW" \
  -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
gh secret set IOS_CERTIFICATE_P12 --body "$(base64 -i ios-ci.p12)"
printf %s "$PW" | gh secret set IOS_CERTIFICATE_PASSWORD
```

## Answers in App Store Connect

| Question | Answer |
|---|---|
| Age rating | "Unrestricted Web Access": yes, which gives 16+. Everything else: no |
| App Privacy | Search History, not linked to the user, not for tracking, for App Functionality. Nothing else |
| Content rights | Shows third-party content (websites): yes |
| Encryption | Declared in `Info.plist` (`ITSAppUsesNonExemptEncryption` false: only Apple's own frameworks) |
| Price | Free |
| EU trader status (Digital Services Act) | Yours to declare |
| App Review contact | Yours to fill in |

Why App Privacy reads this way: Apple exempts traffic to the open web, and the relay holds only ciphertext it cannot read. What is typed for suggestions leaves the device for the search engine, so it is declared.
