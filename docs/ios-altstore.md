# Installing the iOS Saver with AltStore (free Apple ID)

Without a paid Apple Developer account, the Saver is installed with **AltStore**, which signs it with a normal, free Apple ID. The app then works fully, but its signature **expires every 7 days**, so it must be **refreshed before every event**.

For the paid route, see `ios-adhoc-build.md`.

## How it fits together

| Piece | Where | Role |
|---|---|---|
| Unsigned `.ipa` | GitHub Actions → **iOS ad hoc build** with **Sign** unticked | The app, ready for AltStore to sign |
| **AltServer** | Windows PC | Signs apps with the free Apple ID, installs AltStore, refreshes apps |
| **AltStore** | Each iPhone | Holds the sideloaded apps and refreshes them through AltServer |

Free Apple ID limits: 3 sideloaded apps per iPhone (AltStore counts as one), 7-day validity. The Saver iPhone needs AltStore + Saver, and the Reader iPhone AltStore + Reader.

## One-time setup on the Windows PC

1. **iTunes and iCloud from Apple's website**, not the Microsoft Store versions. AltServer needs them installed and running. If the Microsoft Store versions are already installed, follow the alternate steps in AltStore's troubleshooting guide. Check whether the Apple Devices app (Microsoft Store) conflicts with iTunes.
2. **AltServer for Windows** from altstore.io. Install it, start it, and check that its icon appears in the system tray.
3. Use a **separate free Apple ID** for AltServer, not the main account. Any Apple ID works; it doesn't need a developer membership.

## One-time setup on each iPhone

1. Connect the iPhone to the PC by USB, unlock it and tap **Trust**.
2. In iTunes, select the iPhone and enable **Sync with this iPhone over Wi-Fi**, so later refreshes work without the cable.
3. AltServer tray icon → **Install AltStore** → choose the iPhone → sign in with the free Apple ID.
4. On the iPhone: **Settings → General → VPN & Device Management** → trust the developer profile of that Apple ID.
5. **Settings → Privacy & Security → Developer Mode** → on, then restart the iPhone.
6. **Turn off automatic iOS updates** (Settings → General → Software Update → Automatic Updates). A new iOS version can stop AltStore working until it's updated.

## Getting the unsigned .ipa

```powershell
gh workflow run ios-adhoc.yml -R joon2306/fotoshare_mobilesaver -f sign=false
gh run download -R joon2306/fotoshare_mobilesaver -n fotoshare-saver-ios-unsigned-<run number>
```

Or on GitHub: **Actions → iOS ad hoc build → Run workflow**, untick **Sign**, then download the artifact `fotoshare-saver-ios-unsigned-N` from the finished run. It's kept for 14 days.

## Installing or updating the Saver

With the iPhone connected (or on the same Wi-Fi with Wi-Fi sync on) and AltServer running:

- **From the PC:** AltServer tray icon → **Sideload .ipa** (on Windows, hold **Shift** while clicking the tray icon if it isn't shown) → choose the iPhone → pick `fotoshare_saver_unsigned.ipa`.
- **Or on the iPhone:** copy the `.ipa` to the iPhone's Files app, then AltStore → **My Apps** → **+** → pick the file.

Installing a newer `.ipa` over the existing Saver keeps its data (pairing, events, upload queue).

AltStore adds a suffix to the app's bundle id when signing. That's expected and doesn't affect the Saver.

## Refreshing before every event (required)

**Within 7 days before each event, at home with internet:**

1. Start the PC with **AltServer**, iTunes and iCloud running, connected to the internet (re-signing contacts Apple).
2. Put the iPhone on the **same Wi-Fi** as the PC, or connect it by USB.
3. iPhone → **AltStore → My Apps → Refresh All**.
4. Check that the Saver (and AltStore itself) shows **7 days** remaining.
5. Open the Saver once to confirm it starts.

Do this for **both** iPhones (Saver and Reader). Refreshing can't be done at the venue, because the booth network has no internet.

**If the Saver has expired:** it won't open. Videos recorded by LumaBooth stay in the camera roll. After a refresh, opening the Saver runs a catch-up scan, so they're uploaded late but not lost.

## Event checklist additions

- [ ] AltStore refresh done in the last 7 days on the **Saver iPhone** (days remaining ≥ number of days until the event ends)
- [ ] AltStore refresh done in the last 7 days on the **Reader iPhone**
- [ ] iOS automatic updates off on both iPhones
- [ ] Saver opens and shows **Background capture is ready**
