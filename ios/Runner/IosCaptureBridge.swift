import CoreLocation
import Flutter
import UIKit
import UserNotifications

final class IosCaptureBridge: NSObject, CLLocationManagerDelegate {
  private let channel: FlutterMethodChannel
  private let location = CLLocationManager()
  private let notifications = UNUserNotificationCenter.current()
  private var backgroundSession: AnyObject?
  private var authorizationSession: AnyObject?
  private var liveLocationUpdates: Task<Void, Never>?
  private var running = false
  private let keepAliveKey = "fotoshare.keepAliveWanted"
  private let reminderPrefix = "fotoshare.event."

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    location.delegate = self
    location.allowsBackgroundLocationUpdates = true
    location.pausesLocationUpdatesAutomatically = false
    location.showsBackgroundLocationIndicator = true
    location.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    location.distanceFilter = kCLDistanceFilterNone
    NotificationCenter.default.addObserver(
      self, selector: #selector(powerChanged(_:)),
      name: .NSProcessInfoPowerStateDidChange, object: nil
    )
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "iosCaptureState":
      notifications.getNotificationSettings { settings in
        DispatchQueue.main.async {
          result([
            "location": self.locationStatus,
            "notifications": self.notificationStatus(settings.authorizationStatus),
            "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "running": self.running
          ])
        }
      }
    case "appVersion":
      let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
      let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
      result("\(version)+\(build)")
    case "startKeepAlive":
      result(startKeepAlive())
    case "stopKeepAlive":
      stopKeepAlive()
      result(nil)
    case "isKeepAliveRunning":
      result(running)
    case "requestIosLocation":
      switch location.authorizationStatus {
      case .notDetermined: location.requestWhenInUseAuthorization()
      case .authorizedWhenInUse: location.requestAlwaysAuthorization()
      default: break
      }
      result(nil)
    case "requestIosNotifications":
      notifications.requestAuthorization(options: [.alert, .sound]) { _, error in
        DispatchQueue.main.async {
          result(error.map {
            FlutterError(code: "notifications", message: $0.localizedDescription, details: nil)
          })
        }
      }
    case "openIosSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
      }
      result(nil)
    case "warnIosPhotosLost":
      warn("photos", "Give Fotoshare Saver Full Access to Photos to resume collecting booth videos.")
      result(nil)
    case "syncIosReminders":
      syncReminders(call.arguments as? [[String: Any]] ?? [], result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func restoreKeepAlive() {
    if UserDefaults.standard.bool(forKey: keepAliveKey), startKeepAlive(restoring: true) {
      print("Saver restored the capture location session")
    }
  }

  private func startKeepAlive(restoring: Bool = false) -> Bool {
    if running { return true }
    guard location.authorizationStatus == .authorizedAlways,
          restoring || UIApplication.shared.applicationState != .background else { return false }
    UserDefaults.standard.set(true, forKey: keepAliveKey)
    if #available(iOS 18.0, *) {
      authorizationSession = CLServiceSession(authorization: .always)
    }
    if #available(iOS 17.0, *) {
      backgroundSession = CLBackgroundActivitySession()
      // Core Location can relaunch the process with pending live updates.
      liveLocationUpdates = Task {
        do {
          for try await _ in CLLocationUpdate.liveUpdates() {
            if Task.isCancelled { break }
          }
        } catch {
          if !Task.isCancelled { print("Saver live location session ended: \(error)") }
        }
      }
    }
    running = true
    location.startUpdatingLocation()
    return true
  }

  private func stopKeepAlive() {
    UserDefaults.standard.removeObject(forKey: keepAliveKey)
    guard running else { return }
    running = false
    location.stopUpdatingLocation()
    liveLocationUpdates?.cancel()
    liveLocationUpdates = nil
    if #available(iOS 17.0, *) {
      (backgroundSession as? CLBackgroundActivitySession)?.invalidate()
    }
    backgroundSession = nil
    if #available(iOS 18.0, *) {
      (authorizationSession as? CLServiceSession)?.invalidate()
    }
    authorizationSession = nil
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if running && manager.authorizationStatus != .authorizedAlways {
      stopKeepAlive()
      warn("location", "Set Fotoshare Saver location access to Always to upload while LumaBooth is open.")
    }
    channel.invokeMethod("iosCaptureStateChanged", arguments: nil)
  }

  // The session supports capture; coordinates are discarded.
  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

  @objc private func powerChanged(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("iosCaptureStateChanged", arguments: nil)
    }
  }

  private var locationStatus: String {
    switch location.authorizationStatus {
    case .notDetermined: return "notDetermined"
    case .authorizedWhenInUse: return "whenInUse"
    case .authorizedAlways: return "always"
    default: return "denied"
    }
  }

  private func notificationStatus(_ status: UNAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "notDetermined"
    case .authorized, .provisional, .ephemeral: return "granted"
    default: return "denied"
    }
  }

  private func warn(_ id: String, _ body: String) {
    let content = UNMutableNotificationContent()
    content.title = "Fotoshare Saver needs attention"
    content.body = body
    content.sound = .default
    notifications.add(UNNotificationRequest(
      identifier: "fotoshare.warning.\(id)", content: content, trigger: nil
    ))
  }

  private func syncReminders(_ events: [[String: Any]], result: @escaping FlutterResult) {
    notifications.getPendingNotificationRequests { requests in
      DispatchQueue.main.async {
        self.replaceReminders(events, existing: requests, result: result)
      }
    }
  }

  private func replaceReminders(
    _ events: [[String: Any]], existing: [UNNotificationRequest], result: @escaping FlutterResult
  ) {
    let now = Date()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    var reminders: [(Date, String, String)] = []
    for event in events {
      guard let id = event["id"] as? String, let name = event["name"] as? String,
            let millis = event["startMillis"] as? NSNumber else { continue }
      let start = Date(timeIntervalSince1970: millis.doubleValue / 1000)
      guard start > now else { continue }
      let time = DateFormatter.localizedString(from: start, dateStyle: .none, timeStyle: .short)
      reminders.append((start, "\(reminderPrefix)\(id).start", "\(name) is starting. Open Fotoshare Saver."))
      let advance = start.addingTimeInterval(-15 * 60)
      if advance > now {
        reminders.append((advance, "\(reminderPrefix)\(id).advance", "\(name) starts at \(time). Open Fotoshare Saver."))
      }
    }
    let upcoming = reminders.sorted { $0.0 < $1.0 }.prefix(60)
    let desired = Set(upcoming.map { $0.1 })
    let current = existing.filter { $0.identifier.hasPrefix(reminderPrefix) }
    notifications.removePendingNotificationRequests(
      withIdentifiers: current.map(\.identifier).filter { !desired.contains($0) }
    )
    let changes = DispatchGroup()
    var schedulingError: Error?
    for (date, id, body) in upcoming {
      var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
      components.timeZone = calendar.timeZone
      if current.contains(where: {
        $0.identifier == id && $0.content.body == body &&
          ($0.trigger as? UNCalendarNotificationTrigger)?.dateComponents == components
      }) { continue }
      let content = UNMutableNotificationContent()
      content.title = "Fotoshare Saver"
      content.body = body
      content.sound = .default
      changes.enter()
      notifications.add(UNNotificationRequest(
        identifier: id, content: content,
        trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
      )) { error in
        DispatchQueue.main.async {
          if let error { schedulingError = error }
          changes.leave()
        }
      }
    }
    changes.notify(queue: .main) {
      result(schedulingError.map {
        FlutterError(code: "eventReminders", message: $0.localizedDescription, details: nil)
      })
    }
  }
}
