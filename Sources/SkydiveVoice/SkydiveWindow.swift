import AppKit
import Security
import ScreenCaptureKit

enum CaptureProblem: Error {
    case permission, source, stream, changed, missing, region, expired
}

/// Привязка только к подписанному процессу Skydive. Ни один фильтр дисплея не создаётся.
@MainActor struct SkydiveWindow {
    static let ownerID = "com.openai.sky.dive"
    let owner: NSRunningApplication
    let version: String
    let windowID: CGWindowID
    let frame: CGRect
    let display: CGDirectDisplayID
    let scale: Float
    let fullOverlay: Bool

    var stillRunning: Bool {
        !owner.isTerminated && owner.bundleIdentifier == Self.ownerID &&
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.ownerID).count == 1
    }

    static func signed(_ process: NSRunningApplication) -> Bool {
        guard process.bundleIdentifier == ownerID, !process.isTerminated else { return false }
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid: process.processIdentifier] as CFDictionary
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and identifier "com.openai.sky.dive" and certificate leaf[subject.OU] = "2DC432GLL2""#
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest, SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    static func isControl(_ frame: CGRect, layer: Int, display: CGRect) -> Bool {
        layer == 104 && abs(frame.minY - display.minY) <= 10 &&
            frame.width <= 540 && frame.height <= 190
    }

    private static func visibleContent() async throws -> SCShareableContent {
        do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
        catch {
            throw CGPreflightScreenCaptureAccess() ? CaptureProblem.stream : .permission
        }
    }

    static func list() async throws -> [Self] {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureProblem.permission }
        let owners = NSRunningApplication.runningApplications(withBundleIdentifier: ownerID)
        guard !owners.isEmpty else { throw CaptureProblem.missing }
        guard owners.count == 1, let owner = owners.first, signed(owner), let url = owner.bundleURL,
              let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { throw CaptureProblem.source }
        let content = try await Self.visibleContent()
        return candidates(in: content, owner: owner, version: version)
    }

    private static func candidates(in content: SCShareableContent, owner: NSRunningApplication,
                                   version: String) -> [Self] {
        content.windows.compactMap { window in
            guard window.owningApplication?.processID == owner.processIdentifier,
                  window.owningApplication?.bundleIdentifier == ownerID, window.isOnScreen,
                  window.frame.width > 50, window.frame.height > 20,
                  let display = displayID(window, in: content),
                  let screen = content.displays.first(where: { $0.displayID == display }),
                  !isControl(window.frame, layer: window.windowLayer, display: screen.frame) else { return nil }
            let scale = SCContentFilter(desktopIndependentWindow: window).pointPixelScale
            let fullOverlay = window.windowLayer == 102 && window.frame.width >= screen.frame.width * 0.95 &&
                window.frame.height >= screen.frame.height * 0.9 && (window.title ?? "").isEmpty
            return Self(owner: owner, version: version, windowID: window.windowID,
                        frame: window.frame, display: display, scale: scale, fullOverlay: fullOverlay)
        }
    }

    static func displayID(_ window: SCWindow, in content: SCShareableContent) -> CGDirectDisplayID? {
        let matches = content.displays.filter { $0.frame.contains(window.frame) }
        return matches.count == 1 ? matches[0].displayID : nil
    }

    func resolve() async throws -> SCContentFilter {
        guard stillRunning, CGPreflightScreenCaptureAccess(), Self.signed(owner),
              let url = owner.bundleURL,
              Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version
        else { throw CaptureProblem.changed }
        let content = try await Self.visibleContent()
        try Task.checkCancellation()
        // Повторяем проверку перед отправкой. Второй слой мог появиться
        // уже после начала захвата.
        let overlays = Self.candidates(in: content, owner: owner, version: version).filter(\.fullOverlay)
        guard overlays.count <= 1 else { throw CaptureProblem.source }
        guard overlays.first?.windowID == windowID else { throw CaptureProblem.changed }
        guard let window = content.windows.first(where: { $0.windowID == windowID }),
              window.isOnScreen, window.windowLayer == 102, (window.title ?? "").isEmpty, window.frame == frame, stillRunning,
              window.owningApplication?.processID == owner.processIdentifier,
              window.owningApplication?.bundleIdentifier == Self.ownerID,
              Self.displayID(window, in: content) == display else { throw CaptureProblem.changed }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard filter.pointPixelScale == scale else { throw CaptureProblem.changed }
        return filter
    }

    func configuration() throws -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = Int(frame.width * CGFloat(scale))
        config.height = Int(frame.height * CGFloat(scale))
        guard (16...8192).contains(config.width), (16...8192).contains(config.height),
              config.width * config.height <= 20_000_000 else { throw CaptureProblem.region }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        config.backgroundColor = CGColor.clear
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
        config.queueDepth = 3
        return config
    }
}
