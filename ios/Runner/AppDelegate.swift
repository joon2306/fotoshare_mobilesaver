import Flutter
import UIKit
import Foundation
import Darwin

@main
@objc class AppDelegate: FlutterAppDelegate, NetServiceBrowserDelegate, NetServiceDelegate {
  let saverEngine = FlutterEngine(name: "fotoshare-saver")
  private var browser: NetServiceBrowser?
  private var discoveryResult: FlutterResult?
  private var expectedServerId: String?
  private var resolvingServices: [NetService] = []
  private var capture: IosCaptureBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // There may be no connected scene when Core Location relaunches Saver.
    saverEngine.run()
    let channel = FlutterMethodChannel(
      name: "com.fotoshare.saver/platform",
      binaryMessenger: saverEngine.binaryMessenger
    )
    let capture = IosCaptureBridge(channel: channel)
    self.capture = capture
    channel.setMethodCallHandler { [weak self, weak capture] call, result in
      if call.method == "discoverServer", let self {
        guard let arguments = call.arguments as? [String: Any],
              let serverId = arguments["serverId"] as? String, !serverId.isEmpty else {
          result(nil)
          return
        }
        self.discoverServer(serverId: serverId, result: result)
      } else if let capture {
        capture.handle(call, result: result)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    capture.restoreKeepAlive()
    GeneratedPluginRegistrant.register(with: saverEngine)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func discoverServer(serverId: String, result: @escaping FlutterResult) {
    guard discoveryResult == nil else {
      result(nil)
      return
    }
    expectedServerId = serverId
    discoveryResult = result
    let netBrowser = NetServiceBrowser()
    netBrowser.delegate = self
    browser = netBrowser
    netBrowser.searchForServices(ofType: "_fotoshare._tcp.", inDomain: "local.")
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak netBrowser] in
      guard let self, let netBrowser, self.browser === netBrowser else { return }
      self.finishDiscovery(nil)
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard self.browser === browser else { return }
    resolvingServices.append(service)
    service.delegate = self
    service.resolve(withTimeout: 4)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard resolvingServices.contains(where: { $0 === sender }),
          let txt = sender.txtRecordData(),
          let id = NetService.dictionary(fromTXTRecord: txt)["id"],
          let expectedServerId, String(data: id, encoding: .utf8) == expectedServerId,
          let addresses = sender.addresses else { return }
    for address in addresses {
      let ip = address.withUnsafeBytes { raw -> String? in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(base, socklen_t(address.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        return status == 0 ? String(cString: host) : nil
      }
      if let ip, !ip.contains(":"), sender.port > 0 {
        finishDiscovery("http://\(ip):\(sender.port)")
        return
      }
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String : NSNumber]) {
    if self.browser === browser { finishDiscovery(nil) }
  }

  private func finishDiscovery(_ address: String?) {
    let result = discoveryResult
    discoveryResult = nil
    expectedServerId = nil
    let activeBrowser = browser
    browser = nil
    activeBrowser?.stop()
    for service in resolvingServices { service.stop() }
    resolvingServices.removeAll()
    result?(address)
  }
}
