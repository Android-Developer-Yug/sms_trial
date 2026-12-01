import CoreTelephony
import Flutter
import MessageUI
import UIKit

/// VaniBlast Pro – native iOS messaging bridge.
///
/// Flutter ──FlutterMethodChannel("com.vaniblast.pro/messaging")──► this AppDelegate
///
/// Dart → Swift
///   getSimCards()  → [[String: Any]]   read-only list of active cellular lines
///   canSendText()  → Bool              MFMessageComposeViewController.canSendText()
///   sendSms({requestId, phone, message})
///                  → ["status": "sent" | "cancelled", "parts": 0, "encoding": "SYSTEM"]
///                    or FlutterError(code: SMS_UNAVAILABLE | BUSY | APP_NOT_ACTIVE |
///                                          NO_PRESENTER | SEND_FAILED | INVALID_ARGS)
///
/// iOS PLATFORM RULES (by design, not limitations of this code):
///  • Third-party apps cannot send SMS silently. Every message goes through the system
///    composer and the user taps Send. The bridge therefore works as a QUEUE: Dart awaits
///    each sendSms() future, which completes only after the composer is dismissed.
///  • There is no public API to pick SIM/line. The composer uses the line the user last used
///    for that contact, or the default line from Settings › Messages. Private SPI such as
///    CTXPCServiceSubscriptionContext gets apps rejected (App Store Review Guideline 2.5.1),
///    so it is intentionally not used. CTCellularPlanProvisioning is only for carrier eSIM
///    provisioning (needs a carrier entitlement) and cannot select a sending line.
///  • Encoding (GSM-7 vs UCS-2), segmentation and iMessage-vs-SMS routing are done by
///    Messages.app. Unicode text (Hindi, Tamil, Telugu, emoji) is passed as a Swift String
///    (UTF-16 internally) and is never re-encoded here.
///  • For true unattended bulk sending on iOS, use the HTTP gateway mode in the Flutter app.
@main
@objc class AppDelegate: FlutterAppDelegate, MFMessageComposeViewControllerDelegate {

  private let channelName = "com.vaniblast.pro/messaging"
  private var channel: FlutterMethodChannel?
  private let networkInfo = CTTelephonyNetworkInfo()

  /// Only one composer can be on screen at a time; the pending Flutter result is kept here.
  private var pendingResult: FlutterResult?
  private var pendingRequestId: String?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    // Using the plugin registrar's messenger (instead of window.rootViewController) keeps
    // this working after a future migration to UIScene-based lifecycle.
    if let registrar = self.registrar(forPlugin: "VaniBlastMessaging") {
      let methodChannel = FlutterMethodChannel(
        name: channelName, binaryMessenger: registrar.messenger())
      methodChannel.setMethodCallHandler { [weak self] call, result in
        self?.handle(call, result: result)
      }
      channel = methodChannel
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // MARK: - Method dispatch

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getSimCards":
      result(simCards())
    case "canSendText":
      result(MFMessageComposeViewController.canSendText())
    case "sendSms":
      sendSms(arguments: call.arguments as? [String: Any], result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Cellular lines (informational only)

  /// Returns one entry per active cellular service (physical SIM or eSIM).
  /// `selectable` is false: Dart uses it to show "iOS chooses the line" in the SIM dropdown.
  /// Carrier names are no longer exposed by iOS 16.4+ (CTCarrier returns "--"), so we only
  /// report the number of lines and their radio technology.
  private func simCards() -> [[String: Any]] {
    let radio = networkInfo.serviceCurrentRadioAccessTechnology ?? [:]
    let keys = radio.keys.sorted()
    return keys.enumerated().map { index, key in
      [
        "slotIndex": index,
        "subscriptionId": -1,
        "displayName": "Line \(index + 1)",
        "carrierName": radio[key].map(Self.prettyRadio) ?? "",
        "countryIso": "",
        "isEmbedded": false,
        "isDefaultSms": index == 0,
        "selectable": false,
      ]
    }
  }

  private static func prettyRadio(_ tech: String) -> String {
    switch tech {
    case CTRadioAccessTechnologyLTE: return "4G LTE"
    case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA,
      CTRadioAccessTechnologyHSUPA:
      return "3G"
    case CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyGPRS: return "2G"
    default:
      if #available(iOS 14.1, *) {
        if tech == CTRadioAccessTechnologyNR || tech == CTRadioAccessTechnologyNRNSA {
          return "5G"
        }
      }
      return "Cellular"
    }
  }

  // MARK: - SMS composer queue

  private func sendSms(arguments: [String: Any]?, result: @escaping FlutterResult) {
    guard
      let args = arguments,
      let requestId = args["requestId"] as? String,
      let phone = (args["phone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let message = args["message"] as? String,
      !phone.isEmpty, !message.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "requestId, phone and message are required", details: nil))
      return
    }

    guard MFMessageComposeViewController.canSendText() else {
      result(FlutterError(
        code: "SMS_UNAVAILABLE",
        message: "This device cannot send text messages (no SIM / iMessage disabled / iPad)",
        details: nil))
      return
    }

    guard pendingResult == nil else {
      result(FlutterError(code: "BUSY", message: "A composer is already on screen", details: pendingRequestId))
      return
    }

    // UIKit cannot present a view controller while the app is in the background.
    guard UIApplication.shared.applicationState == .active else {
      result(FlutterError(code: "APP_NOT_ACTIVE", message: "Bring VaniBlast Pro to the foreground to continue", details: nil))
      return
    }

    guard let presenter = topViewController() else {
      result(FlutterError(code: "NO_PRESENTER", message: "No visible view controller to present composer", details: nil))
      return
    }

    let composer = MFMessageComposeViewController()
    composer.messageComposeDelegate = self
    composer.recipients = [phone]
    composer.body = message  // Swift String → full Unicode, no transcoding.

    pendingResult = result
    pendingRequestId = requestId
    presenter.present(composer, animated: true)
  }

  func messageComposeViewController(
    _ controller: MFMessageComposeViewController,
    didFinishWith result: MessageComposeResult
  ) {
    // Complete the Flutter future only AFTER the dismissal animation finishes, otherwise
    // Dart could try to present the next composer while this one is still on screen.
    controller.dismiss(animated: true) { [weak self] in
      guard let self = self, let flutterResult = self.pendingResult else { return }
      self.pendingResult = nil
      self.pendingRequestId = nil

      switch result {
      case .sent:
        // "sent" here means handed to Messages.app (SMS or iMessage). iOS gives no
        // per-message delivery report to third-party apps.
        flutterResult(["status": "sent", "parts": 0, "encoding": "SYSTEM"])
      case .cancelled:
        flutterResult(["status": "cancelled", "parts": 0, "encoding": "SYSTEM"])
      case .failed:
        flutterResult(FlutterError(code: "SEND_FAILED", message: "Messages reported a failure", details: nil))
      @unknown default:
        flutterResult(FlutterError(code: "SEND_FAILED", message: "Unknown composer result", details: nil))
      }
    }
  }

  /// Finds the top-most presented view controller of the key window (scene-aware).
  private func topViewController() -> UIViewController? {
    let keyWindow = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow } ?? window

    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}
