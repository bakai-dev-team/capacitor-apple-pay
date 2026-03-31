import Capacitor
import Foundation
import PassKit

// swiftlint:disable type_body_length
@objc(CapacitorApplePayPlugin)
public class CapacitorApplePayPlugin: CAPPlugin, CAPBridgedPlugin {
    private enum AddCardCallDisposition: String {
        case idle
        case pending
        case resolved
        case rejected
    }

    public let identifier = "CapacitorApplePayPlugin"
    public let jsName = "CapacitorApplePay"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "canAddCard", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "canMakePayments", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "isCardInWallet", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "startAddCard", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "completeAddCard", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "presentPaymentSheet", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "completePayment", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "onTokenStatusChanged", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "onCardRemoved", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "onDeviceChanged", returnType: CAPPluginReturnPromise)
    ]

    private let passLibrary = PKPassLibrary()

    private var pendingAddCardCall: CAPPluginCall?
    private var pendingAddCardCompletion: ((PKAddPaymentPassRequest) -> Void)?
    private var pendingAddCardCardId: String?
    private var pendingAddCardSuffix: String?
    private var lastAddCardInitDebugMessage: String?
    private var addCardController: PKAddPaymentPassViewController?
    private weak var addCardPresentingViewController: UIViewController?
    private var strongSelfDuringAddCardFlow: CapacitorApplePayPlugin?
    private var addCardCallDisposition: AddCardCallDisposition = .idle

    private var pendingPaymentCall: CAPPluginCall?
    private var pendingPaymentCompletion: ((PKPaymentAuthorizationResult) -> Void)?
    private var paymentController: PKPaymentAuthorizationController?

    private var isObservingPassLibrary = false
    private var passSnapshot: [String: PaymentPassSnapshot] = [:]

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func log(_ message: String, details: [String: Any] = [:]) {
        if details.isEmpty {
            NSLog("%@", "[ApplePay][iOS] \(message)")
            return
        }

        NSLog("%@", "[ApplePay][iOS] \(message) \(details)")
    }

    private func savePendingAddCardCall(_ call: CAPPluginCall) {
        bridge?.saveCall(call)
        log("saved startAddCard call", details: [
            "callbackId": call.callbackId ?? "nil"
        ])
    }

    private func releasePendingAddCardCall() {
        guard let call = pendingAddCardCall else {
            return
        }

        bridge?.releaseCall(call)
        log("released startAddCard call", details: [
            "callbackId": call.callbackId ?? "nil"
        ])
    }

    private func addCardErrorDiagnostics(_ error: Error) -> [String: Any] {
        let nsError = error as NSError
        var details: [String: Any] = [
            "errorDomain": nsError.domain,
            "errorCode": nsError.code,
            "message": nsError.localizedDescription
        ]

        let userInfoKeys = nsError.userInfo.keys.map { String(describing: $0) }.sorted()
        if !userInfoKeys.isEmpty {
            details["errorUserInfoKeys"] = userInfoKeys
        }

        if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details["underlyingErrorDomain"] = underlyingError.domain
            details["underlyingErrorCode"] = underlyingError.code
            details["underlyingErrorMessage"] = underlyingError.localizedDescription
        }

        if let httpStatus = nsError.userInfo["PKErrorHTTPResponseStatusCodeKey"] as? NSNumber {
            details["httpStatus"] = httpStatus.intValue
        }

        return details
    }

    private func addCardErrorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.localizedDescription) [domain=\(nsError.domain) code=\(nsError.code)]"
    }

    private func rejectPendingAddCardCall(_ message: String, error: Error? = nil) {
        guard let call = pendingAddCardCall else {
            log("startAddCard rejection skipped: no pending call", details: [
                "message": message,
                "callState": addCardCallDisposition.rawValue
            ])
            return
        }

        guard addCardCallDisposition == .pending else {
            log("startAddCard rejection skipped: call already completed", details: [
                "message": message,
                "callState": addCardCallDisposition.rawValue
            ])
            return
        }

        log("rejecting startAddCard", details: [
            "message": message
        ])
        addCardCallDisposition = .rejected

        if let error {
            let code = "\((error as NSError).domain)#\((error as NSError).code)"
            call.reject(message, code, error)
            return
        }

        call.reject(message)
    }

    private func resolvePendingAddCardCall(_ payload: JSObject) {
        guard let call = pendingAddCardCall else {
            log("startAddCard resolve skipped: no pending call", details: [
                "callState": addCardCallDisposition.rawValue
            ])
            return
        }

        guard addCardCallDisposition == .pending else {
            log("startAddCard resolve skipped: call already completed", details: [
                "callState": addCardCallDisposition.rawValue
            ])
            return
        }

        addCardCallDisposition = .resolved
        call.resolve(payload)
    }

    private func topMostViewController(from root: UIViewController?) -> UIViewController? {
        var current = root

        while let candidate = current {
            if let navigationController = candidate as? UINavigationController {
                current = navigationController.visibleViewController ?? navigationController.topViewController ?? navigationController
                continue
            }

            if let tabBarController = candidate as? UITabBarController {
                current = tabBarController.selectedViewController ?? tabBarController
                continue
            }

            if let presented = candidate.presentedViewController, !presented.isBeingDismissed {
                current = presented
                continue
            }

            return candidate
        }

        return nil
    }

    private func viewControllerName(_ viewController: UIViewController?) -> String {
        guard let viewController else {
            return "nil"
        }

        return String(describing: type(of: viewController))
    }

    override public func load() {
        super.load()
        log("plugin loaded")
        startPassLibraryObserversIfNeeded()
    }

    @objc func canAddCard(_ call: CAPPluginCall) {
        let entitlementChecks = entitlementChecks()
        let canAddPaymentPass = PKAddPaymentPassViewController.canAddPaymentPass()

        var reasons: [String] = []
        if !entitlementChecks.paymentPassProvisioning {
            reasons.append("Missing com.apple.developer.payment-pass-provisioning entitlement.")
        }
        if !canAddPaymentPass {
            reasons.append("Device does not support adding payment passes or Wallet is unavailable.")
        }

        let canAddCard = entitlementChecks.paymentPassProvisioning && canAddPaymentPass
        log("canAddCard evaluated", details: [
            "canAddCard": canAddCard,
            "canAddPaymentPass": canAddPaymentPass,
            "inAppPayments": entitlementChecks.inAppPayments,
            "paymentPassProvisioning": entitlementChecks.paymentPassProvisioning,
            "reasonCount": reasons.count
        ])
        call.resolve([
            "canAddCard": canAddCard,
            "canAddPaymentPass": canAddPaymentPass,
            "entitlementChecks": [
                "inAppPayments": entitlementChecks.inAppPayments,
                "paymentPassProvisioning": entitlementChecks.paymentPassProvisioning
            ],
            "reasons": reasons
        ])
    }

    @objc func canMakePayments(_ call: CAPPluginCall) {
        let options = call.options ?? [:]
        let supportedNetworksRaw = options["supportedNetworks"] as? [String] ?? []
        let supportedNetworks = supportedNetworksRaw.compactMap { Self.paymentNetwork(from: $0) }

        let canMakePayments: Bool
        if supportedNetworks.isEmpty {
            canMakePayments = PKPaymentAuthorizationController.canMakePayments()
        } else {
            canMakePayments = PKPaymentAuthorizationController.canMakePayments(usingNetworks: supportedNetworks)
        }

        log("canMakePayments evaluated", details: [
            "requestedNetworkCount": supportedNetworksRaw.count,
            "resolvedNetworkCount": supportedNetworks.count,
            "canMakePayments": canMakePayments
        ])
        call.resolve(["canMakePayments": canMakePayments])
    }

    @objc func isCardInWallet(_ call: CAPPluginCall) {
        let cardId = call.getString("cardId")
        let cardSuffix = call.getString("cardSuffix")
        log("isCardInWallet request", details: [
            "cardId": cardId ?? "nil",
            "cardSuffix": cardSuffix ?? "nil"
        ])

        let matches = paymentPasses().filter { pass in
            guard cardId != nil || cardSuffix != nil else { return true }

            let matchesCardId = cardId == nil
                || pass.primaryAccountIdentifier == cardId
                || pass.deviceAccountIdentifier == cardId
            let matchesSuffix = cardSuffix == nil || pass.primaryAccountNumberSuffix == cardSuffix

            return matchesCardId && matchesSuffix
        }

        let serializedMatches = matches.map { paymentPassDictionary(from: snapshot(for: $0)) }
        log("isCardInWallet resolved", details: [
            "matchCount": matches.count
        ])

        call.resolve([
            "isCardInWallet": !matches.isEmpty,
            "matches": serializedMatches
        ])
    }

    @objc func startAddCard(_ call: CAPPluginCall) {
        log("startAddCard called", details: [
            "cardId": call.getString("cardId") ?? "nil",
            "primaryAccountSuffix": call.getString("primaryAccountSuffix") ?? "nil",
            "paymentNetwork": call.getString("paymentNetwork") ?? "nil",
            "hasCardholderName": !(call.getString("cardholderName")?.isEmpty ?? true),
            "hasLocalizedDescription": !(call.getString("localizedDescription")?.isEmpty ?? true)
        ])

        guard pendingAddCardCall == nil && pendingAddCardCompletion == nil else {
            log("startAddCard rejected: provisioning already in progress")
            call.reject("Card provisioning is already in progress.")
            return
        }

        guard PKAddPaymentPassViewController.canAddPaymentPass() else {
            log("startAddCard rejected: device cannot add payment pass")
            call.reject("This device cannot add cards to Apple Wallet.")
            return
        }

        guard let cardId = call.getString("cardId"), !cardId.isEmpty else {
            log("startAddCard rejected: missing cardId")
            call.reject("cardId is required.")
            return
        }

        let suffix = call.getString("primaryAccountSuffix")?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let suffix, suffix.count >= 4 else {
            log("startAddCard rejected: invalid primaryAccountSuffix", details: [
                "suffix": suffix ?? "nil"
            ])
            call.reject("primaryAccountSuffix is required and must contain at least 4 characters.")
            return
        }

        pendingAddCardCall = call
        pendingAddCardCardId = cardId
        pendingAddCardSuffix = suffix
        addCardCallDisposition = .pending
        strongSelfDuringAddCardFlow = self
        savePendingAddCardCall(call)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            guard let addCardController = self.makeAddCardController(from: call, cardId: cardId) else {
                let debugMessage = self.lastAddCardInitDebugMessage ?? "unknown"
                self.log("startAddCard failed to create PKAddPaymentPassViewController", details: [
                    "cardId": cardId,
                    "suffix": suffix,
                    "details": debugMessage
                ])
                self.rejectPendingAddCardCall(
                    "Unable to initialize PKAddPaymentPassViewController. primaryAccountSuffix=\(suffix). details=\(debugMessage)"
                )
                self.resetAddCardState(reason: "controller-init-failed")
                return
            }

            self.addCardController = addCardController
            self.log("controller created", details: [
                "cardId": cardId,
                "controllerType": String(describing: type(of: addCardController))
            ])

            guard let rootViewController = self.bridge?.viewController else {
                self.log("startAddCard failed: missing root view controller", details: [
                    "cardId": cardId
                ])
                self.rejectPendingAddCardCall("Unable to access root view controller.")
                self.resetAddCardState(reason: "missing-root-view-controller")
                return
            }

            guard let topViewController = self.topMostViewController(from: rootViewController) else {
                self.log("startAddCard failed: unable to resolve top-most view controller", details: [
                    "cardId": cardId,
                    "rootViewController": self.viewControllerName(rootViewController)
                ])
                self.rejectPendingAddCardCall("Unable to resolve top-most view controller for Apple Wallet provisioning.")
                self.resetAddCardState(reason: "missing-top-view-controller")
                return
            }

            self.addCardPresentingViewController = topViewController
            self.log("top view controller selected", details: [
                "cardId": cardId,
                "rootViewController": self.viewControllerName(rootViewController),
                "topViewController": self.viewControllerName(topViewController)
            ])
            self.log("presenting PKAddPaymentPassViewController", details: [
                "cardId": cardId,
                "suffix": suffix,
                "presenter": self.viewControllerName(topViewController)
            ])
            topViewController.present(addCardController, animated: true) { [weak self] in
                guard let self else { return }
                self.log("present completion fired", details: [
                    "cardId": cardId,
                    "presenter": self.viewControllerName(self.addCardPresentingViewController),
                    "controllerRetained": self.addCardController != nil,
                    "callState": self.addCardCallDisposition.rawValue
                ])
            }
        }
    }

    @objc func completeAddCard(_ call: CAPPluginCall) {
        log("completeAddCard called", details: [
            "hasPendingCompletion": pendingAddCardCompletion != nil,
            "activationDataLength": call.getString("activationData")?.count ?? 0,
            "encryptedPassDataLength": call.getString("encryptedPassData")?.count ?? 0,
            "ephemeralPublicKeyLength": call.getString("ephemeralPublicKey")?.count ?? 0
        ])

        guard let completion = pendingAddCardCompletion else {
            log("completeAddCard rejected: no pending completion handler")
            call.reject("No pending add-card request found. Call startAddCard first.")
            return
        }

        guard
            let activationDataBase64 = call.getString("activationData"),
            let encryptedPassDataBase64 = call.getString("encryptedPassData"),
            let ephemeralPublicKeyBase64 = call.getString("ephemeralPublicKey")
        else {
            log("completeAddCard rejected: missing required base64 fields")
            call.reject("activationData, encryptedPassData and ephemeralPublicKey are required.")
            return
        }

        guard
            let activationData = Data(base64Encoded: activationDataBase64, options: .ignoreUnknownCharacters),
            let encryptedPassData = Data(base64Encoded: encryptedPassDataBase64, options: .ignoreUnknownCharacters),
            let ephemeralPublicKey = Data(base64Encoded: ephemeralPublicKeyBase64, options: .ignoreUnknownCharacters)
        else {
            log("completeAddCard rejected: invalid base64 payload")
            call.reject("Add card payload must be base64-encoded.")
            return
        }

        let request = PKAddPaymentPassRequest()
        request.activationData = activationData
        request.encryptedPassData = encryptedPassData
        request.ephemeralPublicKey = ephemeralPublicKey

        log("completeAddCard forwarding request to PassKit", details: [
            "activationDataBytes": activationData.count,
            "encryptedPassDataBytes": encryptedPassData.count,
            "ephemeralPublicKeyBytes": ephemeralPublicKey.count
        ])
        completion(request)
        pendingAddCardCompletion = nil

        call.resolve(["submitted": true])
    }

    @objc func presentPaymentSheet(_ call: CAPPluginCall) {
        guard pendingPaymentCall == nil && pendingPaymentCompletion == nil else {
            call.reject("Payment authorization is already in progress.")
            return
        }

        guard PKPaymentAuthorizationController.canMakePayments() else {
            call.reject("Apple Pay payments are not available on this device.")
            return
        }

        guard let paymentRequest = makePaymentRequest(from: call) else {
            return
        }

        let controller = PKPaymentAuthorizationController(paymentRequest: paymentRequest)
        controller.delegate = self

        pendingPaymentCall = call
        paymentController = controller

        controller.present { [weak self] presented in
            guard let self else { return }
            guard presented else {
                self.pendingPaymentCall?.reject("Unable to present Apple Pay payment sheet.")
                self.resetPaymentState()
                return
            }
        }
    }

    @objc func completePayment(_ call: CAPPluginCall) {
        guard let completion = pendingPaymentCompletion else {
            call.reject("No pending payment authorization found. Call presentPaymentSheet first.")
            return
        }

        let status = Self.paymentAuthorizationStatus(from: call.getString("status") ?? "failure")
        let errorMessages = call.getArray("errors", String.self) ?? []
        let errors: [Error] = errorMessages.map { message in
            NSError(
                domain: "CapacitorApplePay",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        completion(PKPaymentAuthorizationResult(status: status, errors: errors.isEmpty ? nil : errors))
        pendingPaymentCompletion = nil

        call.resolve(["completed": true])
    }

    @objc func onTokenStatusChanged(_ call: CAPPluginCall) {
        startPassLibraryObserversIfNeeded()
        log("onTokenStatusChanged observer enabled")
        call.resolve(["listening": true])
    }

    @objc func onCardRemoved(_ call: CAPPluginCall) {
        startPassLibraryObserversIfNeeded()
        log("onCardRemoved observer enabled")
        call.resolve(["listening": true])
    }

    @objc func onDeviceChanged(_ call: CAPPluginCall) {
        startPassLibraryObserversIfNeeded()
        log("onDeviceChanged observer enabled")
        call.resolve(["listening": true])
    }

    @objc private func handlePassLibraryDidChange() {
        log("received PKPassLibraryDidChange notification")
        processPassSnapshotChanges()
    }

    @objc private func handleRemotePassesDidChange() {
        log("received PKPassLibraryRemotePaymentPassesDidChange notification")
        processPassSnapshotChanges(forceDeviceEvent: true)
    }

    private func processPassSnapshotChanges(forceDeviceEvent: Bool = false) {
        let previousSnapshot = passSnapshot
        let currentSnapshot = snapshotBySerialNumber()
        log("processing pass snapshot changes", details: [
            "previousCount": previousSnapshot.count,
            "currentCount": currentSnapshot.count,
            "forceDeviceEvent": forceDeviceEvent
        ])

        for (serialNumber, removedPass) in previousSnapshot where currentSnapshot[serialNumber] == nil {
            log("pass removed", details: [
                "serialNumber": serialNumber,
                "cardSuffix": removedPass.primaryAccountNumberSuffix ?? "nil"
            ])
            notifyListeners("cardRemoved", data: paymentPassDictionary(from: removedPass))

            var event = paymentPassDictionary(from: removedPass)
            event["status"] = "removed"
            notifyListeners("tokenStatusChanged", data: event)
        }

        for (serialNumber, currentPass) in currentSnapshot {
            guard let previousPass = previousSnapshot[serialNumber] else {
                log("pass added", details: [
                    "serialNumber": serialNumber,
                    "cardSuffix": currentPass.primaryAccountNumberSuffix ?? "nil",
                    "isRemote": currentPass.isRemote
                ])
                var event = paymentPassDictionary(from: currentPass)
                event["status"] = "added"
                notifyListeners("tokenStatusChanged", data: event)
                continue
            }

            if previousPass.activationState != currentPass.activationState {
                log("pass activation state changed", details: [
                    "serialNumber": serialNumber,
                    "previousState": previousPass.activationState,
                    "currentState": currentPass.activationState
                ])
                var event = paymentPassDictionary(from: currentPass)
                event["status"] = "activationChanged"
                notifyListeners("tokenStatusChanged", data: event)
            }
        }

        let previousRemoteCount = previousSnapshot.values.filter { $0.isRemote }.count
        let currentRemoteCount = currentSnapshot.values.filter { $0.isRemote }.count

        if forceDeviceEvent || previousRemoteCount != currentRemoteCount {
            log("device changed event emitted", details: [
                "previousRemoteCount": previousRemoteCount,
                "currentRemoteCount": currentRemoteCount
            ])
            notifyListeners("deviceChanged", data: ["remotePassCount": currentRemoteCount])
        }

        passSnapshot = currentSnapshot
    }

    private func startPassLibraryObserversIfNeeded() {
        guard !isObservingPassLibrary else { return }

        passSnapshot = snapshotBySerialNumber()
        isObservingPassLibrary = true
        log("starting pass library observers", details: [
            "initialPassCount": passSnapshot.count
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePassLibraryDidChange),
            name: Notification.Name(
                PKPassLibraryNotificationName.PKPassLibraryDidChange.rawValue
            ),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRemotePassesDidChange),
            name: Notification.Name(
                PKPassLibraryNotificationName.PKPassLibraryRemotePaymentPassesDidChange.rawValue
            ),
            object: nil
        )
    }

    private func makeAddCardController(from call: CAPPluginCall, cardId: String) -> PKAddPaymentPassViewController? {
        let suffix = call.getString("primaryAccountSuffix")?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolvedSuffix = suffix, !resolvedSuffix.isEmpty else {
            lastAddCardInitDebugMessage = "primaryAccountSuffix is missing."
            log("makeAddCardController failed: missing suffix", details: [
                "cardId": cardId
            ])
            return nil
        }

        let providedCardholderName = call.getString("cardholderName")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCardholderName = (providedCardholderName?.isEmpty == false ? providedCardholderName : nil) ?? "Cardholder"
        let resolvedCardholderName = rawCardholderName.canBeConverted(to: .ascii) ? rawCardholderName : "Cardholder"
        let usedAsciiFallbackCardholderName = resolvedCardholderName != rawCardholderName

        let localizedDescription = call.getString("localizedDescription")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLocalizedDescription = (localizedDescription?.isEmpty == false ? localizedDescription : nil) ?? "Card ending \(resolvedSuffix)"

        let paymentNetworkRaw = call.getString("paymentNetwork")
        let parsedPaymentNetwork = paymentNetworkRaw.flatMap { Self.paymentNetwork(from: $0) }

        func buildController(cardholderName: String, paymentNetwork: PKPaymentNetwork?) -> PKAddPaymentPassViewController? {
            guard let configuration = PKAddPaymentPassRequestConfiguration(encryptionScheme: .ECC_V2) else {
                self.log("makeAddCardController failed: unable to create request configuration", details: [
                    "cardId": cardId
                ])
                return nil
            }

            if let primaryAccountIdentifier = call.getString("primaryAccountIdentifier"),
               !primaryAccountIdentifier.isEmpty {
                configuration.primaryAccountIdentifier = primaryAccountIdentifier
            }

            configuration.cardholderName = cardholderName
            configuration.primaryAccountSuffix = resolvedSuffix
            configuration.localizedDescription = resolvedLocalizedDescription

            if let paymentNetwork {
                configuration.paymentNetwork = paymentNetwork
            }

            self.log("trying PKAddPaymentPassViewController init", details: [
                "cardId": cardId,
                "suffix": resolvedSuffix,
                "cardholderNameLength": cardholderName.count,
                "paymentNetwork": paymentNetwork?.rawValue ?? "nil"
            ])
            return PKAddPaymentPassViewController(requestConfiguration: configuration, delegate: self)
        }

        // Prefer the most conservative config first. PassKit can reject early with invalidDataError
        // for values that are technically optional but issuer/device specific in practice.
        if let controller = buildController(cardholderName: resolvedCardholderName, paymentNetwork: nil) {
            lastAddCardInitDebugMessage = nil
            log("makeAddCardController succeeded", details: [
                "cardId": cardId,
                "suffix": resolvedSuffix,
                "usedPaymentNetwork": "nil",
                "usedFallbackCardholderName": usedAsciiFallbackCardholderName,
                "usedMinimalConfiguration": true
            ])
            return controller
        }

        if let controller = buildController(cardholderName: rawCardholderName, paymentNetwork: nil) {
            lastAddCardInitDebugMessage = "ASCII-safe fallback cardholderName was not required."
            log("makeAddCardController succeeded with raw cardholderName and no paymentNetwork", details: [
                "cardId": cardId,
                "cardholderNameLength": rawCardholderName.count
            ])
            return controller
        }

        if let controller = buildController(cardholderName: resolvedCardholderName, paymentNetwork: parsedPaymentNetwork) {
            if let paymentNetworkRaw, parsedPaymentNetwork == nil {
                lastAddCardInitDebugMessage = "paymentNetwork '\(paymentNetworkRaw)' is not recognized and was ignored."
            } else {
                lastAddCardInitDebugMessage = "Succeeded only when paymentNetwork was restored."
            }
            log("makeAddCardController succeeded with paymentNetwork", details: [
                "cardId": cardId,
                "suffix": resolvedSuffix,
                "usedPaymentNetwork": parsedPaymentNetwork?.rawValue ?? "nil",
                "usedFallbackCardholderName": usedAsciiFallbackCardholderName,
                "usedMinimalConfiguration": false
            ])
            return controller
        }

        if parsedPaymentNetwork != nil,
           let controllerWithRawNameAndNetwork = buildController(cardholderName: rawCardholderName, paymentNetwork: parsedPaymentNetwork) {
            lastAddCardInitDebugMessage = "Succeeded only with raw cardholderName and paymentNetwork."
            log("makeAddCardController succeeded with raw cardholderName and paymentNetwork", details: [
                "cardId": cardId,
                "requestedPaymentNetwork": paymentNetworkRaw ?? "nil",
                "cardholderNameLength": rawCardholderName.count
            ])
            return controllerWithRawNameAndNetwork
        }

        if rawCardholderName != "Cardholder" {
            if let controllerWithFallbackName = buildController(cardholderName: "Cardholder", paymentNetwork: nil) {
                lastAddCardInitDebugMessage = "Failed with provided cardholderName, succeeded with fallback cardholderName and no paymentNetwork."
                log("makeAddCardController succeeded with fallback cardholderName and no paymentNetwork", details: [
                    "cardId": cardId
                ])
                return controllerWithFallbackName
            }

            if let controllerWithFallbackNameAndNetwork = buildController(cardholderName: "Cardholder", paymentNetwork: parsedPaymentNetwork) {
                lastAddCardInitDebugMessage = "Failed with provided cardholderName, succeeded with fallback cardholderName."
                log("makeAddCardController succeeded with fallback cardholderName", details: [
                    "cardId": cardId,
                    "requestedPaymentNetwork": paymentNetworkRaw ?? "nil"
                ])
                return controllerWithFallbackNameAndNetwork
            }
        }

        lastAddCardInitDebugMessage = "Controller init failed for all tested configurations. paymentNetwork=\(paymentNetworkRaw ?? "nil"), suffix=\(resolvedSuffix), cardholderNameLength=\(resolvedCardholderName.count)"
        log("makeAddCardController failed for all configurations", details: [
            "cardId": cardId,
            "suffix": resolvedSuffix,
            "paymentNetwork": paymentNetworkRaw ?? "nil",
            "cardholderNameLength": resolvedCardholderName.count
        ])
        return nil
    }

    private func makePaymentRequest(from call: CAPPluginCall) -> PKPaymentRequest? {
        let options = call.options ?? [:]

        guard let merchantIdentifier = call.getString("merchantIdentifier"), !merchantIdentifier.isEmpty else {
            call.reject("merchantIdentifier is required.")
            return nil
        }

        guard let countryCode = call.getString("countryCode"), !countryCode.isEmpty else {
            call.reject("countryCode is required.")
            return nil
        }

        guard let currencyCode = call.getString("currencyCode"), !currencyCode.isEmpty else {
            call.reject("currencyCode is required.")
            return nil
        }

        guard let summaryItemsRaw = options["paymentSummaryItems"] as? [JSObject], !summaryItemsRaw.isEmpty else {
            call.reject("paymentSummaryItems must contain at least one item.")
            return nil
        }

        var summaryItems: [PKPaymentSummaryItem] = []
        for item in summaryItemsRaw {
            guard let label = item["label"] as? String, !label.isEmpty else {
                call.reject("Each paymentSummaryItem must include a non-empty label.")
                return nil
            }

            guard let amountString = item["amount"] as? String else {
                call.reject("Each paymentSummaryItem must include amount as string.")
                return nil
            }

            let amount = NSDecimalNumber(string: amountString)
            if amount == NSDecimalNumber.notANumber {
                call.reject("Invalid paymentSummaryItem amount: \(amountString)")
                return nil
            }

            let typeRaw = (item["type"] as? String)?.lowercased()
            let type: PKPaymentSummaryItemType = typeRaw == "pending" ? .pending : .final
            summaryItems.append(PKPaymentSummaryItem(label: label, amount: amount, type: type))
        }

        let paymentRequest = PKPaymentRequest()
        paymentRequest.merchantIdentifier = merchantIdentifier
        paymentRequest.countryCode = countryCode
        paymentRequest.currencyCode = currencyCode
        paymentRequest.paymentSummaryItems = summaryItems

        let supportedNetworksRaw = (options["supportedNetworks"] as? [String]) ?? []
        let supportedNetworks = supportedNetworksRaw.compactMap { Self.paymentNetwork(from: $0) }
        paymentRequest.supportedNetworks = supportedNetworks.isEmpty
            ? [.visa, .masterCard, .amex]
            : supportedNetworks

        let merchantCapabilitiesRaw = (options["merchantCapabilities"] as? [String]) ?? []
        let merchantCapabilities = merchantCapabilitiesRaw.compactMap { Self.merchantCapability(from: $0) }
        paymentRequest.merchantCapabilities = merchantCapabilities.isEmpty
            ? [.capability3DS]
            : PKMerchantCapability(rawValue: merchantCapabilities.reduce(0) { $0 | $1.rawValue })

        let billingFieldsRaw = (options["requiredBillingContactFields"] as? [String]) ?? []
        let billingFields = Set(billingFieldsRaw.compactMap { Self.contactField(from: $0) })
        paymentRequest.requiredBillingContactFields = billingFields

        let shippingFieldsRaw = (options["requiredShippingContactFields"] as? [String]) ?? []
        let shippingFields = Set(shippingFieldsRaw.compactMap { Self.contactField(from: $0) })
        paymentRequest.requiredShippingContactFields = shippingFields

        if let shippingTypeRaw = call.getString("shippingType"),
           let shippingType = Self.shippingType(from: shippingTypeRaw) {
            paymentRequest.shippingType = shippingType
        }

        return paymentRequest
    }

    private func paymentPasses() -> [PKPaymentPass] {
        passLibrary.passes(of: .payment).compactMap { $0 as? PKPaymentPass }
    }

    private func snapshot(for pass: PKPaymentPass) -> PaymentPassSnapshot {
        PaymentPassSnapshot(
            serialNumber: pass.serialNumber,
            primaryAccountIdentifier: pass.primaryAccountIdentifier,
            primaryAccountNumberSuffix: pass.primaryAccountNumberSuffix,
            deviceAccountIdentifier: pass.deviceAccountIdentifier,
            activationState: Self.activationStateString(from: pass.activationState),
            isRemote: pass.isRemotePass,
            deviceName: pass.deviceName
        )
    }

    private func snapshotBySerialNumber() -> [String: PaymentPassSnapshot] {
        var bySerialNumber: [String: PaymentPassSnapshot] = [:]
        for pass in paymentPasses() {
            bySerialNumber[pass.serialNumber] = snapshot(for: pass)
        }
        return bySerialNumber
    }

    private func paymentPassDictionary(from pass: PaymentPassSnapshot) -> JSObject {
        var data: JSObject = [
            "serialNumber": pass.serialNumber,
            "isRemote": pass.isRemote,
            "activationState": pass.activationState
        ]

        if let primaryAccountIdentifier = pass.primaryAccountIdentifier {
            data["primaryAccountIdentifier"] = primaryAccountIdentifier
        }
        if let primaryAccountNumberSuffix = pass.primaryAccountNumberSuffix {
            data["primaryAccountNumberSuffix"] = primaryAccountNumberSuffix
        }
        if let deviceAccountIdentifier = pass.deviceAccountIdentifier {
            data["deviceAccountIdentifier"] = deviceAccountIdentifier
        }
        if let deviceName = pass.deviceName {
            data["deviceName"] = deviceName
        }

        return data
    }

    private func entitlementChecks() -> (inAppPayments: Bool, paymentPassProvisioning: Bool) {
        let inAppPayments = hasEntitlement("com.apple.developer.in-app-payments")
        let paymentPassProvisioning = hasEntitlement("com.apple.developer.payment-pass-provisioning")
        return (inAppPayments, paymentPassProvisioning)
    }

    private func hasEntitlement(_ key: String) -> Bool {
        if let explicitEntitlement = Bundle.main.object(forInfoDictionaryKey: key) {
            if let boolValue = explicitEntitlement as? Bool {
                return boolValue
            }
            if let numberValue = explicitEntitlement as? NSNumber {
                return numberValue.boolValue
            }
            if let stringValue = explicitEntitlement as? String {
                return !stringValue.isEmpty
            }
            if let arrayValue = explicitEntitlement as? [Any] {
                return !arrayValue.isEmpty
            }
        }

        switch key {
        case "com.apple.developer.in-app-payments":
            return PKPaymentAuthorizationController.canMakePayments()
        case "com.apple.developer.payment-pass-provisioning":
            return PKAddPaymentPassViewController.canAddPaymentPass()
        default:
            return false
        }
    }

    private func resetAddCardState(reason: String) {
        log("cleaning up add-card state", details: [
            "reason": reason,
            "hadPendingCall": pendingAddCardCall != nil,
            "hadPendingCompletion": pendingAddCardCompletion != nil,
            "cardId": pendingAddCardCardId ?? "nil",
            "suffix": pendingAddCardSuffix ?? "nil",
            "hadController": addCardController != nil,
            "presenter": viewControllerName(addCardPresentingViewController),
            "callState": addCardCallDisposition.rawValue
        ])
        releasePendingAddCardCall()
        pendingAddCardCall = nil
        pendingAddCardCompletion = nil
        pendingAddCardCardId = nil
        pendingAddCardSuffix = nil
        lastAddCardInitDebugMessage = nil
        addCardController = nil
        addCardPresentingViewController = nil
        strongSelfDuringAddCardFlow = nil
        addCardCallDisposition = .idle
    }

    private func resetPaymentState() {
        log("resetPaymentState", details: [
            "hadPendingCall": pendingPaymentCall != nil,
            "hadPendingCompletion": pendingPaymentCompletion != nil
        ])
        pendingPaymentCall = nil
        pendingPaymentCompletion = nil
        paymentController = nil
    }

    private static func paymentNetwork(from rawValue: String) -> PKPaymentNetwork? {
        switch rawValue.lowercased() {
        case "amex": return .amex
        case "cartebancaires": return .cartesBancaires
        case "chinaunionpay": return .chinaUnionPay
        case "discover": return .discover
        case "eftpos": return .eftpos
        case "electron": return .electron
        case "idcredit": return .idCredit
        case "interac": return .interac
        case "jcb": return .JCB
        case "mada": return .mada
        case "maestro": return .maestro
        case "mastercard": return .masterCard
        case "privatelabel": return .privateLabel
        case "quicpay": return .quicPay
        case "suica": return .suica
        case "visa": return .visa
        case "vpay": return .vPay
        default: return nil
        }
    }

    private static func merchantCapability(from rawValue: String) -> PKMerchantCapability? {
        switch rawValue.lowercased() {
        case "threeds": return .capability3DS
        case "credit": return .capabilityCredit
        case "debit": return .capabilityDebit
        case "emv": return .capabilityEMV
        default: return nil
        }
    }

    private static func contactField(from rawValue: String) -> PKContactField? {
        switch rawValue.lowercased() {
        case "name": return .name
        case "emailaddress": return .emailAddress
        case "phonenumber": return .phoneNumber
        case "postaladdress": return .postalAddress
        case "phoneticname": return .phoneticName
        default: return nil
        }
    }

    private static func shippingType(from rawValue: String) -> PKShippingType? {
        switch rawValue.lowercased() {
        case "shipping": return .shipping
        case "delivery": return .delivery
        case "storepickup": return .storePickup
        case "servicepickup": return .servicePickup
        default: return nil
        }
    }

    private static func paymentAuthorizationStatus(from rawValue: String) -> PKPaymentAuthorizationStatus {
        switch rawValue.lowercased() {
        case "success":
            return .success
        case "canceled":
            return .failure
        case "invalidbillingpostaladdress":
            return .invalidBillingPostalAddress
        case "invalidshippingpostaladdress":
            return .invalidShippingPostalAddress
        case "invalidshippingcontact":
            return .invalidShippingContact
        case "pinrequired":
            return .pinRequired
        case "pinincorrect":
            return .pinIncorrect
        case "pinlockout":
            return .pinLockout
        default:
            return .failure
        }
    }

    private static func activationStateString(from activationState: PKPaymentPassActivationState) -> String {
        switch activationState {
        case .activated:
            return "activated"
        case .requiresActivation:
            return "requiresActivation"
        case .activating:
            return "activating"
        case .suspended:
            return "suspended"
        case .deactivated:
            return "deactivated"
        @unknown default:
            return "unknown"
        }
    }
}

private struct PaymentPassSnapshot {
    let serialNumber: String
    let primaryAccountIdentifier: String?
    let primaryAccountNumberSuffix: String?
    let deviceAccountIdentifier: String?
    let activationState: String
    let isRemote: Bool
    let deviceName: String?
}

extension CapacitorApplePayPlugin: PKAddPaymentPassViewControllerDelegate {
    public func addPaymentPassViewController(
        _ controller: PKAddPaymentPassViewController,
        generateRequestWithCertificateChain certificates: [Data],
        nonce: Data,
        nonceSignature: Data,
        completionHandler handler: @escaping (PKAddPaymentPassRequest) -> Void
    ) {
        log("generateRequest callback fired", details: [
            "cardId": pendingAddCardCardId ?? "nil",
            "certificateCount": certificates.count,
            "nonceBytes": nonce.count,
            "nonceSignatureBytes": nonceSignature.count,
            "controllerRetained": addCardController != nil,
            "callState": addCardCallDisposition.rawValue
        ])
        pendingAddCardCompletion = handler

        let cardId = pendingAddCardCardId ?? ""
        var payload: JSObject = [
            "cardId": cardId,
            "certificates": certificates.map { $0.base64EncodedString() },
            "nonce": nonce.base64EncodedString(),
            "nonceSignature": nonceSignature.base64EncodedString()
        ]
        if let primaryAccountSuffix = pendingAddCardSuffix {
            payload["primaryAccountSuffix"] = primaryAccountSuffix
        }

        log("generateRequest payload sizes", details: [
            "cardId": cardId,
            "certificateCount": certificates.count,
            "firstCertificateLength": certificates.first?.base64EncodedString().count ?? 0,
            "nonceLength": (payload["nonce"] as? String)?.count ?? 0,
            "nonceSignatureLength": (payload["nonceSignature"] as? String)?.count ?? 0
        ])

        resolvePendingAddCardCall(payload)
    }

    public func addPaymentPassViewController(
        _ controller: PKAddPaymentPassViewController,
        didFinishAdding pass: PKPaymentPass?,
        error: Error?
    ) {
        log("didFinishAdding called", details: [
            "hasPass": pass != nil,
            "hasError": error != nil,
            "cardId": pendingAddCardCardId ?? "nil",
            "callState": addCardCallDisposition.rawValue
        ])

        if let error {
            let diagnostics = addCardErrorDiagnostics(error)
            log("didFinishAdding failed", details: diagnostics)
            rejectPendingAddCardCall(addCardErrorMessage(error), error: error)

            var event: [String: Any] = [
                "status": "addCardFailed"
            ]
            diagnostics.forEach { key, value in
                event[key] = value
            }
            notifyListeners("tokenStatusChanged", data: event)
        } else if let pass {
            log("didFinishAdding succeeded", details: [
                "serialNumber": pass.serialNumber,
                "cardSuffix": pass.primaryAccountNumberSuffix,
                "activationState": Self.activationStateString(from: pass.activationState),
                "isRemote": pass.isRemotePass
            ])
            var payload = paymentPassDictionary(from: snapshot(for: pass))
            payload["status"] = "added"
            notifyListeners("tokenStatusChanged", data: payload)
        } else {
            log("didFinishAdding cancelled by user")
            rejectPendingAddCardCall("Card provisioning was cancelled.")
            notifyListeners("tokenStatusChanged", data: ["status": "cancelled"])
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            controller.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                self.log("dismiss completion fired", details: [
                    "cardId": self.pendingAddCardCardId ?? "nil",
                    "callState": self.addCardCallDisposition.rawValue
                ])
                self.passSnapshot = self.snapshotBySerialNumber()
                self.resetAddCardState(reason: "did-finish-adding")
            }
        }
    }
}

extension CapacitorApplePayPlugin: PKPaymentAuthorizationControllerDelegate {
    public func paymentAuthorizationController(
        _ controller: PKPaymentAuthorizationController,
        didAuthorizePayment payment: PKPayment,
        handler completion: @escaping (PKPaymentAuthorizationResult) -> Void
    ) {
        log("paymentAuthorizationController didAuthorizePayment", details: [
            "transactionIdentifier": payment.token.transactionIdentifier,
            "paymentMethodType": Self.paymentMethodTypeString(from: payment.token.paymentMethod.type)
        ])
        pendingPaymentCompletion = completion

        let tokenData = payment.token.paymentData.base64EncodedString()
        let paymentMethod = payment.token.paymentMethod

        var paymentMethodInfo: JSObject = [:]
        if let displayName = paymentMethod.displayName {
            paymentMethodInfo["displayName"] = displayName
        }
        if let network = paymentMethod.network?.rawValue {
            paymentMethodInfo["network"] = network
        }
        paymentMethodInfo["type"] = Self.paymentMethodTypeString(from: paymentMethod.type)

        pendingPaymentCall?.resolve([
            "tokenData": tokenData,
            "transactionIdentifier": payment.token.transactionIdentifier,
            "paymentMethod": paymentMethodInfo
        ])
        pendingPaymentCall = nil

        notifyListeners("tokenStatusChanged", data: ["status": "paymentAuthorized"])
    }

    public func paymentAuthorizationControllerDidFinish(_ controller: PKPaymentAuthorizationController) {
        log("paymentAuthorizationControllerDidFinish", details: [
            "hadPendingPaymentCall": pendingPaymentCall != nil,
            "hadPendingPaymentCompletion": pendingPaymentCompletion != nil
        ])
        controller.dismiss(completion: nil)

        if let pendingCall = pendingPaymentCall {
            pendingCall.reject("Payment sheet was closed before authorization.")
            pendingPaymentCall = nil
        }

        if let completion = pendingPaymentCompletion {
            completion(PKPaymentAuthorizationResult(status: .failure, errors: nil))
            pendingPaymentCompletion = nil
        }

        paymentController = nil
    }

    private static func paymentMethodTypeString(from type: PKPaymentMethodType) -> String {
        switch type {
        case .debit:
            return "debit"
        case .credit:
            return "credit"
        case .prepaid:
            return "prepaid"
        case .store:
            return "store"
        case .eMoney:
            return "eMoney"
        default:
            return "unknown"
        }
    }
}
// swiftlint:enable type_body_length
