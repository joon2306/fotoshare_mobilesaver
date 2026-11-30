# Building and installing the iOS Saver from Windows

The iOS app must be built on macOS with Xcode. The workflow `.github/workflows/ios-adhoc.yml` does this on GitHub's macOS machines, which are free for public repositories. It produces a signed **ad hoc** `.ipa` that installs only on iPhones registered in your Apple Developer account.

Everything below can be done from the Windows PC.

> **Never commit signing files** (`.p12`, `.key`, `.cer`, `.mobileprovision`, `.csr`) to the repository. It is public. They go only into GitHub **secrets**. `.gitignore` already blocks these file types. Keep the originals in a private folder outside any repository, and back them up.

## What you need

- The paid **Apple Developer account**.
- **Git Bash** (comes with Git for Windows; includes `openssl` and `base64`).
- **Apple Devices** app or iTunes installed (provides the iPhone USB driver).
- **pymobiledevice3** in a Python virtual environment, to read the iPhone's id, install the app and read its logs:
  ```powershell
  python -m venv D:\tools\pmd3
  D:\tools\pmd3\Scripts\python -m pip install pymobiledevice3
  ```

## One-time setup

### 1. Register the app's bundle id

developer.apple.com → Certificates, Identifiers & Profiles → **Identifiers** → **+** → App IDs → App:

- Bundle ID (explicit): `com.fotoshare.fotoshareSaver`
- No extra capabilities are needed. Background location is set in the app's `Info.plist`, not here.

If Apple says the bundle id is already taken, choose one based on a domain you own (e.g. `com.yourname.fotoshare.saver`). Change it in `ios/Runner.xcodeproj/project.pbxproj` (the three `PRODUCT_BUNDLE_IDENTIFIER = com.fotoshare.fotoshareSaver;` lines) and in `BUNDLE_ID` in the workflow.

### 2. Register the booth iPhone

Connect the iPhone by USB, unlock it and tap **Trust**. Then:

```powershell
D:\tools\pmd3\Scripts\pymobiledevice3 usbmux list
```

Copy the `UniqueDeviceID` (the UDID). In the developer portal → **Devices** → **+** → iOS, enter a name ("Booth iPhone 15") and the UDID.

### 3. Create the distribution certificate (in Git Bash)

Work in a private folder, e.g. `D:/private/fotoshare-signing`:

```bash
cd /d/private/fotoshare-signing
openssl genrsa -out dist.key 2048
openssl req -new -key dist.key -out dist.csr -subj "/emailAddress=YOUR_APPLE_ID_EMAIL/CN=YOUR NAME/C=XX"
```

In the developer portal → **Certificates** → **+** → **Apple Distribution** → upload `dist.csr` → download `distribution.cer` into the same folder. Then:

```bash
openssl x509 -in distribution.cer -inform DER -out distribution.pem -outform PEM
openssl pkcs12 -export -inkey dist.key -in distribution.pem -out dist.p12 \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
  -passout pass:CHOOSE_A_STRONG_PASSWORD
```

The `PBE-SHA1-3DES` / `sha1` options create a `.p12` that macOS's `security` tool can import. OpenSSL 3's defaults sometimes can't be imported.

### 4. Create the ad hoc provisioning profile

Developer portal → **Profiles** → **+** → **Ad Hoc** → choose the App ID from step 1 → the certificate from step 3 → the booth iPhone → name it e.g. `Fotoshare Saver AdHoc` → download the `.mobileprovision` file.

### 5. Find your Team ID

Developer portal → **Membership details** → **Team ID** (10 characters).

### 6. Add the GitHub secrets

In Git Bash:

```bash
base64 -w0 dist.p12 > dist.p12.b64
base64 -w0 "Fotoshare_Saver_AdHoc.mobileprovision" > profile.b64
```

GitHub → the repository → **Settings** → **Secrets and variables** → **Actions** → **New repository secret**:

| Secret | Value |
|---|---|
| `IOS_DIST_CERT_P12_BASE64` | contents of `dist.p12.b64` |
| `IOS_DIST_CERT_PASSWORD` | the `.p12` password from step 3 |
| `IOS_ADHOC_PROFILE_BASE64` | contents of `profile.b64` |
| `IOS_TEAM_ID` | your Team ID |

Delete the `.b64` files afterwards. GitHub never shows secret values again, and doesn't pass them to workflows started from forks.

## Building

GitHub → **Actions** → **iOS ad hoc build** → **Run workflow**. Or push a tag:

```bash
git tag ios-v1.0.0 && git push origin ios-v1.0.0
```

To only check that the app compiles (no secrets needed, nothing to install), untick **Sign the app** when starting the run, or run `gh workflow run ios-adhoc.yml -f sign=false`.

A build takes roughly 10–20 minutes. It runs `flutter test` first, so a failing test stops the build. When it finishes, open the run and download the artifact **fotoshare-saver-ios-adhoc-N** (a zip containing the `.ipa`). Artifacts are kept for 7 days.

## Installing on the iPhone (from Windows)

Unzip the artifact, connect the iPhone by USB (unlocked, trusted), then:

```powershell
D:\tools\pmd3\Scripts\pymobiledevice3 apps install path\to\fotoshare_saver.ipa
```

If iOS asks for **Developer Mode**, enable it in Settings → Privacy & Security → Developer Mode and restart the phone.

Installing a new build over the old one keeps the app's data: pairing, events and queue.

## Reading the iPhone's logs during testing

Useful for checking the background keep-alive, relaunches and uploads:

```powershell
D:\tools\pmd3\Scripts\pymobiledevice3 syslog live | Select-String -Pattern "Saver|fotoshare"
```

For example, "Saver restored the capture location session" appears when iOS relaunches the Saver and the keep-alive is restored.

## Maintenance

| When | What to do |
|---|---|
| Adding another iPhone | Register its UDID (step 2), edit the ad hoc profile to include it, download it again, update `IOS_ADHOC_PROFILE_BASE64` |
| Certificate or profile expires (yearly) | Repeat steps 3–4 (or just 4 for the profile) and update the secrets. Put a reminder in your calendar a month before. Installed apps stop opening once the profile expires. |
| Flutter upgrade | Update `FLUTTER_VERSION` in the workflow to the version you use locally |
| Build fails at "Use the newest installed Xcode" or signing | Check the run's log; GitHub's macOS images change over time |
