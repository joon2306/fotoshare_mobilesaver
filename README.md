# Fotoshare Saver

Flutter recorder companion for Android and iOS. It pairs with the booth PC by scanning its pairing QR code, schedules local capture windows, scans the photo library for videos in those windows, and uploads originals in resumable chunks.

## Run

```sh
flutter pub get
flutter run
```

Scan the booth PC’s pairing QR while connected to the booth Wi-Fi. Current servers include a persistent `serverId`, which Saver uses to match Bonjour discoveries to the paired PC. Existing pairings keep using their saved address. Scan a new QR to enable rediscovery if that pairing predates server IDs.

## Capture and network behavior

Both platforms collect videos whose gallery creation date falls between the scheduled start and 15 minutes after the end, excluding the final cutoff. Regular scans look back 15 minutes so they can find delayed renders. For back-to-back events, videos saved from the next event’s start belong to that event. Android checks for a stable file size. On iOS, Saver queues committed Photos assets directly, exports the file when uploading, and clears the export cache after each attempt.

Android uses a foreground service, event-start alarms, boot restoration and Wi-Fi network binding. iOS uses a background location session, photo-library change notifications and a 30-second fallback scan. It arms when staff open Saver or save an event within 12 hours of the start and stops after the grace period, final scan and pending uploads. When iOS relaunches Saver in the background, Saver restores the location session and resumes its queue. Local notifications remind staff 15 minutes before start and at the start time for events that still need Saver to be opened.

During capture, Saver sends a heartbeat every minute. Schedule edits send a fresh copy of the upcoming windows, including when capture is idle. Check the PC’s **Pair a device** page for recorder status. Event times are stored in UTC and displayed in local time.

## iPhone booth setup

1. On macOS with Xcode, sign an Ad Hoc build for the registered booth iPhone and install it. The Runner target enables Background Modes for location updates.
2. In Saver, pair with the booth PC and allow Full Access to Photos, Local Network, notifications and location. Grant While Using the App first, then select Always. Precise Location can be off. Saver discards location readings.
3. In LumaBooth, enable saving to the camera roll and turn off saving the original video. Keep the iPhone on the booth Wi-Fi and a charger, with Low Power Mode off and Auto-Lock set to Never.
4. Open Saver before the event and check for **Background capture is ready**, then return to LumaBooth. If the phone restarts or Saver is swiped away, reopen it to catch up on missed videos and resume pending uploads.

Before an event, verify a full-length session on the booth iPhone with LumaBooth in front. Check upload latency, the last render during grace, recovery after force-quit, and uploads to the PC’s local IP on a hotspot without internet while mobile data is enabled. If the iPhone switches away from that hotspot during the test, turn off Wi-Fi Assist and mobile data and repeat the test. Test Guided Access if the booth uses it.
