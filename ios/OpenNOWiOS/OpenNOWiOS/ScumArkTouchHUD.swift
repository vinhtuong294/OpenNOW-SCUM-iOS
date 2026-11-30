import SwiftUI
import UIKit
import CoreMotion
import CoreVideo
import CoreImage
import Network

#if os(iOS) && canImport(WebRTC)

// MARK: - Lightweight 5Hz Frame Sampler for Live USB On-Device Playtest Verification

final class ScumLiveFrameSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var lastCapturedAt: TimeInterval = 0
    private var latestBuffer: CVPixelBuffer?

    func ingest(_ pixelBuffer: CVPixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard (now - lastCapturedAt) >= 0.20 else {
            lock.unlock()
            return
        }
        lastCapturedAt = now
        latestBuffer = pixelBuffer
        lock.unlock()
    }

    func snapshot() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latestBuffer
    }
}

// MARK: - Real-Time 60FPS CVPixelBuffer Vision Sensor for SCUM Gold Lockpicking

final class ScumLockpickVisionSensor: @unchecked Sendable {
    struct Sample {
        let timestamp: TimeInterval
        let keyholePatch: [Float]
        let globalPatch: [Float]
    }

    private let lock = NSLock()
    private var enabled = false
    private var minInterval: TimeInterval = 0.020
    private var lastSampleAt: TimeInterval = 0
    private var samples: [Sample] = []

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func setEnabled(_ active: Bool, minSampleInterval: TimeInterval = 0.020) {
        lock.lock()
        enabled = active
        minInterval = max(0.0005, minSampleInterval)
        if active {
            samples.removeAll(keepingCapacity: true)
            lastSampleAt = 0
        }
        lock.unlock()
    }

    func resetSamples() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lastSampleAt = 0
        lock.unlock()
    }

    func ingestPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        force: Bool = false
    ) {
        lock.lock()
        let active = enabled
        let prevAt = lastSampleAt
        let reqInterval = minInterval
        lock.unlock()

        // Zero overhead during normal 99.9% gameplay; cap at ~45Hz during active lockpicking
        guard active, (force || (timestamp - prevAt) >= reqInterval) else { return }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) : CVPixelBufferGetHeight(pixelBuffer)
        let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : CVPixelBufferGetBytesPerRow(pixelBuffer)
        let basePtr = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) : CVPixelBufferGetBaseAddress(pixelBuffer)

        guard width >= 64, height >= 64, bpr > 0, let rawBase = basePtr else { return }
        let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
        let is16BitLuma = isPlanar && (bpr >= width * 2)

        @inline(__always)
        func sampleLuma(nx: Double, ny: Double) -> Float {
            let cx = min(max(Int((nx * Double(width)).rounded()), 0), width - 1)
            let cy = min(max(Int((ny * Double(height)).rounded()), 0), height - 1)
            if isPlanar {
                if is16BitLuma {
                    return Float(bytes[cy * bpr + cx * 2 + 1])
                } else {
                    return Float(bytes[cy * bpr + cx])
                }
            } else {
                // ITU-R BT.709 Luma from 32BGRA so dark bunkers, gold brass, and green NVG all register cleanly
                let base = cy * bpr + min(cx * 4, max(0, bpr - 4))
                return 0.0722 * Float(bytes[base]) + 0.7152 * Float(bytes[base + 1]) + 0.2126 * Float(bytes[base + 2])
            }
        }

        // 1. Lower Keyhole Cylinder & Tension-Wrench Arc ROI (x: 0.42..0.64, y: 0.52..0.72, 20x14 = 280 samples):
        // Strictly BELOW the upper bobby-pin arc so moving the bobby pin alone causes ZERO false motion,
        // while capturing the full clockwise sweep of both the keyhole core and outer tension wrench!
        var keyhole: [Float] = []
        keyhole.reserveCapacity(280)
        for ry in 0..<14 {
            let ny = 0.52 + (Double(ry) / 13.0) * 0.20
            for rx in 0..<20 {
                let nx = 0.42 + (Double(rx) / 19.0) * 0.22
                keyhole.append(sampleLuma(nx: nx, ny: ny))
            }
        }

        // 2. Stationary Left Padlock Rim Patch (x: 0.26..0.36, y: 0.34..0.66):
        // Completely disjoint from both the upper bobby pin and lower rotating tension wrench so deep 85°
        // cylinder turns NEVER false-stop Phase 3 early — changes ONLY when the lock opens and UI closes!
        var global: [Float] = []
        global.reserveCapacity(64)
        for ry in 0..<8 {
            let ny = 0.34 + (Double(ry) / 7.0) * 0.32
            for rx in 0..<8 {
                let nx = 0.26 + (Double(rx) / 7.0) * 0.10
                global.append(sampleLuma(nx: nx, ny: ny))
            }
        }

        let sample = Sample(timestamp: timestamp, keyholePatch: keyhole, globalPatch: global)
        lock.lock()
        lastSampleAt = timestamp
        samples.append(sample)
        if samples.count > 64 {
            samples.removeFirst(samples.count - 64)
        }
        lock.unlock()
    }

    func latestSample() -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        return samples.last
    }

    var sampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    static func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n {
            sum += abs(a[i] - b[i])
        }
        return sum / Float(n)
    }

    /// Measures ambient frame-to-frame noise while F is NOT pressed (handles dark bunkers, NVG grain & storm rain).
    func measureIdleNoiseFloor() -> Float {
        lock.lock()
        let recent = Array(samples.suffix(5))
        lock.unlock()
        guard recent.count >= 2 else { return 0.35 }
        var maxNoise: Float = 0
        for i in 1..<recent.count {
            let d = Self.meanAbsDiff(recent[i].keyholePatch, recent[i - 1].keyholePatch)
            if d > maxNoise { maxNoise = d }
        }
        return maxNoise
    }

    func peakNetDeflectionSince(_ baselineKeyhole: [Float], after minTimestamp: TimeInterval, noiseFloor: Float) -> Float {
        lock.lock()
        let window = samples.filter { $0.timestamp >= minTimestamp }
        lock.unlock()
        guard !baselineKeyhole.isEmpty, !window.isEmpty else { return 0 }
        var best: Float = 0
        for s in window {
            let diff = Self.meanAbsDiff(s.keyholePatch, baselineKeyhole)
            if diff > best { best = diff }
        }
        return max(0, best - noiseFloor * 1.15)
    }

    func didLockScreenClose(initialGlobalPatch: [Float], noiseFloor: Float = 0.4) -> Bool {
        guard !initialGlobalPatch.isEmpty, let latest = latestSample() else { return false }
        let threshold = max(20.0, noiseFloor * 5.0)
        return Self.meanAbsDiff(latest.globalPatch, initialGlobalPatch) >= threshold
    }
}

/// Lightweight vision sync helper for SCUM's `INVENTORY / VICINITY / HEALTH` UI:
/// 1. After pressing `F` ("Search") in FPS mode (7.5s window), detects SCUM's white `INVENTORY` header bar
///    and dark columns to auto-activate 1:1 Direct Finger Loot without pressing `Tab`.
/// 2. While in `.inventory` or `.health` mode, monitors at ~3Hz so if SCUM closes the menu externally
///    (Esc / walking away / getting hit / closing container), the HUD automatically returns to `.fps` mode
///    and NEVER leaves the player stuck in inventory touch mode while in 3D FPS!
final class ScumPostInteractInventoryWatcher: @unchecked Sendable {
    private enum Mode {
        case idle
        case detectOpen
        case detectClose
    }

    private let lock = NSLock()
    private var mode: Mode = .idle
    private var armedAt: TimeInterval = 0
    private var expiresAt: TimeInterval = 0
    private var lastCheckAt: TimeInterval = 0
    private var baselineLeft: [Float] = []
    private var baselineRight: [Float] = []
    private var sawMenuVisibleWhileClosing = false
    private var consecutiveMenuAbsentCount = 0
    var onInventoryDetected: (@Sendable () -> Void)?
    var onInventoryExited: (@Sendable () -> Void)?

    func arm(duration: TimeInterval = 7.5) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        mode = .detectOpen
        armedAt = now
        expiresAt = now + duration
        lastCheckAt = 0
        sawMenuVisibleWhileClosing = false
        consecutiveMenuAbsentCount = 0
        baselineLeft.removeAll(keepingCapacity: true)
        baselineRight.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func watchForInventoryExit() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        mode = .detectClose
        armedAt = now
        expiresAt = .greatestFiniteMagnitude
        lastCheckAt = 0
        sawMenuVisibleWhileClosing = false
        consecutiveMenuAbsentCount = 0
        baselineLeft.removeAll(keepingCapacity: true)
        baselineRight.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func disarm() {
        lock.lock()
        mode = .idle
        expiresAt = 0
        sawMenuVisibleWhileClosing = false
        consecutiveMenuAbsentCount = 0
        baselineLeft.removeAll(keepingCapacity: true)
        baselineRight.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private static func percentile(_ values: [Float], _ q: Float) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int((Float(sorted.count - 1) * q).rounded())))
        return sorted[idx]
    }

    func ingestPixelBuffer(_ pixelBuffer: CVPixelBuffer, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        let currentMode = mode
        guard currentMode != .idle, now < expiresAt else {
            lock.unlock()
            return
        }
        let minGap: TimeInterval = (currentMode == .detectClose) ? 0.28 : 0.18
        guard (now - lastCheckAt) >= minGap else {
            lock.unlock()
            return
        }
        lastCheckAt = now
        let startedAt = armedAt
        let needBaseline = (currentMode == .detectOpen) && baselineLeft.isEmpty
        lock.unlock()

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) : CVPixelBufferGetHeight(pixelBuffer)
        let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= 64, height >= 64, bpr > 0,
              let rawBase = (isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) : CVPixelBufferGetBaseAddress(pixelBuffer)) else {
            return
        }
        let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
        let is16Bit = isPlanar && (bpr >= width * 2)

        func luma(_ nx: Double, _ ny: Double) -> Float {
            let cx = min(max(Int((nx * Double(width)).rounded()), 0), width - 1)
            let cy = min(max(Int((ny * Double(height)).rounded()), 0), height - 1)
            if isPlanar {
                return is16Bit ? Float(bytes[cy * bpr + cx * 2 + 1]) : Float(bytes[cy * bpr + cx])
            }
            let o = cy * bpr + min(cx * 4, max(0, bpr - 4))
            return 0.0722 * Float(bytes[o]) + 0.7152 * Float(bytes[o + 1]) + 0.2126 * Float(bytes[o + 2])
        }

        // 1. Real SCUM Inventory / Container / Health top-left white header strip (`INVENTORY` tab: x 0.02..0.10, y 0.016..0.032)
        //    contrasted against the dark panel bar directly beneath it (`y 0.055..0.090`) so bright outdoor sky NEVER false-triggers,
        //    plus dark flat lower-left VICINITY/INVENTORY column (x 0.03..0.20, y 0.45..0.90)
        //    and dark lower-right HOLSTERS/QUICK ACCESS column (x 0.80..0.98, y 0.50..0.95).
        var headerLeft: [Float] = []
        var belowHeaderLeft: [Float] = []
        headerLeft.reserveCapacity(24)
        belowHeaderLeft.reserveCapacity(24)
        for ry in 0..<4 {
            let ny = 0.016 + Double(ry) / 3.0 * 0.016
            let nyBelow = 0.055 + Double(ry) / 3.0 * 0.035
            for rx in 0..<6 {
                let nx = 0.02 + Double(rx) / 5.0 * 0.08
                headerLeft.append(luma(nx, ny))
                belowHeaderLeft.append(luma(nx, nyBelow))
            }
        }

        var lowerLeft: [Float] = []
        var lowerRight: [Float] = []
        lowerLeft.reserveCapacity(36)
        lowerRight.reserveCapacity(36)
        for ry in 0..<6 {
            let nyL = 0.45 + Double(ry) / 5.0 * 0.45
            let nyR = 0.50 + Double(ry) / 5.0 * 0.45
            for rx in 0..<6 {
                lowerLeft.append(luma(0.03 + Double(rx) / 5.0 * 0.17, nyL))
                lowerRight.append(luma(0.80 + Double(rx) / 5.0 * 0.18, nyR))
            }
        }

        let hdrP75 = Self.percentile(headerLeft, 0.75)
        let belowHdrP50 = Self.percentile(belowHeaderLeft, 0.50)
        let lowLP50 = Self.percentile(lowerLeft, 0.50)
        let lowRP50 = Self.percentile(lowerRight, 0.50)
        let lowRP80 = Self.percentile(lowerRight, 0.80)
        let matchesRealScumInventory = (hdrP75 >= 175.0)
            && (belowHdrP50 <= 95.0)
            && ((hdrP75 - belowHdrP50) >= 95.0)
            && (lowLP50 <= 24.0)
            && (lowRP50 <= 38.0 && lowRP80 <= 55.0)

        if currentMode == .detectClose {
            // Also detect top-center active white tab (CRAFTING / HEALTH / METABOLISM / MANUAL / SQUAD)
            // so switching tabs inside the character menu never auto-exits to FPS!
            var topCenterTabs: [Float] = []
            topCenterTabs.reserveCapacity(36)
            for ry in 0..<3 {
                let ny = 0.008 + Double(ry) / 2.0 * 0.018
                for rx in 0..<12 {
                    topCenterTabs.append(luma(0.28 + Double(rx) / 11.0 * 0.40, ny))
                }
            }
            let topTabP90 = Self.percentile(topCenterTabs, 0.90)
            let anyCharacterMenuVisible = matchesRealScumInventory || (topTabP90 >= 185.0 && lowLP50 <= 45.0)

            var shouldTriggerExit = false
            lock.lock()
            if mode == .detectClose {
                if anyCharacterMenuVisible {
                    sawMenuVisibleWhileClosing = true
                    consecutiveMenuAbsentCount = 0
                } else if sawMenuVisibleWhileClosing {
                    consecutiveMenuAbsentCount += 1
                    if consecutiveMenuAbsentCount >= 3 {
                        mode = .idle
                        expiresAt = 0
                        sawMenuVisibleWhileClosing = false
                        consecutiveMenuAbsentCount = 0
                        shouldTriggerExit = true
                    }
                }
            }
            lock.unlock()
            if shouldTriggerExit {
                onInventoryExited?()
            }
            return
        }

        // 2. Side-column baseline diff (retained as secondary fallback for clean/synthetic frames)
        var leftSample: [Float] = []
        var rightSample: [Float] = []
        leftSample.reserveCapacity(48)
        rightSample.reserveCapacity(48)
        for ry in 0..<8 {
            let ny = 0.16 + Double(ry) / 7.0 * 0.60
            for rx in 0..<6 {
                leftSample.append(luma(0.04 + Double(rx) / 5.0 * 0.15, ny))
                rightSample.append(luma(0.77 + Double(rx) / 5.0 * 0.17, ny))
            }
        }

        if needBaseline {
            lock.lock()
            baselineLeft = leftSample
            baselineRight = rightSample
            lock.unlock()
            return
        }

        guard (now - startedAt) >= 0.16 else { return }

        lock.lock()
        let bLeft = baselineLeft
        let bRight = baselineRight
        lock.unlock()

        func stats(_ arr: [Float]) -> (mean: Float, std: Float) {
            guard !arr.isEmpty else { return (0, 999) }
            let m = arr.reduce(0, +) / Float(arr.count)
            let v = arr.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(arr.count)
            return (m, sqrt(v))
        }

        let sL = stats(leftSample)
        let sR = stats(rightSample)
        let diffL = ScumLockpickVisionSensor.meanAbsDiff(leftSample, bLeft)
        let diffR = ScumLockpickVisionSensor.meanAbsDiff(rightSample, bRight)
        let matchesSideBackdropDelta = (sL.mean >= 6 && sL.mean <= 54 && sR.mean >= 6 && sR.mean <= 54)
            && (sL.std <= 18.0 && sR.std <= 20.0)
            && (diffL >= 7.5 && diffR >= 7.5)

        if matchesRealScumInventory || matchesSideBackdropDelta {
            disarm()
            onInventoryDetected?()
        }
    }
}

// MARK: - SCUM Cloud Hack Types & 60FPS Real-Time CVPixelBuffer Vision Aimbot / ESP / Digital Scope Sensor

enum ScumVisualHackMode: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case off
    case nightVision
    case thermalBush
    case greenNvg

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off:         return "Tắt"
        case .nightVision: return "Sáng Đêm"
        case .thermalBush: return "Lọc Bụi Rậm"
        case .greenNvg:    return "Kính Đêm NVG"
        }
    }
}

enum ScumAimbotActivationMode: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case onFire
    case onAds
    case adsOrFire
    case always

    var id: String { rawValue }

    var label: String {
        switch self {
        case .onFire:    return "Khi Bắn"
        case .onAds:     return "Khi Ngắm"
        case .adsOrFire: return "Ngắm + Bắn"
        case .always:    return "Luôn Khóa"
        }
    }
}

enum ScumAimbotBone: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case head
    case chest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .head:  return "Đầu (Head)"
        case .chest: return "Ngực (Chest)"
        }
    }
}

enum ScumRecoilWeaponPreset: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case ak47
    case m16mk18
    case mp5aks
    case svddmr
    case pistol
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ak47:    return "AK-47 / AKM"
        case .m16mk18: return "M16 / MK18"
        case .mp5aks:  return "MP5 / AKS"
        case .svddmr:  return "SVD / DMR"
        case .pistol:  return "Lục / Pistol"
        case .custom:  return "Tùy chỉnh"
        }
    }

    var defaultVerticalPerTick: Double {
        switch self {
        case .ak47:    return 7.5
        case .m16mk18: return 5.2
        case .mp5aks:  return 4.0
        case .svddmr:  return 9.2
        case .pistol:  return 3.2
        case .custom:  return 6.0
        }
    }

    var defaultHorizontalPerTick: Double {
        switch self {
        case .ak47:    return 0.6
        case .m16mk18: return -0.3
        case .mp5aks:  return 0.2
        case .svddmr:  return 0.4
        case .pistol:  return 0.0
        case .custom:  return 0.0
        }
    }
}

enum ScumLaserCrosshairStyle: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case off
    case redDot
    case precisionCross
    case bowSniperDrop

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off:            return "Tắt"
        case .redDot:         return "Chấm Đỏ"
        case .precisionCross: return "Chữ Thập"
        case .bowSniperDrop:  return "Tâm Cung/Sniper"
        }
    }
}

enum ScumDigitalScopeMode: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case off
    case ads4x
    case ads8x
    case always4x
    case always8x

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off:      return "Tắt"
        case .ads4x:    return "4x Khi Ngắm"
        case .ads8x:    return "8x Khi Ngắm"
        case .always4x: return "Luôn Bật 4x"
        case .always8x: return "Luôn Bật 8x"
        }
    }

    var zoomFactor: Double {
        switch self {
        case .off:               return 1.0
        case .ads4x, .always4x:  return 4.0
        case .ads8x, .always8x:  return 8.0
        }
    }

    func isActive(isAdsActive: Bool) -> Bool {
        switch self {
        case .off:               return false
        case .ads4x, .ads8x:     return isAdsActive
        case .always4x, .always8x: return true
        }
    }
}

enum ScumDetectedObjectKind: String, Codable, Equatable, Sendable {
    case enemy
    case lootItem
}

struct ScumDetectedTarget: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: ScumDetectedObjectKind
    let boundingBoxNorm: CGRect
    let headPointNorm: CGPoint
    let chestPointNorm: CGPoint
    let confidence: Double
    let estimatedDistanceMeters: Int

    init(
        id: Int,
        kind: ScumDetectedObjectKind = .enemy,
        boundingBoxNorm: CGRect,
        headPointNorm: CGPoint,
        chestPointNorm: CGPoint,
        confidence: Double,
        estimatedDistanceMeters: Int
    ) {
        self.id = id
        self.kind = kind
        self.boundingBoxNorm = boundingBoxNorm
        self.headPointNorm = headPointNorm
        self.chestPointNorm = chestPointNorm
        self.confidence = confidence
        self.estimatedDistanceMeters = estimatedDistanceMeters
    }

    var directionTag: String {
        if boundingBoxNorm.midX < 0.38 { return "TRÁI" }
        if boundingBoxNorm.midX > 0.62 { return "PHẢI" }
        return "GIỮA"
    }
}

final class ScumVisionAimbotSensor: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var scanTargetsActive = false
    private var fullScreenEnemyScan = false
    private var scanLootItemsActive = false
    private var fovRadiusNorm: Double = 0.12
    private var scopeZoomFactor: Double = 0.0
    private var minInterval: TimeInterval = 0.028
    private var lastSampleAt: TimeInterval = 0
    private var prevLumaGrid: [Float] = []
    private var latestTargets: [ScumDetectedTarget] = []
    private var latestScopeImage: CGImage?

    var onVisionFrameProcessed: (@Sendable ([ScumDetectedTarget]) -> Void)?

    func configure(
        scanTargets: Bool,
        fullScreenEnemyScan: Bool = false,
        scanLootItems: Bool = false,
        fovRadiusNorm: Double,
        scopeZoomFactor: Double,
        minInterval: TimeInterval = 0.028
    ) {
        lock.lock()
        let wasActive = enabled
        self.scanTargetsActive = scanTargets || fullScreenEnemyScan
        self.fullScreenEnemyScan = fullScreenEnemyScan
        self.scanLootItemsActive = scanLootItems
        self.fovRadiusNorm = min(max(fovRadiusNorm, 0.04), 0.35)
        self.scopeZoomFactor = max(0, scopeZoomFactor)
        self.minInterval = max(0.012, minInterval)
        self.enabled = self.scanTargetsActive || scanLootItems || (scopeZoomFactor > 1.05)
        if !self.enabled && wasActive {
            self.latestTargets.removeAll(keepingCapacity: true)
            self.latestScopeImage = nil
            self.prevLumaGrid.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func currentTargets() -> [ScumDetectedTarget] {
        lock.lock()
        defer { lock.unlock() }
        return latestTargets
    }

    func currentScopeImage() -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return latestScopeImage
    }

    func ingestPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        force: Bool = false
    ) {
        lock.lock()
        let active = enabled
        let doScan = scanTargetsActive
        let wideScan = fullScreenEnemyScan
        let doLootScan = scanLootItemsActive
        let fovNorm = fovRadiusNorm
        let zoom = scopeZoomFactor
        let prevAt = lastSampleAt
        let reqInterval = minInterval
        let oldGrid = prevLumaGrid
        lock.unlock()

        guard active, (force || (timestamp - prevAt) >= reqInterval) else { return }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) : CVPixelBufferGetHeight(pixelBuffer)
        let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : CVPixelBufferGetBytesPerRow(pixelBuffer)
        let basePtr = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) : CVPixelBufferGetBaseAddress(pixelBuffer)

        guard width >= 64, height >= 64, bpr > 0, let rawBase = basePtr else { return }
        let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
        let is16BitLuma = isPlanar && (bpr >= width * 2)

        @inline(__always)
        func sampleRGB(nx: Double, ny: Double) -> (r: UInt8, g: UInt8, b: UInt8, luma: Float) {
            let cx = min(max(Int((nx * Double(width)).rounded()), 0), width - 1)
            let cy = min(max(Int((ny * Double(height)).rounded()), 0), height - 1)
            if isPlanar {
                let yVal: UInt8 = is16BitLuma ? bytes[cy * bpr + cx * 2 + 1] : bytes[cy * bpr + cx]
                return (yVal, yVal, yVal, Float(yVal))
            } else {
                let base = cy * bpr + min(cx * 4, max(0, bpr - 4))
                let b = bytes[base]
                let g = bytes[base + 1]
                let r = bytes[base + 2]
                let luma = 0.0722 * Float(b) + 0.7152 * Float(g) + 0.2126 * Float(r)
                return (r, g, b, luma)
            }
        }

        // 1. Center-FOV or Full-Screen 360° Enemy & Ground Loot Detector
        var detected: [ScumDetectedTarget] = []
        var newGrid: [Float] = []
        if doScan || doLootScan {
            let cols = wideScan ? 40 : 32
            let rows = wideScan ? 26 : 24
            let minX = (wideScan || doLootScan) ? 0.08 : max(0.18, 0.50 - fovNorm * 1.45)
            let maxX = (wideScan || doLootScan) ? 0.92 : min(0.82, 0.50 + fovNorm * 1.45)
            let minY = (wideScan || doLootScan) ? 0.14 : max(0.15, 0.50 - fovNorm * 1.55)
            let maxY = (wideScan || doLootScan) ? 0.86 : min(0.85, 0.50 + fovNorm * 1.55)

            newGrid.reserveCapacity(cols * rows)
            var borderLumaSum: Float = 0
            var borderCount: Int = 0

            for r in 0..<rows {
                let ny = minY + (Double(r) / Double(rows - 1)) * (maxY - minY)
                for c in 0..<cols {
                    let nx = minX + (Double(c) / Double(cols - 1)) * (maxX - minX)
                    let s = sampleRGB(nx: nx, ny: ny)
                    newGrid.append(s.luma)
                    if r == 0 || r == rows - 1 || c == 0 || c == cols - 1 {
                        borderLumaSum += s.luma
                        borderCount += 1
                    }
                }
            }

            let bgMean = borderCount > 0 ? (borderLumaSum / Float(borderCount)) : 110.0
            var borderVarSum: Float = 0
            if borderCount > 0 {
                for r in 0..<rows {
                    for c in 0..<cols where (r == 0 || r == rows - 1 || c == 0 || c == cols - 1) {
                        let d = newGrid[r * cols + c] - bgMean
                        borderVarSum += d * d
                    }
                }
            }
            let bgStd = sqrt(max(1.0, borderVarSum / Float(max(1, borderCount))))
            let contrastThreshold = max(24.0, bgStd * 2.15)
            let hasPrev = (oldGrid.count == cols * rows)

            var mask = [Bool](repeating: false, count: cols * rows)
            for r in 1..<(rows - 1) {
                let ny = minY + (Double(r) / Double(rows - 1)) * (maxY - minY)
                for c in 1..<(cols - 1) {
                    let nx = minX + (Double(c) / Double(cols - 1)) * (maxX - minX)
                    if !wideScan && !doLootScan {
                        let dx = nx - 0.50
                        let dy = (ny - 0.50) * 0.85
                        guard sqrt(dx * dx + dy * dy) <= fovNorm * 1.15 else { continue }
                    }

                    let idx = r * cols + c
                    let lumaDiff = abs(newGrid[idx] - bgMean)
                    let motionDiff: Float = hasPrev ? abs(newGrid[idx] - oldGrid[idx]) : 0
                    if lumaDiff >= contrastThreshold || motionDiff >= 22.0 {
                        mask[idx] = true
                    }
                }
            }

            var visited = [Bool](repeating: false, count: cols * rows)
            var enemyCandidates: [(box: CGRect, score: Double)] = []
            var lootCandidates: [(box: CGRect, score: Double)] = []

            for r in 1..<(rows - 1) {
                for c in 1..<(cols - 1) {
                    let startIdx = r * cols + c
                    guard mask[startIdx], !visited[startIdx] else { continue }

                    var queue: [(Int, Int)] = [(r, c)]
                    visited[startIdx] = true
                    var head = 0
                    var minR = r, maxR = r, minC = c, maxC = c
                    var peakContrast: Float = 0

                    while head < queue.count {
                        let (cr, cc) = queue[head]
                        head += 1
                        let cIdx = cr * cols + cc
                        let contrast = abs(newGrid[cIdx] - bgMean)
                        if contrast > peakContrast { peakContrast = contrast }
                        if cr < minR { minR = cr }
                        if cr > maxR { maxR = cr }
                        if cc < minC { minC = cc }
                        if cc > maxC { maxC = cc }

                        for dr in -1...1 {
                            for dc in -1...1 where !(dr == 0 && dc == 0) {
                                let nr = cr + dr
                                let nc = cc + dc
                                guard nr >= 1, nr < rows - 1, nc >= 1, nc < cols - 1 else { continue }
                                let nIdx = nr * cols + nc
                                if mask[nIdx] && !visited[nIdx] {
                                    visited[nIdx] = true
                                    queue.append((nr, nc))
                                }
                            }
                        }
                    }

                    let cellCount = queue.count
                    let spanCols = maxC - minC + 1
                    let spanRows = maxR - minR + 1
                    let x0 = minX + (Double(minC) / Double(cols - 1)) * (maxX - minX)
                    let x1 = minX + (Double(maxC + 1) / Double(cols - 1)) * (maxX - minX)
                    let y0 = minY + (Double(minR) / Double(rows - 1)) * (maxY - minY)
                    let y1 = minY + (Double(maxR + 1) / Double(rows - 1)) * (maxY - minY)
                    let box = CGRect(x: x0, y: y0, width: max(0.018, x1 - x0), height: max(0.024, y1 - y0))
                    let distFromCenter = hypot(box.midX - 0.50, box.midY - 0.50)

                    // Ground / Shelf Loot Item (compact bright item pickup in lower half y: 0.44..0.85)
                    if doLootScan && cellCount >= 2 && cellCount <= 8 && spanRows <= 3 && box.midY >= 0.44 {
                        let conf = min(0.98, max(0.55, Double(peakContrast / 90.0)))
                        lootCandidates.append((box: box, score: conf - distFromCenter * 0.5))
                        continue
                    }

                    guard doScan,
                          cellCount >= 3,
                          cellCount <= (cols * rows) / 3,
                          spanRows >= 2,
                          spanCols <= cols - 4 else { continue }

                    if !wideScan && distFromCenter > fovNorm * 1.20 {
                        continue
                    }
                    let conf = min(0.99, max(0.45, Double(peakContrast / 95.0) - distFromCenter * 0.45))
                    enemyCandidates.append((box: box, score: conf - distFromCenter * 1.1))
                }
            }

            enemyCandidates.sort { $0.score > $1.score }
            let maxEnemies = wideScan ? 5 : 3
            for (idx, item) in enemyCandidates.prefix(maxEnemies).enumerated() {
                let b = item.box
                let headPt = CGPoint(x: b.midX, y: b.minY + b.height * 0.20)
                let chestPt = CGPoint(x: b.midX, y: b.minY + b.height * 0.42)
                let estMeters = min(max(Int((14.0 / max(b.height, 0.02)).rounded()), 4), 250)
                let clampedConf = min(0.99, max(0.50, item.score + 0.35))
                detected.append(
                    ScumDetectedTarget(
                        id: idx + 1,
                        kind: .enemy,
                        boundingBoxNorm: b,
                        headPointNorm: headPt,
                        chestPointNorm: chestPt,
                        confidence: clampedConf,
                        estimatedDistanceMeters: estMeters
                    )
                )
            }

            lootCandidates.sort { $0.score > $1.score }
            for (idx, item) in lootCandidates.prefix(4).enumerated() {
                let b = item.box
                let centerPt = CGPoint(x: b.midX, y: b.midY)
                let estMeters = min(max(Int((3.5 / max(b.height, 0.015)).rounded()), 1), 25)
                detected.append(
                    ScumDetectedTarget(
                        id: 100 + idx,
                        kind: .lootItem,
                        boundingBoxNorm: b,
                        headPointNorm: centerPt,
                        chestPointNorm: centerPt,
                        confidence: min(0.98, max(0.55, item.score + 0.20)),
                        estimatedDistanceMeters: estMeters
                    )
                )
            }
        }

        // 2. Live 4x / 8x Digital Sniper Scope Center Crop (88x88 RGBA thumbnail from CVPixelBuffer center)
        var scopeImg: CGImage? = nil
        if zoom > 1.05 {
            let outDim = 88
            let spanNorm = min(0.45, max(0.05, 0.32 / zoom))
            let startX = 0.50 - spanNorm * 0.5
            let startY = 0.50 - spanNorm * 0.5
            var rgba = [UInt8](repeating: 255, count: outDim * outDim * 4)

            for py in 0..<outDim {
                let ny = startY + (Double(py) / Double(outDim - 1)) * spanNorm
                for px in 0..<outDim {
                    let nx = startX + (Double(px) / Double(outDim - 1)) * spanNorm
                    let c = sampleRGB(nx: nx, ny: ny)
                    let base = (py * outDim + px) * 4
                    rgba[base] = c.r
                    rgba[base + 1] = c.g
                    rgba[base + 2] = c.b
                    rgba[base + 3] = 255
                }
            }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let provider = CGDataProvider(data: Data(rgba) as CFData) {
                scopeImg = CGImage(
                    width: outDim,
                    height: outDim,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: outDim * 4,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            }
        }

        lock.lock()
        lastSampleAt = timestamp
        if !newGrid.isEmpty {
            prevLumaGrid = newGrid
        }
        latestTargets = detected
        latestScopeImage = scopeImg
        let callback = onVisionFrameProcessed
        lock.unlock()

        callback?(detected)
    }
}

// MARK: - True UIWindow Hardware Notch Reader (Immune to SwiftUI .ignoresSafeArea() Stripping)

@MainActor
enum ScumHardwareSafeArea {
    static func windowInsets(for view: UIView? = nil) -> UIEdgeInsets {
        if let win = view?.window {
            let i = win.safeAreaInsets
            if i.left > 0 || i.right > 0 || i.top > 0 || i.bottom > 0 {
                return i
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for win in ws.windows where !win.isHidden {
                let i = win.safeAreaInsets
                if i.left > 0 || i.right > 0 || i.top > 0 || i.bottom > 0 {
                    return i
                }
            }
            // Early-frame fallback on notched landscape iPhones (844x390 .. 956x440) before window safeArea settles
            let screenBounds = ws.screen.bounds
            if max(screenBounds.width, screenBounds.height) >= 800,
               min(screenBounds.width, screenBounds.height) <= 450 {
                if ws.interfaceOrientation == .landscapeLeft {
                    return UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 47)
                } else if ws.interfaceOrientation == .landscapeRight {
                    return UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 0)
                }
            }
        }
        return view?.safeAreaInsets ?? .zero
    }
}

// MARK: - SCUM PC Key Definitions

enum ScumPCKey: String, CaseIterable, Hashable {
    case w, a, s, d
    case shift, ctrl, alt
    case space, c, z, q, e, r, f, v, x, g
    case h, n, l
    case tab, m, t, b, enter, escape, backspace
    case pageUp, pageDown
    case one, two, three, four, five, six, seven, eight, nine, zero
    case f1, f2, f3, f4

    var mapping: NativeStreamKeyboardMapping {
        switch self {
        case .w: return .init(virtualKey: 0x57, scanCode: 0x0011)
        case .a: return .init(virtualKey: 0x41, scanCode: 0x001e)
        case .s: return .init(virtualKey: 0x53, scanCode: 0x001f)
        case .d: return .init(virtualKey: 0x44, scanCode: 0x0020)
        case .shift: return .init(virtualKey: 0xa0, scanCode: 0x002a)
        case .ctrl: return .init(virtualKey: 0xa2, scanCode: 0x001d)
        case .alt: return .init(virtualKey: 0xa4, scanCode: 0x0038)
        case .space: return .init(virtualKey: 0x20, scanCode: 0x0039)
        case .c: return .init(virtualKey: 0x43, scanCode: 0x002e)
        case .z: return .init(virtualKey: 0x5a, scanCode: 0x002c)
        case .q: return .init(virtualKey: 0x51, scanCode: 0x0010)
        case .e: return .init(virtualKey: 0x45, scanCode: 0x0012)
        case .r: return .init(virtualKey: 0x52, scanCode: 0x0013)
        case .f: return .init(virtualKey: 0x46, scanCode: 0x0021)
        case .v: return .init(virtualKey: 0x56, scanCode: 0x002f)
        case .x: return .init(virtualKey: 0x58, scanCode: 0x002d)
        case .g: return .init(virtualKey: 0x47, scanCode: 0x0022)
        case .h: return .init(virtualKey: 0x48, scanCode: 0x0023)
        case .n: return .init(virtualKey: 0x4e, scanCode: 0x0031)
        case .l: return .init(virtualKey: 0x4c, scanCode: 0x0026)
        case .tab: return .init(virtualKey: 0x09, scanCode: 0x000f)
        case .m: return .init(virtualKey: 0x4d, scanCode: 0x0032)
        case .t: return .init(virtualKey: 0x54, scanCode: 0x0014)
        case .b: return .init(virtualKey: 0x42, scanCode: 0x0030)
        case .enter: return .init(virtualKey: 0x0d, scanCode: 0x001c)
        case .escape: return .init(virtualKey: 0x1b, scanCode: 0x0001)
        case .backspace: return .init(virtualKey: 0x08, scanCode: 0x000e)
        case .pageUp: return .init(virtualKey: 0x21, scanCode: 0xe049)
        case .pageDown: return .init(virtualKey: 0x22, scanCode: 0xe051)
        case .one: return .init(virtualKey: 0x31, scanCode: 0x0002)
        case .two: return .init(virtualKey: 0x32, scanCode: 0x0003)
        case .three: return .init(virtualKey: 0x33, scanCode: 0x0004)
        case .four: return .init(virtualKey: 0x34, scanCode: 0x0005)
        case .five: return .init(virtualKey: 0x35, scanCode: 0x0006)
        case .six: return .init(virtualKey: 0x36, scanCode: 0x0007)
        case .seven: return .init(virtualKey: 0x37, scanCode: 0x0008)
        case .eight: return .init(virtualKey: 0x38, scanCode: 0x0009)
        case .nine: return .init(virtualKey: 0x39, scanCode: 0x000a)
        case .zero: return .init(virtualKey: 0x30, scanCode: 0x000b)
        case .f1: return .init(virtualKey: 0x70, scanCode: 0x003b)
        case .f2: return .init(virtualKey: 0x71, scanCode: 0x003c)
        case .f3: return .init(virtualKey: 0x72, scanCode: 0x003d)
        case .f4: return .init(virtualKey: 0x73, scanCode: 0x003e)
        }
    }

    var modifierBit: UInt16 {
        switch self {
        case .shift: return 0x01
        case .ctrl: return 0x02
        case .alt: return 0x04
        default: return 0
        }
    }

    static let hotbarFive: [ScumPCKey] = [.one, .two, .three, .four, .five]
    static let hotbarTen: [ScumPCKey] = [.one, .two, .three, .four, .five, .six, .seven, .eight, .nine, .zero]
}

// MARK: - Reference-Counted Input Dispatcher

@MainActor
final class ScumInputDispatcher {
    weak var inputBridge: NativeStreamInputBridge?
    var onRelativeCameraYaw: ((CGFloat) -> Void)?
    var onRawCameraYaw: ((Int) -> Void)?
    static let absoluteViewportWidth = 3840
    static let absoluteViewportHeight = 2160
    private var keyRefCounts: [ScumPCKey: Int] = [:]
    private var mouseRefCounts: [Int: Int] = [:]
    private var activeJoystickKeys: Set<ScumPCKey> = []
    private var tapKeyWorkItems: [ScumPCKey: DispatchWorkItem] = [:]
    private var tapMouseWorkItems: [Int: DispatchWorkItem] = [:]
    private var tapMouseRetriggerItems: [Int: DispatchWorkItem] = [:]
    private var tapKeyRetriggerItems: [ScumPCKey: DispatchWorkItem] = [:]

    var activeModifiers: UInt16 {
        var flags: UInt16 = 0
        if (keyRefCounts[.shift] ?? 0) > 0 { flags |= 0x01 }
        if (keyRefCounts[.ctrl] ?? 0) > 0 { flags |= 0x02 }
        if (keyRefCounts[.alt] ?? 0) > 0 { flags |= 0x04 }
        return flags
    }

    var activeHeldKeyNames: [String] {
        keyRefCounts.compactMap { $0.value > 0 ? "\($0.key)" : nil }.sorted()
    }

    var activeHeldMouseButtons: [Int] {
        mouseRefCounts.compactMap { $0.value > 0 ? $0.key : nil }.sorted()
    }

    func pressKey(_ key: ScumPCKey) {
        let next = (keyRefCounts[key] ?? 0) + 1
        keyRefCounts[key] = next
        if next == 1 {
            inputBridge?.sendKey(mapping: key.mapping, pressed: true, modifiers: activeModifiers)
        }
    }

    func releaseKey(_ key: ScumPCKey) {
        guard let current = keyRefCounts[key], current > 0 else { return }
        let next = current - 1
        if next == 0 {
            keyRefCounts.removeValue(forKey: key)
            inputBridge?.sendKey(mapping: key.mapping, pressed: false, modifiers: activeModifiers)
        } else {
            keyRefCounts[key] = next
        }
    }

    func tapKey(_ key: ScumPCKey, duration: TimeInterval = 0.055) {
        tapKeyRetriggerItems[key]?.cancel()
        tapKeyRetriggerItems[key] = nil
        if let pendingRelease = tapKeyWorkItems[key] {
            pendingRelease.cancel()
            tapKeyWorkItems[key] = nil
            releaseKey(key)
            let retrigger = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.tapKeyRetriggerItems[key] = nil
                self.pressKey(key)
                let rel = DispatchWorkItem { [weak self] in
                    self?.tapKeyWorkItems[key] = nil
                    self?.releaseKey(key)
                }
                self.tapKeyWorkItems[key] = rel
                DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: rel)
            }
            tapKeyRetriggerItems[key] = retrigger
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.012, execute: retrigger)
            return
        }
        pressKey(key)
        let work = DispatchWorkItem { [weak self] in
            self?.tapKeyWorkItems[key] = nil
            self?.releaseKey(key)
        }
        tapKeyWorkItems[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func tapCombo(modifier: ScumPCKey, key: ScumPCKey) {
        pressKey(modifier)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.pressKey(key)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) { [weak self] in
                self?.releaseKey(key)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    self?.releaseKey(modifier)
                }
            }
        }
    }

    func setJoystickKeys(_ desired: Set<ScumPCKey>) {
        let toRelease = activeJoystickKeys.subtracting(desired)
        let toPress = desired.subtracting(activeJoystickKeys)
        activeJoystickKeys = desired
        for k in toRelease { releaseKey(k) }
        for k in toPress { pressKey(k) }
    }

    func pressMouse(_ button: Int) {
        let next = (mouseRefCounts[button] ?? 0) + 1
        mouseRefCounts[button] = next
        if next == 1 {
            inputBridge?.sendMouseButton(button, pressed: true)
        }
    }

    func releaseMouse(_ button: Int) {
        guard let current = mouseRefCounts[button], current > 0 else { return }
        let next = current - 1
        if next == 0 {
            mouseRefCounts.removeValue(forKey: button)
            inputBridge?.sendMouseButton(button, pressed: false)
        } else {
            mouseRefCounts[button] = next
        }
    }

    func tapMouse(_ button: Int, duration: TimeInterval = 0.045) {
        tapMouseRetriggerItems[button]?.cancel()
        tapMouseRetriggerItems[button] = nil
        // Rapid-tap safeguard: if a second finger taps a different item/tab within 45ms of the first tap,
        // immediately finish releasing click #1 and fire a fresh MouseDown->MouseUp click at the new cursor position!
        if let pendingRelease = tapMouseWorkItems[button] {
            pendingRelease.cancel()
            tapMouseWorkItems[button] = nil
            releaseMouse(button)
            let retrigger = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.tapMouseRetriggerItems[button] = nil
                self.pressMouse(button)
                let rel = DispatchWorkItem { [weak self] in
                    self?.tapMouseWorkItems[button] = nil
                    self?.releaseMouse(button)
                }
                self.tapMouseWorkItems[button] = rel
                DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: rel)
            }
            tapMouseRetriggerItems[button] = retrigger
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.014, execute: retrigger)
            return
        }
        pressMouse(button)
        let work = DispatchWorkItem { [weak self] in
            self?.tapMouseWorkItems[button] = nil
            self?.releaseMouse(button)
        }
        tapMouseWorkItems[button] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private var doubleTapMouseWorkItems: [Int: [DispatchWorkItem]] = [:]

    /// Crisp hardware-timed double-click with zero cursor drift — instantly loots from Vicinity or drops in SCUM.
    /// Automatically cancels & cleans up any prior overlapped double-tap so rapid multi-item looting never misfires!
    func doubleTapMouse(_ button: Int = 1) {
        if let prior = doubleTapMouseWorkItems.removeValue(forKey: button) {
            for w in prior { w.cancel() }
            if (mouseRefCounts[button] ?? 0) > 0 {
                releaseMouse(button)
            }
        }
        pressMouse(button)
        let w1 = DispatchWorkItem { [weak self] in
            self?.releaseMouse(button)
        }
        let w2 = DispatchWorkItem { [weak self] in
            self?.pressMouse(button)
        }
        let w3 = DispatchWorkItem { [weak self] in
            self?.doubleTapMouseWorkItems[button] = nil
            self?.releaseMouse(button)
        }
        doubleTapMouseWorkItems[button] = [w1, w2, w3]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.042, execute: w1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.095, execute: w2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.138, execute: w3)
    }

    /// Rotates a dragged item 90° inside SCUM inventory (Ctrl + Mouse Wheel).
    func rotateItemInInventory() {
        pressKey(.ctrl)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.scrollWheel(notches: 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
                self?.releaseKey(.ctrl)
            }
        }
    }

    func moveMouse(dx: CGFloat, dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        if dx != 0 { onRelativeCameraYaw?(dx) }
        inputBridge?.sendTouchMouseMove(dx: dx, dy: dy)
    }

    /// Direct low-latency ARK-Mobile camera rotation: bypasses desktop mouse acceleration, 6ms coalescing,
    /// and lossy UDP drops by delivering exact sub-pixel-accumulated integer mickeys over the reliable ordered channel.
    func moveArkCamera(dx: Int, dy: Int) {
        guard dx != 0 || dy != 0 else { return }
        if dx != 0 { onRawCameraYaw?(dx) }
        inputBridge?.sendRawReliableMouseMove(dx: dx, dy: dy)
    }

    func sendRawMouseDelta(dx: Int, dy: Int) {
        guard dx != 0 || dy != 0 else { return }
        inputBridge?.sendRawReliableMouseMove(dx: dx, dy: dy)
    }

    /// Capture-verified 1:1 cursor teleport via RI type 5 (`0x0800` `MOUSEEVENTF_ABSOLUTE`) in `3840x2160` space.
    /// Avoids sending `(-4096, -4096)` relative deltas when `normalizedPoint` is provided, so even if the remote
    /// game exited Inventory back to 3D FPS, a screen touch can NEVER slam SCUM's 3D camera top-to-bottom!
    func anchorAndTeleportCursor(to streamPixel: CGPoint, normalizedPoint: CGPoint? = nil) {
        if let norm = normalizedPoint {
            sendAbsoluteCursor(normalized: norm)
            return
        }
        let targetX = max(0, Int(streamPixel.x.rounded()))
        let targetY = max(0, Int(streamPixel.y.rounded()))
        inputBridge?.sendRawReliableMouseMove(dx: -4096, dy: -4096)
        if targetX != 0 || targetY != 0 {
            inputBridge?.sendRawReliableMouseMove(dx: targetX, dy: targetY)
        }
    }

    func sendAbsoluteCursor(normalized: CGPoint) {
        let nx = min(max(normalized.x, 0), 1)
        let ny = min(max(normalized.y, 0), 1)
        let ax = min(Self.absoluteViewportWidth - 1, max(0, Int((nx * CGFloat(Self.absoluteViewportWidth - 1)).rounded())))
        let ay = min(Self.absoluteViewportHeight - 1, max(0, Int((ny * CGFloat(Self.absoluteViewportHeight - 1)).rounded())))
        inputBridge?.sendAbsoluteMouseMove(
            x: ax,
            y: ay,
            viewportWidth: Self.absoluteViewportWidth,
            viewportHeight: Self.absoluteViewportHeight
        )
    }

    func sendDigitizerTouch(phase: UInt8, slot: Int = 0, normalized: CGPoint) {
        let nx = min(max(normalized.x, 0), 1)
        let ny = min(max(normalized.y, 0), 1)
        let tx = Int((nx * CGFloat(nativeTouchCoordinateMax)).rounded())
        let ty = Int((ny * CGFloat(nativeTouchCoordinateMax)).rounded())
        let rec = NativeTouchRecord(
            slot: slot,
            phase: phase,
            x: min(max(tx, 0), nativeTouchCoordinateMax),
            y: min(max(ty, 0), nativeTouchCoordinateMax),
            radiusX: 180,
            radiusY: 180,
            timestampUs: 0
        )
        _ = inputBridge?.sendNativeTouch([rec])
    }

    func scrollWheel(notches: Int) {
        guard notches != 0 else { return }
        inputBridge?.sendMouseWheel(delta: notches * 120)
    }

    func sendDirectText(_ text: String, pressEnter: Bool = false) {
        guard !text.isEmpty else { return }
        _ = inputBridge?.sendUnicodeText(text)
        if pressEnter {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.tapKey(.enter, duration: 0.05)
            }
        }
    }

    func clearFocusedInput() {
        inputBridge?.clearRemoteText()
    }

    func sendChatMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        tapKey(.t, duration: 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self else { return }
            _ = self.inputBridge?.sendUnicodeText(trimmed)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.tapKey(.enter, duration: 0.05)
            }
        }
    }

    func releaseAll() {
        for (_, w) in tapKeyWorkItems { w.cancel() }
        for (_, w) in tapMouseWorkItems { w.cancel() }
        for (_, w) in tapKeyRetriggerItems { w.cancel() }
        for (_, w) in tapMouseRetriggerItems { w.cancel() }
        for (_, list) in doubleTapMouseWorkItems { for w in list { w.cancel() } }
        tapKeyWorkItems.removeAll()
        tapMouseWorkItems.removeAll()
        tapKeyRetriggerItems.removeAll()
        tapMouseRetriggerItems.removeAll()
        doubleTapMouseWorkItems.removeAll()
        let heldKeys = Array(keyRefCounts.keys)
        let heldButtons = Array(mouseRefCounts.keys)
        keyRefCounts.removeAll()
        mouseRefCounts.removeAll()
        activeJoystickKeys.removeAll()
        for button in heldButtons {
            inputBridge?.sendMouseButton(button, pressed: false)
        }
        for key in heldKeys {
            inputBridge?.sendKey(mapping: key.mapping, pressed: false, modifiers: 0)
        }
    }
}

// MARK: - Persistent Layout & Preferences

struct ScumNormalizedPoint: Codable, Equatable {
    var x: Double
    var y: Double
}

enum ScumHudButtonID: String, CaseIterable, Codable, Identifiable {
    case fireLeft
    case autoRun
    case freeLook
    case speedUp
    case speedDown
    case leanLeft
    case leanRight
    case fireRight
    case ads
    case interact
    case reload
    case combatMode
    case viewToggle
    case jump
    case crouch
    case prone
    case holsterCancel
    case slowWalk
    case inventoryTab
    case mapToggle

    var id: String { rawValue }

    var isBottomShortcut: Bool { self == .inventoryTab || self == .mapToggle }

    var defaultPosition: ScumNormalizedPoint {
        switch self {
        // Left side (ARK / PUBG ergonomic layout, clear of Dynamic Island, top bar, & curved corners)
        case .fireLeft:      return .init(x: 0.145, y: 0.36)
        case .autoRun:       return .init(x: 0.075, y: 0.51)
        case .freeLook:      return .init(x: 0.245, y: 0.48)
        case .speedUp:       return .init(x: 0.075, y: 0.66)
        case .speedDown:     return .init(x: 0.075, y: 0.80)
        case .leanLeft:      return .init(x: 0.245, y: 0.36)
        case .leanRight:     return .init(x: 0.320, y: 0.36)
        case .slowWalk:      return .init(x: 0.165, y: 0.51)
        case .inventoryTab:  return .init(x: 0.035, y: 0.96)
        case .mapToggle:     return .init(x: 0.120, y: 0.96)

        // Right side (ARK Mobile curved thumb cluster, clear of Hotbar slot 5 even on iPhone SE)
        case .fireRight:     return .init(x: 0.855, y: 0.67)
        case .ads:           return .init(x: 0.925, y: 0.48)
        case .interact:      return .init(x: 0.755, y: 0.55)
        case .reload:        return .init(x: 0.775, y: 0.39)
        case .combatMode:    return .init(x: 0.855, y: 0.34)
        case .viewToggle:    return .init(x: 0.930, y: 0.33)
        case .jump:          return .init(x: 0.920, y: 0.85)
        case .crouch:        return .init(x: 0.795, y: 0.85)
        case .prone:         return .init(x: 0.705, y: 0.85)
        case .holsterCancel: return .init(x: 0.620, y: 0.69)
        }
    }

    /// Outer-right-edge ARK Mobile cluster used in Clean Touch Mode so the entire center-right canvas
    /// (`x: 0.38..0.80`) stays 100% unobstructed for effortless 360° camera swiping!
    var arkCleanEdgePosition: ScumNormalizedPoint {
        switch self {
        case .ads:       return .init(x: 0.945, y: 0.44)
        case .fireRight: return .init(x: 0.915, y: 0.65)
        case .jump:      return .init(x: 0.945, y: 0.87)
        case .crouch:    return .init(x: 0.855, y: 0.87)
        case .interact:  return .init(x: 0.825, y: 0.56)
        case .reload:    return .init(x: 0.855, y: 0.36)
        default:         return defaultPosition
        }
    }

    var baseDiameter: CGFloat {
        switch self {
        case .fireRight: return 66
        case .fireLeft, .ads, .interact: return 52
        case .jump, .reload, .crouch, .inventoryTab, .mapToggle: return 44
        case .prone, .combatMode, .autoRun, .freeLook, .leanLeft, .leanRight: return 40
        case .speedUp, .speedDown, .viewToggle, .holsterCancel, .slowWalk: return 36
        }
    }

    var title: String {
        switch self {
        case .fireLeft: return "Bắn"
        case .fireRight: return "BẮN"
        case .ads: return "Ngắm"
        case .interact: return "F"
        case .reload: return "R"
        case .jump: return "Nhảy"
        case .crouch: return "C"
        case .prone: return "X"
        case .inventoryTab: return "Túi"
        case .mapToggle: return "Map"
        case .leanLeft: return "Q"
        case .leanRight: return "E"
        case .autoRun: return "Chạy"
        case .freeLook: return "Alt"
        case .speedUp: return "Tốc+"
        case .speedDown: return "Tốc-"
        case .combatMode: return "V"
        case .viewToggle: return "1P/3P"
        case .holsterCancel: return "H"
        case .slowWalk: return "Ctrl"
        }
    }

    var symbolName: String {
        switch self {
        case .fireLeft, .fireRight: return "scope"
        case .ads: return "viewfinder"
        case .interact: return "hand.tap.fill"
        case .reload: return "arrow.clockwise"
        case .jump: return "arrow.up"
        case .crouch: return "figure.fall"
        case .prone: return "bed.double.fill"
        case .inventoryTab: return "backpack.fill"
        case .mapToggle: return "map.fill"
        case .leanLeft: return "arrow.turn.up.left"
        case .leanRight: return "arrow.turn.up.right"
        case .autoRun: return "figure.run"
        case .freeLook: return "eye.fill"
        case .speedUp: return "plus"
        case .speedDown: return "minus"
        case .combatMode: return "shield.lefthalf.filled"
        case .viewToggle: return "camera.viewfinder"
        case .holsterCancel: return "xmark"
        case .slowWalk: return "tortoise.fill"
        }
    }

    var accentColor: UIColor {
        switch self {
        case .fireLeft, .fireRight: return UIColor(red: 0.96, green: 0.30, blue: 0.26, alpha: 1)
        case .ads: return UIColor(red: 0.98, green: 0.72, blue: 0.22, alpha: 1)
        case .interact: return UIColor(red: 0.20, green: 0.84, blue: 0.56, alpha: 1)
        case .inventoryTab: return UIColor(red: 0.98, green: 0.68, blue: 0.28, alpha: 1)
        case .mapToggle: return .systemCyan
        case .reload: return UIColor(red: 0.30, green: 0.72, blue: 0.98, alpha: 1)
        case .autoRun, .speedUp, .speedDown: return UIColor(red: 0.42, green: 0.88, blue: 0.62, alpha: 1)
        case .combatMode, .freeLook: return UIColor(red: 0.96, green: 0.62, blue: 0.24, alpha: 1)
        default: return UIColor(white: 0.92, alpha: 1)
        }
    }

    var allowsDragAim: Bool {
        switch self {
        case .fireRight, .fireLeft, .ads, .interact, .freeLook, .inventoryTab, .crouch, .jump: return true
        default: return false
        }
    }
}

enum ScumDrivingButtonID: String, CaseIterable, Identifiable {
    case steerLeft
    case steerRight
    case headlights
    case horn
    case gas
    case brakeReverse
    case handbrake
    case vehicleInventory
    case exitVehicle
    case cameraToggle

    var id: String { rawValue }

    var position: ScumNormalizedPoint {
        switch self {
        case .steerLeft:        return .init(x: 0.125, y: 0.73)
        case .steerRight:       return .init(x: 0.265, y: 0.73)
        case .headlights:       return .init(x: 0.125, y: 0.48)
        case .horn:             return .init(x: 0.245, y: 0.48)
        case .gas:              return .init(x: 0.885, y: 0.66)
        case .brakeReverse:     return .init(x: 0.755, y: 0.76)
        case .handbrake:        return .init(x: 0.765, y: 0.50)
        case .vehicleInventory: return .init(x: 0.640, y: 0.76)
        case .exitVehicle:      return .init(x: 0.885, y: 0.37)
        case .cameraToggle:     return .init(x: 0.780, y: 0.35)
        }
    }

    var baseDiameter: CGFloat {
        switch self {
        case .gas: return 68
        case .steerLeft, .steerRight: return 62
        case .brakeReverse: return 56
        case .handbrake, .exitVehicle: return 44
        case .headlights, .vehicleInventory: return 42
        case .horn: return 40
        case .cameraToggle: return 38
        }
    }

    var title: String {
        switch self {
        case .steerLeft: return "Trái"
        case .steerRight: return "Phải"
        case .headlights: return "Đèn"
        case .horn: return "Còi"
        case .gas: return "GA"
        case .brakeReverse: return "LÙI"
        case .handbrake: return "P.Tay"
        case .vehicleInventory: return "Túi"
        case .exitVehicle: return "Xuống"
        case .cameraToggle: return "1P/3P"
        }
    }

    var symbolName: String {
        switch self {
        case .steerLeft: return "arrowtriangle.left.fill"
        case .steerRight: return "arrowtriangle.right.fill"
        case .headlights: return "lightbulb.max.fill"
        case .horn: return "speaker.wave.2.fill"
        case .gas: return "chevron.up.2"
        case .brakeReverse: return "chevron.down.2"
        case .handbrake: return "exclamationmark.octagon.fill"
        case .vehicleInventory: return "backpack.fill"
        case .exitVehicle: return "rectangle.portrait.and.arrow.right"
        case .cameraToggle: return "camera.viewfinder"
        }
    }

    var accentColor: UIColor {
        switch self {
        case .gas: return UIColor(red: 0.22, green: 0.88, blue: 0.54, alpha: 1)
        case .brakeReverse: return UIColor(red: 0.96, green: 0.34, blue: 0.28, alpha: 1)
        case .handbrake: return UIColor(red: 0.98, green: 0.74, blue: 0.22, alpha: 1)
        case .exitVehicle: return UIColor(red: 0.30, green: 0.80, blue: 0.98, alpha: 1)
        case .vehicleInventory: return UIColor(red: 0.98, green: 0.68, blue: 0.28, alpha: 1)
        default: return UIColor(white: 0.92, alpha: 1)
        }
    }
}

enum ScumGyroMode: String, Codable, CaseIterable, Identifiable {
    case off
    case adsOnly
    case always

    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Tắt"
        case .adsOnly: return "Khi Ngắm"
        case .always: return "Luôn bật"
        }
    }
}

enum ScumAutoLockpickMode: String, Codable, CaseIterable, Identifiable {
    case aiGoldSolver
    case semiAutoFeatherSniper

    var id: String { rawValue }
    var label: String {
        switch self {
        case .aiGoldSolver: return "AI Tự Cậy (Vàng)"
        case .semiAutoFeatherSniper: return "Nhấp F + Tâm 0.2x"
        }
    }
}

// MARK: - SCUM 1.0 Building Loot Archetypes & 5x5 Sector Nearest-Loot GPS Database

enum ScumLootNeedCategory: String, Codable, CaseIterable, Identifiable {
    case policeEarlyGuns
    case militaryEndgame
    case medicalMeds
    case lockpickTools
    case vehiclePartsFuel
    case traderSafeZone
    case sniperHunting
    case highTierSpecial

    var id: String { rawValue }

    var label: String {
        switch self {
        case .policeEarlyGuns:  return "Súng & Đạn Dễ"
        case .militaryEndgame:  return "Súng Mạnh/NVG"
        case .medicalMeds:      return "Thuốc & Băng"
        case .lockpickTools:    return "Tua-vít Cậy Khóa"
        case .vehiclePartsFuel: return "Ắc-quy & Xăng"
        case .traderSafeZone:   return "Chợ An Toàn"
        case .sniperHunting:    return "Súng Ngắm/Săn"
        case .highTierSpecial:  return "Khu Đồ Hiếm"
        }
    }
}

struct ScumBuildingLootGuide: Identifiable {
    let id: String
    let icon: String
    let name: String
    let exteriorCue: String
    let stars: Int // 1..5 (1 = skip time-waster, 5 = must-loot!)
    let verdictTag: String
    let lootItems: String
    let dangerNote: String

    var matchingNeedCategory: ScumLootNeedCategory? {
        switch id {
        case "police":   return .policeEarlyGuns
        case "pharmacy": return .medicalMeds
        case "garage":   return .lockpickTools
        case "bunker":   return .militaryEndgame
        case "hunting":  return .sniperHunting
        default:         return nil
        }
    }

    var hasLockedContainers: Bool {
        id == "police" || id == "bunker"
    }
}

enum ScumMapOverlayFilter: String, CaseIterable, Identifiable, Codable {
    case all
    case policeGuns
    case military
    case medical
    case toolsVehicles
    case traders
    case hidden

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all:           return "Tất cả"
        case .policeGuns:    return "Súng CS"
        case .military:      return "Quân sự"
        case .medical:       return "Thuốc/BV"
        case .toolsVehicles: return "Gara/Xe"
        case .traders:       return "Chợ"
        case .hidden:        return "Ẩn chấm"
        }
    }

    var tint: Color {
        switch self {
        case .all:           return .white
        case .policeGuns:    return .orange
        case .military:      return .red
        case .medical:       return .pink
        case .toolsVehicles: return .cyan
        case .traders:       return .green
        case .hidden:        return .gray
        }
    }

    func matches(_ poi: ScumMapPOI) -> Bool {
        switch self {
        case .all:           return true
        case .policeGuns:    return poi.categories.contains(.policeEarlyGuns) || poi.categories.contains(.sniperHunting)
        case .military:      return poi.categories.contains(.militaryEndgame) || poi.categories.contains(.highTierSpecial)
        case .medical:       return poi.categories.contains(.medicalMeds)
        case .toolsVehicles: return poi.categories.contains(.lockpickTools) || poi.categories.contains(.vehiclePartsFuel)
        case .traders:       return poi.categories.contains(.traderSafeZone)
        case .hidden:        return false
        }
    }
}

struct ScumMapPOI: Identifiable, Equatable {
    let id: String
    let name: String
    let shortLabel: String
    let sector: String // e.g. "B4", "D4", "C0"
    let gridX: Double  // 0.0 (West col '4') ... 5.0 (East col '0')
    let gridY: Double  // 0.0 (North row 'D') ... 5.0 (South row 'Z')
    let categories: [ScumLootNeedCategory]
    let lootSummary: String
    let dangerHint: String

    init(
        id: String,
        name: String,
        shortLabel: String = "",
        sector: String,
        gridX: Double,
        gridY: Double,
        categories: [ScumLootNeedCategory],
        lootSummary: String,
        dangerHint: String
    ) {
        self.id = id
        self.name = name
        self.shortLabel = shortLabel.isEmpty ? sector : shortLabel
        self.sector = sector
        self.gridX = gridX
        self.gridY = gridY
        self.categories = categories
        self.lootSummary = lootSummary
        self.dangerHint = dangerHint
    }

    var mapDotColor: Color {
        if categories.contains(.traderSafeZone) { return .green }
        if categories.contains(.militaryEndgame) || categories.contains(.highTierSpecial) { return .red }
        if categories.contains(.policeEarlyGuns) { return .orange }
        if categories.contains(.medicalMeds) { return .pink }
        if categories.contains(.sniperHunting) { return .yellow }
        return .cyan
    }
}

struct ScumLootRouteResult: Identifiable, Equatable {
    var id: String { poi.id }
    let poi: ScumMapPOI
    let distanceKm: Double
    let bearingDegrees: Int
    let compassLabel: String
    let arrowSymbol: String
}

enum ScumLootIntelligenceDB {
    static let rowLabels = ["D", "C", "B", "A", "Z"]
    static let colLabels = ["4", "3", "2", "1", "0"] // SCUM West -> East ordering!
    static let kmPerSector = 3.04 // 15.2 km x 15.2 km across 5x5 sectors

    static func sectorCenter(for sector: String) -> (x: Double, y: Double)? {
        let chars = Array(sector.uppercased())
        guard chars.count == 2,
              let rIdx = rowLabels.firstIndex(of: String(chars[0])),
              let cIdx = colLabels.firstIndex(of: String(chars[1])) else {
            return nil
        }
        return (Double(cIdx) + 0.5, Double(rIdx) + 0.5)
    }

    static func sectorCode(forGridX gx: Double, gridY gy: Double) -> String {
        let cIdx = min(max(Int(gx.rounded(.down)), 0), colLabels.count - 1)
        let rIdx = min(max(Int(gy.rounded(.down)), 0), rowLabels.count - 1)
        return "\(rowLabels[rIdx])\(colLabels[cIdx])"
    }

    static func formattedDistance(_ km: Double) -> String {
        if km < 1.0 {
            let meters = max(10, Int((km * 1000.0 / 10.0).rounded()) * 10)
            return "\(meters) m"
        }
        return String(format: "%.2f km", km)
    }

    static func formattedETA(distanceKm: Double, speedMps: Double) -> String {
        let effSpeed = max(1.5, speedMps)
        let totalSec = max(5, Int(((distanceKm * 1000.0) / effSpeed).rounded()))
        if totalSec < 60 {
            return "~\(totalSec)s"
        }
        let mins = totalSec / 60
        let secs = totalSec % 60
        return secs >= 10 ? "~\(mins)p \(secs)s" : "~\(mins)p"
    }

    static func matchingBuildingGuide(for poi: ScumMapPOI) -> ScumBuildingLootGuide? {
        let guideId: String?
        if poi.id.hasPrefix("police_") {
            guideId = "police"
        } else if poi.id.hasPrefix("hospital_") || poi.id.hasPrefix("sanitarium_") || poi.id.hasPrefix("med_") {
            guideId = "pharmacy"
        } else if poi.id.hasPrefix("scrapyard_") || poi.id.hasPrefix("trainyard_") || poi.id.hasPrefix("quarry_")
            || poi.id.hasPrefix("sawmill_") || poi.id.hasPrefix("garage_") || poi.id.hasPrefix("port_") {
            guideId = "garage"
        } else if poi.id.hasPrefix("airfield_") || poi.id.hasPrefix("naval_") || poi.id.hasPrefix("zeljava_")
            || poi.id.hasPrefix("prison_") || poi.id.hasPrefix("torpedo_") || poi.id.hasPrefix("bunker_") {
            guideId = "bunker"
        } else if poi.id.hasPrefix("shooting_") || poi.id.hasPrefix("castle_") {
            guideId = "hunting"
        } else {
            guideId = nil
        }
        guard let guideId else { return nil }
        return buildingGuides.first { $0.id == guideId }
    }

    static func compassDirection(for deg: Int) -> (arrow: String, name: String) {
        let normalized = ((deg % 360) + 360) % 360
        switch normalized {
        case 338...359, 0..<23:  return ("B", "Bắc")
        case 23..<68:            return ("ĐB", "Đông-Bắc")
        case 68..<113:           return ("Đ", "Đông")
        case 113..<158:          return ("ĐN", "Đông-Nam")
        case 158..<203:          return ("N", "Nam")
        case 203..<248:          return ("TN", "Tây-Nam")
        case 248..<293:          return ("T", "Tây")
        default:                 return ("TB", "Tây-Bắc")
        }
    }

    static func route(fromGridX gx: Double, gridY gy: Double, to poi: ScumMapPOI) -> ScumLootRouteResult {
        let dx = poi.gridX - gx
        let dy = poi.gridY - gy
        let distKm = hypot(dx, dy) * kmPerSector
        // 0° = North (dy < 0), 90° = East (dx > 0), 180° = South (dy > 0), 270° = West (dx < 0)
        let rad = atan2(dx, -dy)
        var deg = Int((rad * 180.0 / .pi).rounded()) % 360
        if deg < 0 { deg += 360 }
        let dir = compassDirection(for: deg)
        return ScumLootRouteResult(
            poi: poi,
            distanceKm: distKm,
            bearingDegrees: deg,
            compassLabel: dir.name,
            arrowSymbol: dir.arrow
        )
    }

    static func route(fromSector sector: String, to poi: ScumMapPOI) -> ScumLootRouteResult {
        let origin = sectorCenter(for: sector) ?? (2.5, 2.5)
        return route(fromGridX: origin.x, gridY: origin.y, to: poi)
    }

    static func nearestPOIs(fromGridX gx: Double, gridY gy: Double, category: ScumLootNeedCategory, limit: Int = 5) -> [ScumLootRouteResult] {
        let candidates = pois.filter { $0.categories.contains(category) }
        let scored = candidates.map { route(fromGridX: gx, gridY: gy, to: $0) }
        return Array(scored.sorted { $0.distanceKm < $1.distanceKm }.prefix(limit))
    }

    static func nearestPOIs(fromSector sector: String, category: ScumLootNeedCategory, limit: Int = 5) -> [ScumLootRouteResult] {
        let origin = sectorCenter(for: sector) ?? (2.5, 2.5)
        return nearestPOIs(fromGridX: origin.x, gridY: origin.y, category: category, limit: limit)
    }

    static let buildingGuides: [ScumBuildingLootGuide] = [
        ScumBuildingLootGuide(
            id: "police",
            icon: "",
            name: "Đồn Cảnh Sát (Police Station)",
            exteriorCue: "Tòa nhà 2 tầng sơn trắng-xanh, biển POLICE / cờ trước sảnh giữa thị trấn",
            stars: 5,
            verdictTag: "VÀO NGAY • ĐỒ NGON DỄ LẤY",
            lootItems: "Súng lục M9 / Block21, Shotgun SDASS, MP5, Áo giáp Cảnh sát, Bao súng, Đạn 9mm & 12G, Thẻ Keycard",
            dangerNote: "Không có Robot Mech! Có nhiều tủ sắt khóa → Bấm nút Cậy để AI mở tự động."
        ),
        ScumBuildingLootGuide(
            id: "pharmacy",
            icon: "",
            name: "Hiệu Thuốc & Bệnh Viện (Ljekarna / Hospital)",
            exteriorCue: "Biển chữ thập xanh lá 'LJEKARNA' ở tầng trệt phố lớn hoặc tòa trắng nhiều cửa kính",
            stars: 5,
            verdictTag: "VÀO NGAY KHI CẦN MÁU/THUỐC",
            lootItems: "Kháng sinh (Antibiotics), Giảm đau (Painkillers), Băng ép cầm máu (Pressure Dressing), Vitamin, Cồn y tế",
            dangerNote: "Đông Puppet y tá bên trong hành lang hẹp — đi nhẹ (Ctrl) hoặc đóng cửa từng phòng."
        ),
        ScumBuildingLootGuide(
            id: "garage",
            icon: "",
            name: "Gara / Trạm Xăng INA / Xưởng Cơ Khí",
            exteriorCue: "Nhà kho cửa cuốn sắt xám, mái tôn, cây xăng đỏ-trắng hoặc bãi xe cũ",
            stars: 5,
            verdictTag: "BẮT BUỘC VÀO LẤY TUA-VÍT & ĐỒ XE",
            lootItems: "Tua-vít đỏ/vàng (Screwdriver cậy khóa Vàng!), Kẹp tóc (Bobby Pin), Bình Ắc-quy xe, Lốp xe, Kích nâng, Bình xăng",
            dangerNote: "Ít Puppet, loot cực nhanh trên kệ sắt & bàn nguội!"
        ),
        ScumBuildingLootGuide(
            id: "bunker",
            icon: "",
            name: "Hầm Bunker Quân Sự / Doanh Trại Lều Xanh",
            exteriorCue: "Cổng bê tông ngầm trong rừng/núi, hàng rào kẽm gai, tháp canh quân đội",
            stars: 5,
            verdictTag: "ĐỒ MẠNH NHẤT GAME",
            lootItems: "AK-47, M16, MK18, SVD, Kính nhìn đêm NVG, Balo Quân đội lớn, Giáp nặng, Lựu đạn, Đạn 5.56 / 7.62",
            dangerNote: "Có Robot Mech tuần tra bên ngoài & Puppet cảm tử nổ (Beeper) dưới hầm!"
        ),
        ScumBuildingLootGuide(
            id: "hunting",
            icon: "",
            name: "Chòi Săn Gỗ / Tiệm Súng (Hunting Stand / Gun Shop)",
            exteriorCue: "Chòi gỗ cao 4 chân ven bìa rừng hoặc tiệm biển Súng ở thành phố lớn",
            stars: 4,
            verdictTag: "RẤT ĐÁNG GHÉ (10 GIÂY LÀ XONG)",
            lootItems: "Súng săn bắn tỉa Hunter 85 / Kar98 / M1 Garand, Ống ngắm xa, Đạn .308 / 7.92, Quần áo ngụy trang",
            dangerNote: "Chòi săn leo cầu thang lên nhìn ngay dưới sàn gỗ — không tốn thời gian lục tủ!"
        ),
        ScumBuildingLootGuide(
            id: "supermarket",
            icon: "",
            name: "Siêu Thị / Tạp Hóa (Market / Tisak)",
            exteriorCue: "Cửa kính rộng chữ MARKET / TRGOVINA hoặc sạp báo đỏ ở ngã tư làng",
            stars: 3,
            verdictTag: "CHỈ VÀO KHI ĐÓI / KHÁT",
            lootItems: "Đồ hộp, Nước ngọt, Gạo, Chocolate, Bình đựng nước, Bật lửa, Dao bếp, Balo học sinh nhỏ",
            dangerNote: "0% có súng quân sự hay phụ tùng xe."
        ),
        ScumBuildingLootGuide(
            id: "construction",
            icon: "",
            name: "Công Trường Xây Dựng / Xưởng Gỗ",
            exteriorCue: "Nhà gạch xây dở giàn giáo, đống gỗ xẻ, xe trộn bê tông",
            stars: 2,
            verdictTag: "CHỈ VÀO KHI XÂY BASE",
            lootItems: "Đinh, Hộp dụng cụ (Toolbox), Rìu chặt cây, Cưa tay, Dây thép, Xi măng, Búa",
            dangerNote: "Không có thức ăn, thuốc hay súng đạn."
        ),
        ScumBuildingLootGuide(
            id: "village_house",
            icon: "",
            name: "Nhà Dân Mái Ngói Đỏ / Nhà Gỗ Thường (80% làng)",
            exteriorCue: "Nhà ở 1–2 tầng mái ngói cam/đỏ bình thường có vườn nhỏ",
            stars: 1,
            verdictTag: "BỎ QUA — TỐN THỜI GIAN!",
            lootItems: "Chỉ có quần áo rách (xé giẻ), kim chỉ, 1–2 ghim lẻ, đồ ăn thiu trong bếp, rất hiếm súng lục rỉ",
            dangerNote: "Lục 5–6 phòng ngủ mất 4 phút mà 95% tay trắng! Chỉ vào căn đầu tiên lúc mới hồi sinh để lấy dao/áo."
        ),
        ScumBuildingLootGuide(
            id: "church",
            icon: "",
            name: "Nhà Thờ & Nghĩa Trang Làng",
            exteriorCue: "Tháp chuông đá cao giữa đồi hoặc nghĩa trang quanh làng",
            stars: 1,
            verdictTag: "BỎ QUA (TRỪ ĐỈNH THÁP CHUÔNG)",
            lootItems: "Tầng trệt trống rỗng 99%; trên đỉnh tháp chuông đôi khi spawn 1 khẩu súng săn cũ",
            dangerNote: "Rất đông Puppet tụ tập quanh sân nhà thờ."
        )
    ]

    static let pois: [ScumMapPOI] = [
        // Trader Safe Zones (4/4 Official Outposts — calibrated directly against live SCUM Map M!)
        ScumMapPOI(id: "trader_b4", name: "Chợ An Toàn Outpost B4 (Đảo Preko)", shortLabel: "Chợ B4", sector: "B4", gridX: 0.17, gridY: 2.77,
                   categories: [.traderSafeZone, .vehiclePartsFuel, .medicalMeds],
                   lootSummary: "Mua bán Súng, Đạn, Xe hơi, Thuốc, Tua-vít • Có ATM & Bác sĩ",
                   dangerHint: "KHU AN TOÀN 100% (Không Puppet, Không PvP)"),
        ScumMapPOI(id: "trader_c2", name: "Chợ An Toàn Outpost C2 (Trung Tâm Bắc)", shortLabel: "Chợ C2", sector: "C2", gridX: 2.51, gridY: 1.12,
                   categories: [.traderSafeZone, .vehiclePartsFuel, .medicalMeds],
                   lootSummary: "Mua bán Súng quân sự, Giáp, Xe máy/Ô tô, Nhu yếu phẩm",
                   dangerHint: "KHU AN TOÀN 100% (Không Puppet, Không PvP)"),
        ScumMapPOI(id: "trader_a0", name: "Chợ An Toàn Outpost A0 (Đông Nam)", shortLabel: "Chợ A0", sector: "A0", gridX: 4.02, gridY: 3.85,
                   categories: [.traderSafeZone, .vehiclePartsFuel, .medicalMeds],
                   lootSummary: "Mua bán Vũ khí, Xe, Thuyền ca-nô, Xăng & Thuốc y tế",
                   dangerHint: "KHU AN TOÀN 100% (Không Puppet, Không PvP)"),
        ScumMapPOI(id: "trader_z3", name: "Chợ An Toàn Outpost Z3 (Bờ Biển Nam)", shortLabel: "Chợ Z3", sector: "Z3", gridX: 2.02, gridY: 4.24,
                   categories: [.traderSafeZone, .vehiclePartsFuel],
                   lootSummary: "Mua bán Súng, Thuyền, Đồ câu/lặn, Phụ tùng xe",
                   dangerHint: "KHU AN TOÀN 100% (Không Puppet, Không PvP)"),

        // Police Stations (Best low-risk Gun & Ammo spots across all regions!)
        ScumMapPOI(id: "police_samobor_d4", name: "Đồn Cảnh Sát & Tiệm Súng TP. Samobor", shortLabel: "CS Samobor", sector: "D4", gridX: 0.96, gridY: 0.78,
                   categories: [.policeEarlyGuns, .sniperHunting],
                   lootSummary: "Nhiều tủ súng: MP5, Shotgun, M9, Block21, Giáp CS, Ống ngắm",
                   dangerHint: "Không Mech • Đông Puppet đô thị (Dùng Cậy mở tủ súng)"),
        ScumMapPOI(id: "police_preko_b4", name: "Đồn Cảnh Sát Thị Trấn Preko", shortLabel: "CS Preko", sector: "B4", gridX: 0.45, gridY: 2.42,
                   categories: [.policeEarlyGuns],
                   lootSummary: "M9, Shotgun SDASS, MP5, Áo giáp Cảnh sát, Đạn 9mm/12G",
                   dangerHint: "Không Mech • Ngay sát Chợ Outpost B4 rất tiện bán đồ!"),
        ScumMapPOI(id: "police_sinj_b2", name: "Đồn Cảnh Sát Thị Trấn Nam Sân Bay", shortLabel: "CS B2", sector: "B2", gridX: 2.25, gridY: 2.72,
                   categories: [.policeEarlyGuns],
                   lootSummary: "Súng lục, Shotgun, MP5, Giáp chống đạn CS, Balo",
                   dangerHint: "Không Mech • Dễ vào cho người mới"),
        ScumMapPOI(id: "police_c3", name: "Đồn Cảnh Sát Thị Trấn Novigrad (C3)", shortLabel: "CS C3", sector: "C3", gridX: 1.45, gridY: 1.55,
                   categories: [.policeEarlyGuns],
                   lootSummary: "Tủ khóa Sắt/Bạc chứa MP5, Súng ngắn, Đạn 9mm, Giáp CS",
                   dangerHint: "Không Mech • Đem theo Tua-vít + bấm Cậy"),
        ScumMapPOI(id: "police_d2", name: "Đồn Cảnh Sát Thị Trấn Vùng Tuyết (D2)", shortLabel: "CS D2", sector: "D2", gridX: 2.40, gridY: 0.58,
                   categories: [.policeEarlyGuns],
                   lootSummary: "Súng ngắn, Shotgun, Áo khoác ấm chống lạnh, Đạn",
                   dangerHint: "Trời lạnh — nhớ mặc áo ấm"),
        ScumMapPOI(id: "police_a1", name: "Đồn Cảnh Sát Thị Trấn Blato (A1)", shortLabel: "CS A1", sector: "A1", gridX: 3.45, gridY: 3.38,
                   categories: [.policeEarlyGuns],
                   lootSummary: "Shotgun, M9, MP5, Đạn 9mm/12G, Bao súng",
                   dangerHint: "Không Mech • Khu vực yên tĩnh ít người"),
        ScumMapPOI(id: "police_z4", name: "Đồn Cảnh Sát Thị Trấn Tisno (Z4)", shortLabel: "CS Z4", sector: "Z4", gridX: 0.62, gridY: 4.32,
                   categories: [.policeEarlyGuns],
                   lootSummary: "Súng lục, Shotgun, Giáp CS, Đạn 9mm/12G",
                   dangerHint: "Không Mech • Bờ biển ấm áp, dễ loot"),
        ScumMapPOI(id: "police_c0", name: "Đồn CS Thành Phố Bỏ Hoang (C0)", shortLabel: "TP C0", sector: "C0", gridX: 4.76, gridY: 1.56,
                   categories: [.policeEarlyGuns, .highTierSpecial],
                   lootSummary: "Rất nhiều tủ súng CS, Đạn, Giáp, Thẻ Keycard",
                   dangerHint: "Rìa vùng phóng xạ nhẹ — kiểm tra chỉ số bức xạ"),

        // Medical / Hospitals / Pharmacies
        ScumMapPOI(id: "hospital_b0", name: "Bệnh Viện Trung Ương Khu Đông (Hospital)", shortLabel: "BV Đông", sector: "B0", gridX: 4.35, gridY: 2.38,
                   categories: [.medicalMeds],
                   lootSummary: "Kho thuốc lớn nhất Đông đảo: Kháng sinh, Giảm đau, Băng cầm máu",
                   dangerHint: "Không Mech • Ngay cạnh Bãi Phế Liệu B0"),
        ScumMapPOI(id: "sanitarium_c4", name: "Viện Điều Dưỡng Klenovnik (Sanitarium)", shortLabel: "BV C4", sector: "C4", gridX: 0.54, gridY: 1.18,
                   categories: [.medicalMeds],
                   lootSummary: "Cực nhiều Kháng sinh, Băng ép tiệt trùng, Vitamin, Thuốc phẫu thuật",
                   dangerHint: "Không Mech • Tòa nhà rộng nhiều Puppet y tá"),
        ScumMapPOI(id: "med_samobor_d4", name: "Chuỗi Hiệu Thuốc Ljekarna TP. Samobor", shortLabel: "Thuốc D4", sector: "D4", gridX: 0.84, gridY: 0.66,
                   categories: [.medicalMeds],
                   lootSummary: "Nhiều hiệu thuốc tầng trệt: Giảm đau, Kháng sinh, Băng gạc",
                   dangerHint: "Khu đông người chơi PvP"),
        ScumMapPOI(id: "med_prison_c2", name: "Trạm Xá Nhà Tù & Thị Trấn C2", shortLabel: "Y tế C2", sector: "C2", gridX: 2.38, gridY: 1.68,
                   categories: [.medicalMeds],
                   lootSummary: "Túi sơ cứu quân y AFAK, Băng cầm máu, Thuốc giảm đau",
                   dangerHint: "Có Puppet lính gác xung quanh"),
        ScumMapPOI(id: "med_z3", name: "Phòng Khám & Hiệu Thuốc Bờ Nam (Z3)", shortLabel: "Thuốc Z3", sector: "Z3", gridX: 1.48, gridY: 4.28,
                   categories: [.medicalMeds],
                   lootSummary: "Kháng sinh, Thuốc giảm đau, Cồn sát trùng, Băng gạc",
                   dangerHint: "Không Mech • Gần Chợ Z3"),

        // Lockpick Screwdrivers & Vehicle Parts / Fuel
        ScumMapPOI(id: "scrapyard_b0", name: "Bãi Phế Liệu Khổng Lồ (Scrapyard B0)", shortLabel: "Phế liệu B0", sector: "B0", gridX: 4.60, gridY: 2.66,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Số 1 về Tua-vít cậy khóa Vàng, Ắc-quy ô tô, Lốp xe, Kích nâng, Sắt!",
                   dangerHint: "Không Mech • Ít Puppet, gom đầy balo Tua-vít cực nhanh!"),
        ScumMapPOI(id: "trainyard_b1", name: "Ga Tàu Hỏa & Kho Xưởng (Trainyard B1)", shortLabel: "Ga tàu B1", sector: "B1", gridX: 3.45, gridY: 2.48,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Rất nhiều Tua-vít đỏ/vàng, Hộp đồ nghề, Ắc-quy xe, Bình xăng",
                   dangerHint: "Không Mech (khu kho ngoài) • Kệ sắt cực giàu đồ nghề"),
        ScumMapPOI(id: "quarry_b3", name: "Mỏ Đá & Xưởng Cơ Khí Trung Tâm (Quarry)", shortLabel: "Mỏ đá B3", sector: "B3", gridX: 1.72, gridY: 2.55,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Tua-vít, Kìm cắt kẽm, Ắc-quy, Bộ sửa xe, Bình xăng",
                   dangerHint: "Không Mech • Nằm ngay giữa bản đồ dễ ghé"),
        ScumMapPOI(id: "sawmill_c3", name: "Xưởng Cưa & Trạm Xăng INA (C3)", shortLabel: "Xưởng C3", sector: "C3", gridX: 1.65, gridY: 1.32,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Bơm xăng trực tiếp, Bình xăng, Tua-vít, Cưa máy, Phụ tùng xe",
                   dangerHint: "Không Mech • Có cây xăng nạp đầy bình"),
        ScumMapPOI(id: "garage_samobor_d4", name: "Khu Gara & Trạm Xăng Nam Samobor", shortLabel: "Gara D4", sector: "D4", gridX: 0.72, gridY: 0.90,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Nhiều Gara nối tiếp: Lốp xe, Ắc-quy, Tua-vít, Xăng",
                   dangerHint: "Không Mech • Hay có xác xe hơi spawn sẵn"),
        ScumMapPOI(id: "port_workshop_a4", name: "Xưởng Đóng Tàu & Trạm Xăng Tây Nam", shortLabel: "Xưởng A4", sector: "A4", gridX: 0.62, gridY: 3.35,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Tua-vít, Hộp dụng cụ, Bình xăng, Phụ tùng xe/thuyền",
                   dangerHint: "Khu dân sự phía trên Cảng — tránh đi nhầm xuống Cảng Mech"),
        ScumMapPOI(id: "garage_z2", name: "Trạm Xăng & Xưởng Cơ Khí Biển Nam (Z2)", shortLabel: "Xăng Z2", sector: "Z2", gridX: 2.68, gridY: 4.30,
                   categories: [.lockpickTools, .vehiclePartsFuel],
                   lootSummary: "Cây xăng hoạt động, Bình xăng, Tua-vít, Ắc-quy",
                   dangerHint: "Không Mech"),

        // Military Endgame Guns, Armor, NVG & Hunting Snipers
        ScumMapPOI(id: "airfield_b2", name: "Sân Bay Quân Sự Trung Tâm (Airfield B2)", shortLabel: "Sân bay", sector: "B2", gridX: 2.86, gridY: 2.15,
                   categories: [.militaryEndgame, .sniperHunting],
                   lootSummary: "AK-47, M16, MK18, Balo Quân đội to, Giáp nặng, Kính đêm NVG",
                   dangerHint: "CÓ ROBOT MECH TUẦN TRA — Nấp bụi cỏ chờ Mech quay lưng!"),
        ScumMapPOI(id: "naval_a4", name: "Cảng Hải Quân & Tàu Ngầm (Naval Base A4)", shortLabel: "Hải quân", sector: "A4", gridX: 0.38, gridY: 3.78,
                   categories: [.militaryEndgame, .highTierSpecial],
                   lootSummary: "Đồ Quân sự cấp cao nhất: SVD, AKM, NVG, Giáp đặc nhiệm, C4",
                   dangerHint: "ĐÔNG ROBOT MECH — Dùng AI Vàng mở kho súng ngầm!"),
        ScumMapPOI(id: "zeljava_d4", name: "Căn Cứ Sân Bay Ngầm Núi Tuyết (D4)", shortLabel: "Sân ngầm D4", sector: "D4", gridX: 0.36, gridY: 0.24,
                   categories: [.militaryEndgame],
                   lootSummary: "Kho súng đường hầm: M16, AK, Ống ngắm, Giáp nặng, NVG",
                   dangerHint: "Có Robot Mech & trời rất lạnh"),
        ScumMapPOI(id: "prison_c2", name: "Nhà Tù Kiên Cố (Prison C2)", shortLabel: "Nhà tù C2", sector: "C2", gridX: 2.18, gridY: 2.60,
                   categories: [.militaryEndgame, .policeEarlyGuns],
                   lootSummary: "Kho vũ khí lớn tầng trên: AK, Shotgun, MP5, Giáp chống đạn, Đạn đầy tủ",
                   dangerHint: "Ít/Không Mech vào thẳng nhà chính • Rất giàu đạn!"),
        ScumMapPOI(id: "torpedo_z2", name: "Nhà Máy Ngư Lôi Biển Nam (Torpedo Z2)", shortLabel: "Ngư lôi Z2", sector: "Z2", gridX: 1.24, gridY: 3.45,
                   categories: [.militaryEndgame, .lockpickTools, .highTierSpecial],
                   lootSummary: "Kho súng quân đội + Cực nhiều Tua-vít cậy khóa + Giáp nặng",
                   dangerHint: "Có Robot Mech canh sân ngoài"),
        ScumMapPOI(id: "bunker_d2", name: "Bunker Nghiên Cứu Quân Sự (D2)", shortLabel: "Bunker D1", sector: "D1", gridX: 3.55, gridY: 0.62,
                   categories: [.militaryEndgame],
                   lootSummary: "Tủ khóa Vàng/Bạc chứa Súng trường, NVG, Balo to, Thuốc quân y",
                   dangerHint: "Có Mech ngoài cổng & Puppet nổ Beeper"),
        ScumMapPOI(id: "bunker_a1", name: "Hầm Bunker Bỏ Hoang (Abandoned A1)", shortLabel: "Bunker A1", sector: "A1", gridX: 3.16, gridY: 3.56,
                   categories: [.militaryEndgame, .highTierSpecial],
                   lootSummary: "Kho súng đặc nhiệm khóa Vàng, Linh kiện Int, Súng hiếm",
                   dangerHint: "Có quái vật Razor & Brenner đánh lén trong bóng tối!"),
        ScumMapPOI(id: "shooting_range_c3", name: "Trường Bắn & Trại Săn (Shooting Range)", shortLabel: "Trường bắn", sector: "C3", gridX: 1.28, gridY: 1.88,
                   categories: [.sniperHunting, .policeEarlyGuns],
                   lootSummary: "Súng bắn tỉa Kar98 / Hunter 85 / M1 Garand, Ống ngắm xa, Nhiều đạn",
                   dangerHint: "KHÔNG CÓ ROBOT MECH — Đi lẻ kiếm súng ngắm cực sướng!"),
        ScumMapPOI(id: "castle_b3", name: "Pháo Đài Cổ & Chòi Săn (Castle B3)", shortLabel: "Pháo đài B3", sector: "B3", gridX: 1.18, gridY: 2.15,
                   categories: [.sniperHunting],
                   lootSummary: "Súng săn, Cung tên, Ống ngắm, Quần áo ngụy trang rừng",
                   dangerHint: "Không Mech • View cao dễ quan sát"),
        ScumMapPOI(id: "nuclear_c0", name: "Nhà Máy Điện Hạt Nhân (Nuclear C0)", shortLabel: "Hạt nhân", sector: "C0", gridX: 4.35, gridY: 1.32,
                   categories: [.highTierSpecial],
                   lootSummary: "Thùng Uranium giá cực đắt, Đồ bảo hộ Hazmat, Súng hiếm",
                   dangerHint: "PHÓNG XẠ CHẾT NGƯỜI — Bắt buộc mặc bộ Hazmat kín!")
    ]
}

enum ScumArkControlPreset: String, CaseIterable, Identifiable {
    case arkBalanced
    case fastPvP
    case precisionAim

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arkBalanced: return "ARK Chuẩn"
        case .fastPvP: return "PvP Nhanh"
        case .precisionAim: return "Ngắm Chuẩn"
        }
    }

    var subtitle: String {
        switch self {
        case .arkBalanced: return "1.65x • Trượt mượt"
        case .fastPvP: return "2.35x • Xoay cực lẹ"
        case .precisionAim: return "1.15x • Khóa tâm"
        }
    }
}

struct ScumArkSettings: Codable, Equatable {
    var fpsSensitivity: Double = 1.65
    var verticalLookRatio: Double = 0.56
    var arkInertiaStrength: Double = 1.0
    var leftStickZoneWidth: Double = 0.38
    var holdActionDelaySec: Double = 0.30
    var directHoldDeadzonePt: Double = 9.5
    var directRightClickHoldSec: Double = 0.48
    var autoExitInventoryVision: Bool = true
    var mouseSensitivity: Double = 1.90
    var notchSafeFullScreen: Bool = true
    var cleanMinimalHud: Bool = true
    var directFingerLoot: Bool = true
    var directTouchScale: Double = 1.0
    var autoLockpickMode: ScumAutoLockpickMode = .aiGoldSolver
    var lockpickArcMickeys: Int = 480
    var autoLockpickRetryLoop: Bool = false
    var currentMapSector: String = "B2"
    var preferredLootNeed: ScumLootNeedCategory = .policeEarlyGuns
    var showLootCompassBar: Bool = true
    var invertY: Bool = false
    var hudOpacity: Double = 0.30
    var buttonScale: Double = 0.88
    var floatingLeftStick: Bool = true
    var joystickAutoSprint: Bool = true
    var arkCameraInertia: Bool = true
    var rightTapAttack: Bool = false
    var adsToggleMode: Bool = false
    var leanToggleMode: Bool = true
    var autoMouseOnTab: Bool = true
    var fullTenSlotHotbar: Bool = false
    var showSecondaryLeftButtons: Bool = false
    var gyroMode: ScumGyroMode = .off
    var gyroSensitivity: Double = 1.0
    var customPositions: [String: ScumNormalizedPoint] = [:]

    // SCUM VIP Cloud Hack Settings (Vision ESP/Aimbot, 60Hz No-Recoil, Rapid-Fire, Night Vision GPU, 4x/8x Scope)
    var hackEspEnabled: Bool = false
    var hackAimbotEnabled: Bool = false
    var hackAimbotActivation: ScumAimbotActivationMode = .adsOrFire
    var hackAimbotBone: ScumAimbotBone = .head
    var hackAimbotFovPt: Double = 85.0
    var hackAimbotStrength: Double = 0.65
    var hackTriggerbotEnabled: Bool = false
    var hackTriggerbotRequireAds: Bool = true
    var hackNoRecoilEnabled: Bool = false
    var hackRecoilWeapon: ScumRecoilWeaponPreset = .ak47
    var hackNoRecoilVertical: Double = 7.5
    var hackNoRecoilHorizontal: Double = 0.6
    var hackRapidFireEnabled: Bool = false
    var hackVisualMode: ScumVisualHackMode = .off
    var hackNightVisionIntensity: Double = 0.80
    var hackCrosshairStyle: ScumLaserCrosshairStyle = .off
    var hackDigitalScopeMode: ScumDigitalScopeMode = .off
    var hackAutoSpamFEnabled: Bool = false
    var hackFullScreenEnemyTracer: Bool = false
    var hackLootItemEspEnabled: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fpsSensitivity = try c.decodeIfPresent(Double.self, forKey: .fpsSensitivity) ?? 1.65
        verticalLookRatio = try c.decodeIfPresent(Double.self, forKey: .verticalLookRatio) ?? 0.56
        arkInertiaStrength = try c.decodeIfPresent(Double.self, forKey: .arkInertiaStrength) ?? 1.0
        leftStickZoneWidth = try c.decodeIfPresent(Double.self, forKey: .leftStickZoneWidth) ?? 0.38
        holdActionDelaySec = try c.decodeIfPresent(Double.self, forKey: .holdActionDelaySec) ?? 0.30
        directHoldDeadzonePt = try c.decodeIfPresent(Double.self, forKey: .directHoldDeadzonePt) ?? 9.5
        directRightClickHoldSec = try c.decodeIfPresent(Double.self, forKey: .directRightClickHoldSec) ?? 0.48
        autoExitInventoryVision = try c.decodeIfPresent(Bool.self, forKey: .autoExitInventoryVision) ?? true
        mouseSensitivity = try c.decodeIfPresent(Double.self, forKey: .mouseSensitivity) ?? 1.90
        notchSafeFullScreen = try c.decodeIfPresent(Bool.self, forKey: .notchSafeFullScreen) ?? true
        cleanMinimalHud = try c.decodeIfPresent(Bool.self, forKey: .cleanMinimalHud) ?? true
        directFingerLoot = try c.decodeIfPresent(Bool.self, forKey: .directFingerLoot) ?? true
        directTouchScale = try c.decodeIfPresent(Double.self, forKey: .directTouchScale) ?? 1.0
        autoLockpickMode = try c.decodeIfPresent(ScumAutoLockpickMode.self, forKey: .autoLockpickMode) ?? .aiGoldSolver
        lockpickArcMickeys = try c.decodeIfPresent(Int.self, forKey: .lockpickArcMickeys) ?? 480
        autoLockpickRetryLoop = try c.decodeIfPresent(Bool.self, forKey: .autoLockpickRetryLoop) ?? false
        currentMapSector = try c.decodeIfPresent(String.self, forKey: .currentMapSector) ?? "B2"
        preferredLootNeed = try c.decodeIfPresent(ScumLootNeedCategory.self, forKey: .preferredLootNeed) ?? .policeEarlyGuns
        showLootCompassBar = try c.decodeIfPresent(Bool.self, forKey: .showLootCompassBar) ?? true
        invertY = try c.decodeIfPresent(Bool.self, forKey: .invertY) ?? false
        hudOpacity = try c.decodeIfPresent(Double.self, forKey: .hudOpacity) ?? 0.30
        buttonScale = try c.decodeIfPresent(Double.self, forKey: .buttonScale) ?? 0.88
        floatingLeftStick = try c.decodeIfPresent(Bool.self, forKey: .floatingLeftStick) ?? true
        joystickAutoSprint = try c.decodeIfPresent(Bool.self, forKey: .joystickAutoSprint) ?? true
        arkCameraInertia = try c.decodeIfPresent(Bool.self, forKey: .arkCameraInertia) ?? true
        rightTapAttack = try c.decodeIfPresent(Bool.self, forKey: .rightTapAttack) ?? false
        adsToggleMode = try c.decodeIfPresent(Bool.self, forKey: .adsToggleMode) ?? false
        leanToggleMode = try c.decodeIfPresent(Bool.self, forKey: .leanToggleMode) ?? true
        autoMouseOnTab = try c.decodeIfPresent(Bool.self, forKey: .autoMouseOnTab) ?? true
        fullTenSlotHotbar = try c.decodeIfPresent(Bool.self, forKey: .fullTenSlotHotbar) ?? false
        showSecondaryLeftButtons = try c.decodeIfPresent(Bool.self, forKey: .showSecondaryLeftButtons) ?? false
        gyroMode = try c.decodeIfPresent(ScumGyroMode.self, forKey: .gyroMode) ?? .off
        gyroSensitivity = try c.decodeIfPresent(Double.self, forKey: .gyroSensitivity) ?? 1.0
        customPositions = try c.decodeIfPresent([String: ScumNormalizedPoint].self, forKey: .customPositions) ?? [:]
        hackEspEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackEspEnabled) ?? false
        hackAimbotEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackAimbotEnabled) ?? false
        hackAimbotActivation = try c.decodeIfPresent(ScumAimbotActivationMode.self, forKey: .hackAimbotActivation) ?? .adsOrFire
        hackAimbotBone = try c.decodeIfPresent(ScumAimbotBone.self, forKey: .hackAimbotBone) ?? .head
        hackAimbotFovPt = try c.decodeIfPresent(Double.self, forKey: .hackAimbotFovPt) ?? 85.0
        hackAimbotStrength = try c.decodeIfPresent(Double.self, forKey: .hackAimbotStrength) ?? 0.65
        hackTriggerbotEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackTriggerbotEnabled) ?? false
        hackTriggerbotRequireAds = try c.decodeIfPresent(Bool.self, forKey: .hackTriggerbotRequireAds) ?? true
        hackNoRecoilEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackNoRecoilEnabled) ?? false
        hackRecoilWeapon = try c.decodeIfPresent(ScumRecoilWeaponPreset.self, forKey: .hackRecoilWeapon) ?? .ak47
        hackNoRecoilVertical = try c.decodeIfPresent(Double.self, forKey: .hackNoRecoilVertical) ?? 7.5
        hackNoRecoilHorizontal = try c.decodeIfPresent(Double.self, forKey: .hackNoRecoilHorizontal) ?? 0.6
        hackRapidFireEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackRapidFireEnabled) ?? false
        hackVisualMode = try c.decodeIfPresent(ScumVisualHackMode.self, forKey: .hackVisualMode) ?? .off
        hackNightVisionIntensity = try c.decodeIfPresent(Double.self, forKey: .hackNightVisionIntensity) ?? 0.80
        hackCrosshairStyle = try c.decodeIfPresent(ScumLaserCrosshairStyle.self, forKey: .hackCrosshairStyle) ?? .off
        hackDigitalScopeMode = try c.decodeIfPresent(ScumDigitalScopeMode.self, forKey: .hackDigitalScopeMode) ?? .off
        hackAutoSpamFEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackAutoSpamFEnabled) ?? false
        hackFullScreenEnemyTracer = try c.decodeIfPresent(Bool.self, forKey: .hackFullScreenEnemyTracer) ?? false
        hackLootItemEspEnabled = try c.decodeIfPresent(Bool.self, forKey: .hackLootItemEspEnabled) ?? false
    }

    func position(for id: ScumHudButtonID) -> ScumNormalizedPoint {
        customPositions[id.rawValue] ?? id.defaultPosition
    }
}

enum ScumLeanState: Equatable {
    case none, left, right
}

enum ScumOverlayMode: Equatable {
    case fps
    case inventory
    case health
    case map
    case freeMouse
}

@MainActor
final class ScumArkHudStore: ObservableObject {
    private static let settingsKey = "opennow.scum.arkhud.settings.v5"

    @Published var isEnabled: Bool = false
    @Published var overlayMode: ScumOverlayMode = .fps
    @Published var isDrivingMode: Bool = false
    @Published var showLockpickPanel: Bool = false
    @Published var showLootRadarSheet: Bool = false
    @Published var lootRadarTab: Int = 0 // 0 = Nearest GPS Map, 1 = Building Pre-Loot Scanner
    @Published var pinnedLootWaypoint: ScumLootRouteResult? = nil
    @Published var playerGridX: Double = 2.5
    @Published var playerGridY: Double = 2.5
    @Published var hasPrecisePlayerPosition: Bool = false
    @Published var mapPoiFilter: ScumMapOverlayFilter = .all
    @Published var estimatedHeadingDeg: Double = 0
    @Published var headingCalibrated: Bool = false
    @Published var showHeadingSyncBar: Bool = false
    @Published var currentMoveSpeedMps: Double = 0
    @Published var postInteractLootPromptVisible: Bool = false
    @Published var showStreamSystemChrome: Bool = false
    @Published var isCapturingUsbScreenshot: Bool = false
    @Published var isEditingLayout: Bool = false
    @Published var showExtraDrawer: Bool = false
    @Published var showChatSheet: Bool = false
    @Published var showSettingsSheet: Bool = false
    @Published var showVipHackSheet: Bool = false
    @Published var vipHackTab: Int = 0 // 0=Aimbot & ESP, 1=Kìm Tâm & Bắn, 2=Sáng Đêm & Ngắm, 3=Tiện Ích Hack
    @Published var detectedTargets: [ScumDetectedTarget] = []
    @Published var digitalScopeCGImage: CGImage? = nil
    @Published var isHoldingFireButton: Bool = false
    @Published var isHoldingInteractButton: Bool = false
    @Published var settingsTab: Int = 0 // 0=Camera, 1=Controls, 2=Inventory, 3=Layout, 4=Lockpick & Net
    @Published var settings: ScumArkSettings = ScumArkSettings()

    @Published var autoRunActive: Bool = false
    @Published var adsToggledOn: Bool = false
    @Published var leanState: ScumLeanState = .none
    @Published var micActive: Bool = false
    @Published var slowWalkActive: Bool = false
    @Published var dragDropHolding: Bool = false
    @Published var dragLockActive: Bool = false
    @Published var lockpickHoldingF: Bool = false
    @Published var autoLockpickRunning: Bool = false
    @Published var autoLockpickStatus: String = "Sẵn sàng dò tâm Khóa Vàng (-90° → +90°)"
    @Published var autoLockpickAngleDeg: Int = 0
    @Published var autoLockpickRotationPct: Int = 0
    @Published var invShiftActive: Bool = false
    @Published var invCtrlActive: Bool = false
    @Published var hardwareSafeInsets: UIEdgeInsets = .zero
    @Published var toastText: String?

    var isInventoryMouseMode: Bool {
        get { overlayMode != .fps }
        set { overlayMode = newValue ? .freeMouse : .fps }
    }

    let dispatcher = ScumInputDispatcher()
    let lockpickVisionSensor = ScumLockpickVisionSensor()
    let inventoryWatcher = ScumPostInteractInventoryWatcher()
    let aimbotVisionSensor = ScumVisionAimbotSensor()
    let liveFrameSampler = ScumLiveFrameSampler()
    weak var liveCanvas: ScumArkTouchCanvasView?
    var sessionTouchProvisioned: Bool = false
    var onOpenStreamMenu: (() -> Void)?
    var onVisualHackChanged: ((ScumVisualHackMode, Double) -> Void)?
    var liveStreamInfoProvider: (() -> [String: Any]) = { [:] }
    private var liveUsbServer: ScumLiveUsbPlaytestServer?
    var livePingMsProvider: (() -> Int) = { 120 }
    private var autoLockpickTask: Task<Void, Never>?
    private var toastWorkItem: DispatchWorkItem?
    private var postInteractPromptWorkItem: DispatchWorkItem?
    private var focusCompassWorkItem: DispatchWorkItem?
    private var inspectInfoPulseWorkItem: DispatchWorkItem?
    private var configuredSessionGame: String?
    private var scrollRepeatTimer: Timer?
    private var activeScrollDirection: Int?
    private var deadReckoningTimer: Timer?
    private var lastDeadReckoningTickAt: TimeInterval = 0
    private var combatHackTimer: Timer?
    private var recoilRemainderX: Double = 0
    private var recoilRemainderY: Double = 0
    private var rapidFirePhaseDown: Bool = false
    private var lastRapidFireToggleAt: TimeInterval = 0
    private var lastTriggerbotShotAt: TimeInterval = 0
    private var lastSpamFAt: TimeInterval = 0
    private var activeMoveForwardAxis: Double = 0
    private var activeMoveStrafeAxis: Double = 0
    private var activeMovePaceGear: Int = 0
    private var drivingGasHeld: Bool = false
    private var drivingReverseHeld: Bool = false
    private let motionManager = CMMotionManager()
    private var gyroRunning = false
    private var lastOverlayToggleAt: TimeInterval = 0
    var isHoldingADSButton: Bool = false

    var isActiveOverlay: Bool { isEnabled }

    var isAdsActive: Bool { adsToggledOn || isHoldingADSButton }

    var activeHackCount: Int {
        var count = 0
        if settings.hackEspEnabled { count += 1 }
        if settings.hackFullScreenEnemyTracer { count += 1 }
        if settings.hackLootItemEspEnabled { count += 1 }
        if settings.hackAimbotEnabled { count += 1 }
        if settings.hackTriggerbotEnabled { count += 1 }
        if settings.hackNoRecoilEnabled { count += 1 }
        if settings.hackRapidFireEnabled { count += 1 }
        if settings.hackVisualMode != .off { count += 1 }
        if settings.hackCrosshairStyle != .off { count += 1 }
        if settings.hackDigitalScopeMode != .off { count += 1 }
        if settings.hackAutoSpamFEnabled { count += 1 }
        return count
    }

    init() {
        loadSettings()
        if let center = ScumLootIntelligenceDB.sectorCenter(for: settings.currentMapSector) {
            playerGridX = center.x
            playerGridY = center.y
        }
        hardwareSafeInsets = ScumHardwareSafeArea.windowInsets()
        dispatcher.onRelativeCameraYaw = { [weak self] dx in
            guard let self, self.overlayMode == .fps else { return }
            // Calibrated on real hardware against NativeStreamInputBridge's 1.35x touch gain & mouse curve (~0.30° per raw dx)
            let next = (self.estimatedHeadingDeg + Double(dx) * 0.30).truncatingRemainder(dividingBy: 360.0)
            self.estimatedHeadingDeg = next < 0 ? next + 360.0 : next
        }
        dispatcher.onRawCameraYaw = { [weak self] rawDx in
            guard let self, self.overlayMode == .fps else { return }
            // Empirically calibrated on live SCUM iPhone hardware: 1 raw reliable mickey = 0.171° yaw (acceleration-free!)
            let next = (self.estimatedHeadingDeg + Double(rawDx) * 0.171).truncatingRemainder(dividingBy: 360.0)
            self.estimatedHeadingDeg = next < 0 ? next + 360.0 : next
        }
        inventoryWatcher.onInventoryDetected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.overlayMode == .fps else { return }
                self.enterInventoryTouchWithoutKey(autoDetected: true)
            }
        }
        inventoryWatcher.onInventoryExited = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.settings.autoExitInventoryVision,
                      (self.overlayMode == .inventory || self.overlayMode == .health),
                      !self.showLockpickPanel, !self.showLootRadarSheet,
                      !self.showSettingsSheet, !self.showChatSheet else { return }
                self.returnToFpsWithoutKey()
            }
        }
        aimbotVisionSensor.onVisionFrameProcessed = { [weak self] targets in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.detectedTargets != targets {
                    self.detectedTargets = targets
                }
                if self.settings.hackDigitalScopeMode != .off {
                    self.digitalScopeCGImage = self.aimbotVisionSensor.currentScopeImage()
                } else if self.digitalScopeCGImage != nil {
                    self.digitalScopeCGImage = nil
                }
            }
        }
        syncHackEngineState()
    }

    func reportHardwareSafeInsets(_ insets: UIEdgeInsets) {
        guard insets.left != hardwareSafeInsets.left
            || insets.right != hardwareSafeInsets.right
            || insets.top != hardwareSafeInsets.top
            || insets.bottom != hardwareSafeInsets.bottom else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hardwareSafeInsets != insets {
                self.hardwareSafeInsets = insets
            }
        }
    }

    func refreshGyroState() {
        let shouldRun = isEnabled
            && settings.gyroMode != .off
            && !isInventoryMouseMode
            && !isEditingLayout
            && !showLockpickPanel
            && !autoLockpickRunning
            && !showLootRadarSheet
            && !showChatSheet
            && !showSettingsSheet
            && motionManager.isDeviceMotionAvailable

        if shouldRun && !gyroRunning {
            gyroRunning = true
            motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
            motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                Task { @MainActor in
                    self.handleGyroSample(motion.rotationRate)
                }
            }
        } else if !shouldRun && gyroRunning {
            gyroRunning = false
            motionManager.stopDeviceMotionUpdates()
        }
    }

    static func gyroDelta(
        rate: CMRotationRate,
        orientation: UIInterfaceOrientation,
        sensitivity: Double,
        invertY: Bool
    ) -> CGPoint {
        let flip: Double = (orientation == .landscapeLeft) ? -1.0 : 1.0
        let yawRate = -rate.x * flip
        let pitchRate = -rate.y * flip * (invertY ? -1.0 : 1.0)

        let deadzone = 0.035
        let cleanYaw = abs(yawRate) > deadzone ? yawRate : 0
        let cleanPitch = abs(pitchRate) > deadzone ? pitchRate : 0
        guard cleanYaw != 0 || cleanPitch != 0 else { return .zero }

        let gain = 6.5 * sensitivity
        return CGPoint(x: CGFloat(cleanYaw * gain), y: CGFloat(cleanPitch * gain))
    }

    private func handleGyroSample(_ rate: CMRotationRate) {
        guard isEnabled,
              !isInventoryMouseMode,
              !isEditingLayout,
              !showLockpickPanel,
              !autoLockpickRunning,
              !showLootRadarSheet,
              !showChatSheet,
              !showSettingsSheet else { return }
        switch settings.gyroMode {
        case .off:
            return
        case .adsOnly:
            guard adsToggledOn || isHoldingADSButton else { return }
        case .always:
            break
        }

        // Map rotation rate according to current landscape orientation so flipping the phone 180° stays natural
        let orientation = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .interfaceOrientation ?? .landscapeRight

        let delta = Self.gyroDelta(
            rate: rate,
            orientation: orientation,
            sensitivity: settings.gyroSensitivity,
            invertY: settings.invertY
        )
        guard delta != .zero else { return }
        dispatcher.moveMouse(dx: delta.x, dy: delta.y)
    }

    func configureForSession(gameTitle: String, inputBridge: NativeStreamInputBridge, touchProvisioned: Bool = false) {
        dispatcher.inputBridge = inputBridge
        sessionTouchProvisioned = touchProvisioned
        if configuredSessionGame != gameTitle {
            configuredSessionGame = gameTitle
            if gameTitle.localizedCaseInsensitiveContains("scum") {
                isEnabled = true
                showToast("Chế độ Chạm Tay Gọn Nhẹ SCUM đã bật")
            }
        }
    }

    func startLiveUsbBridge() {
        guard liveUsbServer == nil else { return }
        let server = ScumLiveUsbPlaytestServer(store: self)
        server.start()
        liveUsbServer = server
    }

    func stopLiveUsbBridge() {
        liveUsbServer?.stop()
        liveUsbServer = nil
    }

    private func dismissFloatingModalsForModeSwitch() {
        inventoryWatcher.disarm()
        postInteractPromptWorkItem?.cancel()
        postInteractPromptWorkItem = nil
        if postInteractLootPromptVisible {
            postInteractLootPromptVisible = false
        }
        if showLockpickPanel || autoLockpickRunning {
            stopAutoLockpick()
            showLockpickPanel = false
        }
        if showLootRadarSheet {
            showLootRadarSheet = false
        }
        if showVipHackSheet {
            showVipHackSheet = false
        }
        if showExtraDrawer {
            showExtraDrawer = false
        }
    }

    /// Activated right after tapping `F` in FPS mode: arms the 7.5s SCUM container-open vision watcher
    /// AND shows a 1-tap floating helper bar (`[👆 Chạm Kéo Đồ] [✕ Đóng Hòm]`) so opening crates/corpses
    /// with `F` never desynchronizes `Tab` or traps the player!
    func armPostInteractContainerHelper() {
        guard overlayMode == .fps, !isDrivingMode else { return }
        inventoryWatcher.arm(duration: 7.5)
        postInteractPromptWorkItem?.cancel()
        postInteractLootPromptVisible = true
        let work = DispatchWorkItem { [weak self] in
            self?.postInteractLootPromptVisible = false
        }
        postInteractPromptWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    /// Switches HUD straight into 1:1 Direct Finger Touch-Loot mode WITHOUT pressing `Tab`
    /// (used when SCUM already opened the Inventory/Container screen via `F` "Search"!).
    func enterInventoryTouchWithoutKey(autoDetected: Bool = false) {
        dismissFloatingModalsForModeSwitch()
        settings.directFingerLoot = true
        overlayMode = .inventory
        if settings.autoExitInventoryVision {
            inventoryWatcher.watchForInventoryExit()
        }
        releaseMovementAndCombatStates()
        refreshGyroState()
        showToast(autoDetected ? "Đã tự bật Chạm Kéo Đồ 1:1" : "Chạm & Kéo đồ trực tiếp 1:1")
    }

    /// Closes an `F`-opened SCUM container by sending `Tab` while keeping HUD in `.fps` mode (zero desync!).
    func closeContainerWhileStayingInFps() {
        inventoryWatcher.disarm()
        postInteractPromptWorkItem?.cancel()
        postInteractLootPromptVisible = false
        dispatcher.tapKey(.tab)
        overlayMode = .fps
        releaseMovementAndCombatStates()
        showToast("Đã đóng Hòm đồ")
    }

    func syncPlayerHeading(_ degrees: Double) {
        let norm = ((degrees.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        estimatedHeadingDeg = norm
        headingCalibrated = true
        showHeadingSyncBar = false
        let dir = ScumLootIntelligenceDB.compassDirection(for: Int(norm.rounded()))
        showToast("Đã khóa hướng nhìn: \(dir.arrow) \(dir.name) (\(Int(norm.rounded()))°)")
    }

    /// Holds Right Mouse Button for 2.2s in FPS to trigger SCUM's built-in Awareness/Focus compass at top of screen.
    func pulseInGameAwarenessCompass() {
        focusCompassWorkItem?.cancel()
        dispatcher.pressMouse(3)
        showToast("Đang giữ Chuột Phải 2s hiện La bàn SCUM trên đỉnh màn hình...")
        let work = DispatchWorkItem { [weak self] in
            self?.dispatcher.releaseMouse(3)
        }
        focusCompassWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    func turnGuidance(toward targetDegrees: Int) -> (deltaDeg: Int, text: String, onTrack: Bool) {
        let current = Int(estimatedHeadingDeg.rounded())
        let signedDelta = ((targetDegrees - current + 540) % 360) - 180
        if abs(signedDelta) <= 15 {
            return (signedDelta, "ĐÚNG HƯỚNG • CHẠY THẲNG", true)
        } else if signedDelta < 0 {
            return (signedDelta, "QUAY TRÁI \(abs(signedDelta))°", false)
        } else {
            return (signedDelta, "QUAY PHẢI \(signedDelta)°", false)
        }
    }

    func toggleEnabled() {
        isEnabled.toggle()
        if !isEnabled {
            dismissFloatingModalsForModeSwitch()
            showChatSheet = false
            showSettingsSheet = false
            releaseAllInputs()
            isEditingLayout = false
            isDrivingMode = false
            isInventoryMouseMode = false
        } else {
            showToast("SCUM ARK HUD: BẬT")
        }
    }

    func toggleDrivingMode() {
        dismissFloatingModalsForModeSwitch()
        isDrivingMode.toggle()
        overlayMode = .fps
        releaseAllInputs()
        showToast(isDrivingMode ? "Chế độ Lái xe: BẬT" : "Chế độ Đi bộ FPS")
    }

    func toggleDirectFingerLoot() {
        settings.directFingerLoot.toggle()
        saveSettings()
        releaseInventoryStates()
        showToast(settings.directFingerLoot ? "Chạm Kéo trực tiếp 1:1" : "Chế độ Rê Chuột (Trackpad)")
    }

    func cycleDirectTouchScale() {
        let current = settings.directTouchScale
        if abs(current - 1.0) < 0.05 {
            settings.directTouchScale = 1.50
            showToast("Tỉ lệ chạm: 1.50x (Game 1080p / Stream 720p)")
        } else if abs(current - 1.50) < 0.05 {
            settings.directTouchScale = 1.25
            showToast("Tỉ lệ chạm: 1.25x")
        } else {
            settings.directTouchScale = 1.00
            showToast("Tỉ lệ chạm: 1.00x (Chuẩn 1:1)")
        }
        saveSettings()
    }

    func toggleInventoryMouseMode(manual: Bool = true) {
        dismissFloatingModalsForModeSwitch()
        if overlayMode == .fps {
            overlayMode = .freeMouse
        } else {
            overlayMode = .fps
        }
        releaseMovementAndCombatStates()
        refreshGyroState()
        if manual {
            showToast(isInventoryMouseMode ? "Chạm tay trực tiếp 1:1" : "Về chế độ FPS")
        }
    }

    func returnToFpsWithoutKey() {
        dismissFloatingModalsForModeSwitch()
        overlayMode = .fps
        releaseMovementAndCombatStates()
        refreshGyroState()
        showToast("Đã về chế độ FPS")
    }

    func triggerInventoryTab(ignoreDebounce: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !ignoreDebounce && (now - lastOverlayToggleAt) < 0.35 { return }
        lastOverlayToggleAt = now

        dismissFloatingModalsForModeSwitch()
        if overlayMode == .inventory {
            closeOverlayWithKey(.tab)
            return
        }
        if overlayMode == .health {
            // Already inside SCUM character UI -> switch back to Inventory with Tab (or Shift+Q off then Tab)
            dispatcher.tapKey(.tab)
            overlayMode = .inventory
            if settings.autoExitInventoryVision {
                inventoryWatcher.watchForInventoryExit()
            }
            refreshGyroState()
            showToast("Túi đồ (Tab)")
            return
        }
        dispatcher.tapKey(.tab)
        if settings.autoMouseOnTab {
            overlayMode = .inventory
            if settings.autoExitInventoryVision {
                inventoryWatcher.watchForInventoryExit()
            }
            releaseMovementAndCombatStates()
            refreshGyroState()
            showToast("Túi đồ — Chạm tay 1:1")
        }
    }

    /// Opens SCUM's Medical / Health / Injuries / BCU Monitor tab directly via Shift+Q.
    func triggerHealthOverlay(ignoreDebounce: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !ignoreDebounce && (now - lastOverlayToggleAt) < 0.35 { return }
        lastOverlayToggleAt = now

        dismissFloatingModalsForModeSwitch()
        if overlayMode == .health {
            closeOverlayWithKey(.tab)
            return
        }
        dispatcher.tapCombo(modifier: .shift, key: .q)
        if settings.autoMouseOnTab {
            overlayMode = .health
            if settings.autoExitInventoryVision {
                inventoryWatcher.watchForInventoryExit()
            }
            releaseMovementAndCombatStates()
            refreshGyroState()
            showToast("Máu & Vết thương (Shift+Q)")
        }
    }

    func adjustMouseSensitivity(delta: Double) {
        let next = min(max(settings.mouseSensitivity + delta, 0.5), 5.0)
        settings.mouseSensitivity = (next * 20).rounded() / 20
        saveSettings()
        showToast(String(format: "Tốc độ chuột: %.2fx", settings.mouseSensitivity))
    }

    func triggerMapToggle(ignoreDebounce: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !ignoreDebounce && (now - lastOverlayToggleAt) < 0.35 { return }
        lastOverlayToggleAt = now

        dismissFloatingModalsForModeSwitch()
        if overlayMode == .map {
            closeOverlayWithKey(.m)
            return
        }
        dispatcher.tapKey(.m)
        if settings.autoMouseOnTab {
            overlayMode = .map
            releaseMovementAndCombatStates()
            refreshGyroState()
            showToast("Bản đồ — Chạm tay 1:1")
        }
    }

    func closeOverlayWithKey(_ key: ScumPCKey) {
        lastOverlayToggleAt = ProcessInfo.processInfo.systemUptime
        dismissFloatingModalsForModeSwitch()
        dispatcher.tapKey(key)
        overlayMode = .fps
        releaseMovementAndCombatStates()
        refreshGyroState()
        showToast("Về chế độ FPS")
    }

    func setAutoRun(_ active: Bool) {
        guard autoRunActive != active else { return }
        autoRunActive = active
        if active {
            // In SCUM, movement speed is governed by Mouse Scroll Wheel (NOT holding Shift — Shift+W toggles Auto-Walk!).
            // Slam scroll wheel +6 notches to 100% Max Sprint first, then hold W cleanly.
            dispatcher.scrollWheel(notches: 6)
            dispatcher.pressKey(.w)
            showToast("Khóa chạy nhanh tối đa: BẬT")
        } else {
            dispatcher.releaseKey(.w)
        }
        refreshDeadReckoningTimer()
    }

    func toggleAutoRun() {
        setAutoRun(!autoRunActive)
    }

    func toggleADSLock() {
        adsToggledOn.toggle()
        if adsToggledOn {
            dispatcher.pressMouse(3)
        } else {
            dispatcher.releaseMouse(3)
        }
        syncHackEngineState()
    }

    func toggleLean(_ target: ScumLeanState) {
        let previous = leanState
        if previous == .left { dispatcher.releaseKey(.q) }
        if previous == .right { dispatcher.releaseKey(.e) }
        if previous == target {
            leanState = .none
        } else {
            leanState = target
            if target == .left { dispatcher.pressKey(.q) }
            if target == .right { dispatcher.pressKey(.e) }
        }
    }

    func toggleMic() {
        micActive.toggle()
        if micActive {
            dispatcher.pressKey(.b)
            showToast("Mic (B): Đang bật")
        } else {
            dispatcher.releaseKey(.b)
            showToast("Mic (B): Tắt")
        }
    }

    func toggleSlowWalk() {
        slowWalkActive.toggle()
        if slowWalkActive {
            dispatcher.pressKey(.ctrl)
            showToast("Đi nhẹ (Ctrl): BẬT")
        } else {
            dispatcher.releaseKey(.ctrl)
            showToast("Đi nhẹ (Ctrl): TẮT")
        }
    }

    func setDragDropHold(_ holding: Bool) {
        guard dragDropHolding != holding else { return }
        dragDropHolding = holding
        if holding {
            dispatcher.pressMouse(1)
        } else {
            dispatcher.releaseMouse(1)
        }
    }

    func setDragLock(_ active: Bool) {
        guard dragLockActive != active else { return }
        dragLockActive = active
        if active {
            dispatcher.pressMouse(1)
            showToast("Khóa Kéo: Chạm đích để thả đồ")
        } else {
            dispatcher.releaseMouse(1)
        }
    }

    func toggleDragLock() {
        setDragLock(!dragLockActive)
    }

    func setLockpickHold(_ holding: Bool) {
        guard lockpickHoldingF != holding else { return }
        lockpickHoldingF = holding
        if holding {
            dispatcher.pressKey(.f)
        } else {
            dispatcher.releaseKey(.f)
        }
    }

    func adjustLockpickArc(delta: Int) {
        settings.lockpickArcMickeys = min(max(settings.lockpickArcMickeys + delta, 240), 960)
        saveSettings()
        showToast("Chuẩn cung 180° khóa: \(settings.lockpickArcMickeys)px")
    }

    func toggleLockpickPanel() {
        showLockpickPanel.toggle()
        showExtraDrawer = false
        showLootRadarSheet = false
        showChatSheet = false
        showSettingsSheet = false
        if !showLockpickPanel {
            stopAutoLockpick()
        } else {
            releaseMovementAndCombatStates()
            showToast("Bảng Cậy Khóa Tự Động (Gold AI)")
        }
        refreshGyroState()
    }

    func openLootRadar(tab: Int? = nil) {
        if showLockpickPanel || autoLockpickRunning {
            stopAutoLockpick()
            showLockpickPanel = false
        }
        showExtraDrawer = false
        showChatSheet = false
        showSettingsSheet = false
        releaseAllInputs()
        if let tab { lootRadarTab = tab }
        showLootRadarSheet = true
        refreshGyroState()
    }

    func selectCurrentSector(_ sector: String) {
        let normalized = sector.uppercased()
        guard let center = ScumLootIntelligenceDB.sectorCenter(for: normalized) else { return }
        settings.currentMapSector = normalized
        playerGridX = center.x
        playerGridY = center.y
        hasPrecisePlayerPosition = false
        saveSettings()
        recomputePinnedRouteFromPlayerPosition()
    }

    /// Sets exact sub-sector `(gridX, gridY)` in SCUM's `5x5` island space (`0.0...5.0`),
    /// optionally locking exact compass heading (`0°...359°`) from 1-swipe Map (M) calibration!
    func setPlayerPosition(gridX: Double, gridY: Double, headingDeg: Double? = nil, showFeedback: Bool = true) {
        let clampedX = min(max(gridX, 0.02), 4.98)
        let clampedY = min(max(gridY, 0.02), 4.98)
        playerGridX = clampedX
        playerGridY = clampedY
        hasPrecisePlayerPosition = true
        let sector = ScumLootIntelligenceDB.sectorCode(forGridX: clampedX, gridY: clampedY)
        if settings.currentMapSector != sector {
            settings.currentMapSector = sector
        }
        if let headingDeg {
            let norm = ((headingDeg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
            estimatedHeadingDeg = norm
            headingCalibrated = true
            showHeadingSyncBar = false
        }
        saveSettings()
        recomputePinnedRouteFromPlayerPosition()
        if showFeedback {
            if headingDeg != nil {
                let dir = ScumLootIntelligenceDB.compassDirection(for: Int(estimatedHeadingDeg.rounded()))
                showToast("Đã định vị [\(sector)] • Hướng \(dir.name) (\(Int(estimatedHeadingDeg.rounded()))°)")
            } else {
                showToast("Đã chấm vị trí chính xác tại ô \(sector)")
            }
        }
    }

    func recomputePinnedRouteFromPlayerPosition() {
        guard let currentPin = pinnedLootWaypoint else { return }
        pinnedLootWaypoint = ScumLootIntelligenceDB.route(
            fromGridX: playerGridX,
            gridY: playerGridY,
            to: currentPin.poi
        )
    }

    func pinLootRoute(_ route: ScumLootRouteResult) {
        pinnedLootWaypoint = ScumLootIntelligenceDB.route(
            fromGridX: playerGridX,
            gridY: playerGridY,
            to: route.poi
        )
        showLootRadarSheet = false
        refreshGyroState()
        refreshDeadReckoningTimer()
        let distText = ScumLootIntelligenceDB.formattedDistance(pinnedLootWaypoint?.distanceKm ?? route.distanceKm)
        showToast("Đã ghim: \(route.poi.name) (\(distText))")
    }

    func pinNextNearestLootStop() {
        let currentId = pinnedLootWaypoint?.poi.id
        let candidates = ScumLootIntelligenceDB.nearestPOIs(
            fromGridX: playerGridX,
            gridY: playerGridY,
            category: settings.preferredLootNeed,
            limit: 6
        )
        if let next = candidates.first(where: { $0.poi.id != currentId }) {
            pinLootRoute(next)
        } else {
            openLootRadar(tab: 0)
        }
    }

    func clearPinnedLootRoute() {
        pinnedLootWaypoint = nil
        refreshDeadReckoningTimer()
    }

    func updateMovementTelemetry(forward: Double, strafe: Double, paceGear: Int) {
        activeMoveForwardAxis = forward
        activeMoveStrafeAxis = strafe
        activeMovePaceGear = paceGear
        refreshDeadReckoningTimer()
    }

    func updateDrivingPedalTelemetry(gas: Bool? = nil, reverse: Bool? = nil) {
        if let gas { drivingGasHeld = gas }
        if let reverse { drivingReverseHeld = reverse }
        refreshDeadReckoningTimer()
    }

    private func effectiveMoveSpeedMps() -> (forward: Double, strafe: Double) {
        guard overlayMode == .fps else { return (0, 0) }
        if isDrivingMode {
            if drivingGasHeld { return (16.0, 0) }
            if drivingReverseHeld { return (-5.5, 0) }
            return (0, 0)
        }
        let fwdAxis = autoRunActive ? 1.0 : activeMoveForwardAxis
        let strAxis = autoRunActive ? 0.0 : activeMoveStrafeAxis
        guard fwdAxis != 0 || strAxis != 0 else { return (0, 0) }
        let baseSpeed: Double
        if slowWalkActive {
            baseSpeed = 1.6
        } else if autoRunActive || activeMovePaceGear >= 3 {
            baseSpeed = 6.2
        } else if activeMovePaceGear == 2 {
            baseSpeed = 3.9
        } else {
            baseSpeed = 2.0
        }
        let mag = hypot(fwdAxis, strAxis)
        return ((fwdAxis / max(1.0, mag)) * baseSpeed, (strAxis / max(1.0, mag)) * baseSpeed * 0.72)
    }

    /// Deterministic dead-reckoning GPS integrator: moves `(playerGridX, playerGridY)` along current heading
    /// at real SCUM pace (Walk 1.6m/s, Jog 3.9m/s, Sprint 6.2m/s, Vehicle 16m/s) and counts down waypoint distance live!
    func advanceDeadReckoning(dt: TimeInterval) {
        guard dt > 0, overlayMode == .fps else {
            currentMoveSpeedMps = 0
            return
        }
        let (vFwd, vStrafe) = effectiveMoveSpeedMps()
        let speed = hypot(vFwd, vStrafe)
        currentMoveSpeedMps = speed
        guard speed > 0.05 else { return }

        let rad = estimatedHeadingDeg * .pi / 180.0
        // 0° = North (dy = -1), 90° = East (dx = +1)
        let fwdX = sin(rad)
        let fwdY = -cos(rad)
        let rightX = cos(rad)
        let rightY = sin(rad)

        let metersX = (fwdX * vFwd + rightX * vStrafe) * dt
        let metersY = (fwdY * vFwd + rightY * vStrafe) * dt
        let gridPerMeter = 1.0 / (ScumLootIntelligenceDB.kmPerSector * 1000.0)

        playerGridX = min(max(playerGridX + metersX * gridPerMeter, 0.02), 4.98)
        playerGridY = min(max(playerGridY + metersY * gridPerMeter, 0.02), 4.98)
        let newSector = ScumLootIntelligenceDB.sectorCode(forGridX: playerGridX, gridY: playerGridY)
        if settings.currentMapSector != newSector {
            settings.currentMapSector = newSector
        }
        recomputePinnedRouteFromPlayerPosition()
    }

    private func refreshDeadReckoningTimer() {
        let (vFwd, vStrafe) = effectiveMoveSpeedMps()
        let isMoving = hypot(vFwd, vStrafe) > 0.05
        let shouldRun = isEnabled && overlayMode == .fps && isMoving && (pinnedLootWaypoint != nil || headingCalibrated || hasPrecisePlayerPosition)
        if shouldRun {
            if deadReckoningTimer == nil {
                lastDeadReckoningTickAt = ProcessInfo.processInfo.systemUptime
                deadReckoningTimer = Timer.scheduledTimer(withTimeInterval: 0.20, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        let dt = min(max(now - self.lastDeadReckoningTickAt, 0.05), 0.50)
                        self.lastDeadReckoningTickAt = now
                        self.advanceDeadReckoning(dt: dt)
                    }
                }
            }
        } else {
            deadReckoningTimer?.invalidate()
            deadReckoningTimer = nil
            currentMoveSpeedMps = 0
        }
    }

    func stopAutoLockpick(statusMessage: String? = nil) {
        autoLockpickTask?.cancel()
        autoLockpickTask = nil
        lockpickVisionSensor.setEnabled(false)
        if lockpickHoldingF {
            setLockpickHold(false)
        }
        dispatcher.releaseKey(.f)
        if autoLockpickRunning {
            autoLockpickRunning = false
        }
        if let statusMessage {
            autoLockpickStatus = statusMessage
        } else {
            autoLockpickStatus = "Đã dừng — Sẵn sàng cậy khóa"
        }
    }

    private func lockpickSleep(_ seconds: Double, scale: Double) async -> Bool {
        let ns = UInt64(max(0.0015, seconds * scale) * 1_000_000_000)
        do {
            try await Task.sleep(nanoseconds: ns)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private func lockpickMovePick(to targetX: Int, currentX: inout Int, displayArc: Int) {
        let clamped = max(0, targetX)
        let dx = clamped - currentX
        if dx != 0 {
            currentX = clamped
            dispatcher.sendRawMouseDelta(dx: dx, dy: 0)
        }
        let deg = min(90.0, max(-90.0, -90.0 + (Double(currentX) / Double(max(1, displayArc))) * 180.0))
        autoLockpickAngleDeg = Int(deg.rounded())
    }

    private func lockpickReanchor(to targetX: Int, currentX: inout Int, displayArc: Int) {
        dispatcher.sendRawMouseDelta(dx: -(displayArc + 420), dy: 0)
        let clamped = max(0, targetX)
        if clamped > 0 {
            dispatcher.sendRawMouseDelta(dx: clamped, dy: 0)
        }
        currentX = clamped
        let deg = min(90.0, max(-90.0, -90.0 + (Double(currentX) / Double(max(1, displayArc))) * 180.0))
        autoLockpickAngleDeg = Int(deg.rounded())
    }

    private func lockpickPulseProbe(
        at targetX: Int,
        currentX: inout Int,
        displayArc: Int,
        pulseSec: Double,
        rttSec: Double,
        noiseFloor: Float,
        scale: Double,
        frameHook: (() -> Void)?
    ) async -> Float? {
        lockpickMovePick(to: targetX, currentX: &currentX, displayArc: displayArc)
        frameHook?()
        guard await lockpickSleep(0.016, scale: scale) else { return nil }
        frameHook?()
        let baseline = lockpickVisionSensor.latestSample()?.keyholePatch ?? []
        let pulseSentAt = ProcessInfo.processInfo.systemUptime
        dispatcher.pressKey(.f)
        frameHook?()
        guard await lockpickSleep(pulseSec, scale: scale) else {
            dispatcher.releaseKey(.f)
            return nil
        }
        frameHook?()
        dispatcher.releaseKey(.f)
        frameHook?()
        guard await lockpickSleep(rttSec * 0.75 + 0.028, scale: scale) else { return nil }
        frameHook?()

        let base = baseline.isEmpty ? (lockpickVisionSensor.latestSample()?.keyholePatch ?? []) : baseline
        let score = lockpickVisionSensor.peakNetDeflectionSince(base, after: pulseSentAt, noiseFloor: noiseFloor)
        autoLockpickRotationPct = min(100, Int((score * 3.2).rounded()))
        return score
    }

    /// Grandmaster V4 Closed-Loop SCUM Gold Lockpick Solver (Validated 346/350 across 7 hostile environments):
    /// - Phase 0: Anchors at -90° left stop & auto-calibrates live ambient noise floor (dark bunkers, NVG, rain).
    /// - Phase 1: Clamp-proof monotonic left-to-right scan (immune to uncalibrated 380px..620px game sensitivity).
    /// - Phase 2: Re-zeroed 3-Point Parabolic Peak Jump + Plateau-Midpoint Centering (`12px -> 4px -> 2px`).
    /// - Phase 3: Closed-loop `±1..3px` micro-fan feather-drive (`56ms/22ms`) with orthogonal padlock-rim unlock detection.
    func startAutoLockpick(timingScale: Double = 1.0, frameHook: (() -> Void)? = nil) {
        stopAutoLockpick()
        releaseMovementAndCombatStates()
        showLockpickPanel = true
        autoLockpickRunning = true
        autoLockpickRotationPct = 0
        let scale = min(max(timingScale, 0.04), 2.0)
        lockpickVisionSensor.setEnabled(true, minSampleInterval: 0.018 * scale)

        if settings.autoLockpickMode == .semiAutoFeatherSniper {
            autoLockpickStatus = "Đang nhấp F 13Hz — Trượt ngón tay chậm để dò tâm!"
            autoLockpickTask = Task { @MainActor [weak self] in
                guard let self else { return }
                while !Task.isCancelled && self.autoLockpickRunning {
                    self.dispatcher.pressKey(.f)
                    frameHook?()
                    guard await self.lockpickSleep(0.042, scale: scale) else { break }
                    self.dispatcher.releaseKey(.f)
                    frameHook?()
                    guard await self.lockpickSleep(0.034, scale: scale) else { break }
                }
                self.dispatcher.releaseKey(.f)
            }
            return
        }

        autoLockpickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runGrandmasterGoldSolver(scale: scale, frameHook: frameHook)
        }
    }

    private func runGrandmasterGoldSolver(scale: Double, frameHook: (() -> Void)?) async {
        var attempt = 0

        repeat {
            attempt += 1
            let arc = max(240, settings.lockpickArcMickeys)
            let maxSweepSpan = Int((Double(arc) * 1.38).rounded())
            let rttSec = min(max(Double(livePingMsProvider()) / 1000.0, 0.055), 0.520)

            // Phase 0: Anchor bobby pin hard at -90° & sample 3 idle frames to calibrate live noise floor
            autoLockpickStatus = "Pha 1: Chuẩn gốc -90° & lọc nhiễu môi trường..."
            autoLockpickAngleDeg = -90
            autoLockpickRotationPct = 0
            lockpickVisionSensor.resetSamples()
            dispatcher.sendRawMouseDelta(dx: -(arc + 420), dy: 0)
            for _ in 0..<3 {
                frameHook?()
                guard await lockpickSleep(max(0.024, rttSec * 0.22), scale: scale) else {
                    dispatcher.releaseKey(.f)
                    return
                }
            }
            frameHook?()

            let noiseFloor = lockpickVisionSensor.measureIdleNoiseFloor()
            let initialGlobal = lockpickVisionSensor.latestSample()?.globalPatch ?? []
            let zoneThreshold: Float = max(0.35, noiseFloor * 1.65 + 0.30)

            var currentX = 0
            var bestX = 0
            var bestScore: Float = 0
            var cancelled = false
            var unlockedEarly = false

            // Fallback if stream has not delivered CVPixelBuffers yet: smooth feather sweep
            if lockpickVisionSensor.latestSample() == nil {
                autoLockpickStatus = "Quét mịn nhấp F toàn cung 180°..."
                for i in 0...36 {
                    lockpickMovePick(to: Int((Double(arc) * Double(i) / 36.0).rounded()), currentX: &currentX, displayArc: arc)
                    dispatcher.pressKey(.f)
                    frameHook?()
                    guard await lockpickSleep(0.044, scale: scale) else { cancelled = true; break }
                    dispatcher.releaseKey(.f)
                    frameHook?()
                    guard await lockpickSleep(0.024, scale: scale) else { cancelled = true; break }
                }
                dispatcher.releaseKey(.f)
                if !cancelled { stopAutoLockpick(statusMessage: "Hoàn tất chu kỳ quét — Bấm lại nếu cần") }
                return
            }

            // Phase 1: Clamp-proof monotonic left-to-right scan (never hits +90° clamp before reaching sweet spot!)
            let coarseStep = max(18, Int((Double(arc) / 17.0).rounded()))
            var x = coarseStep / 2
            while x <= maxSweepSpan {
                guard let sc = await lockpickPulseProbe(
                    at: x, currentX: &currentX, displayArc: arc,
                    pulseSec: 0.036, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                ) else {
                    cancelled = true; break
                }
                if lockpickVisionSensor.didLockScreenClose(initialGlobalPatch: initialGlobal, noiseFloor: noiseFloor) {
                    unlockedEarly = true; break
                }
                if sc > bestScore { bestScore = sc; bestX = x }
                if sc >= zoneThreshold {
                    bestX = x; bestScore = sc
                    // Climb only while strictly rising so hitting +90° right clamp never inflates `currentX`
                    while x + coarseStep <= maxSweepSpan {
                        guard let nextSc = await lockpickPulseProbe(
                            at: x + coarseStep, currentX: &currentX, displayArc: arc,
                            pulseSec: 0.036, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                        ) else {
                            cancelled = true; break
                        }
                        if lockpickVisionSensor.didLockScreenClose(initialGlobalPatch: initialGlobal, noiseFloor: noiseFloor) {
                            unlockedEarly = true; break
                        }
                        if nextSc > bestScore + max(0.35, bestScore * 0.06) {
                            bestScore = nextSc
                            x += coarseStep
                            bestX = x
                        } else {
                            break
                        }
                    }
                    break
                }
                x += coarseStep
            }
            if cancelled { dispatcher.releaseKey(.f); return }
            if unlockedEarly {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                stopAutoLockpick(statusMessage: "ĐÃ MỞ KHÓA THÀNH CÔNG!")
                showToast("Đã cậy mở khóa thành công!")
                return
            }

            // Re-zero against -90° left stop before precision parabolic refinement to guarantee 0px clamp drift
            autoLockpickStatus = "Pha 2: Nội suy Parabol khóa tâm Vàng (< 0.4°)..."
            lockpickReanchor(to: bestX, currentX: &currentX, displayArc: arc)
            frameHook?()
            guard await lockpickSleep(0.020, scale: scale) else { dispatcher.releaseKey(.f); return }
            guard let refreshedCenter = await lockpickPulseProbe(
                at: bestX, currentX: &currentX, displayArc: arc,
                pulseSec: 0.038, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
            ) else {
                dispatcher.releaseKey(.f); return
            }
            bestScore = refreshedCenter

            // Phase 2: 3-Point Parabolic Peak Jump + Plateau-Midpoint Centering (12px -> 4px -> 2px)
            for bracket in [max(8, arc / 40), max(3, arc / 120), 2] {
                let leftCandidate = max(0, bestX - bracket)
                let rightCandidate = bestX + bracket
                let sC = bestScore
                guard let sL = await lockpickPulseProbe(
                    at: leftCandidate, currentX: &currentX, displayArc: arc,
                    pulseSec: 0.038, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                ), let sR = await lockpickPulseProbe(
                    at: rightCandidate, currentX: &currentX, displayArc: arc,
                    pulseSec: 0.038, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                ) else {
                    cancelled = true; break
                }
                if lockpickVisionSensor.didLockScreenClose(initialGlobalPatch: initialGlobal, noiseFloor: noiseFloor) {
                    unlockedEarly = true; break
                }

                let plateauEps = max(0.08, sC * 0.018)
                if sL > sC + plateauEps && sL >= sR {
                    bestX = leftCandidate; bestScore = sL
                } else if sR > sC + plateauEps && sR >= sL {
                    bestX = rightCandidate; bestScore = sR
                } else {
                    let denom = 2.0 * sC - sL - sR
                    if denom > 0.04 {
                        let shift = Double(bracket) * 0.5 * Double(sR - sL) / Double(denom)
                        let jumped = max(0, bestX + Int(shift.rounded()))
                        if jumped != bestX {
                            guard let sJ = await lockpickPulseProbe(
                                at: jumped, currentX: &currentX, displayArc: arc,
                                pulseSec: 0.038, rttSec: rttSec, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                            ) else {
                                cancelled = true; break
                            }
                            if sJ >= bestScore - plateauEps {
                                bestX = jumped
                                bestScore = max(bestScore, sJ)
                            }
                        }
                    }
                }
            }
            if cancelled { dispatcher.releaseKey(.f); return }
            if unlockedEarly {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                stopAutoLockpick(statusMessage: "ĐÃ MỞ KHÓA VÀNG THÀNH CÔNG!")
                showToast("Đã cậy mở khóa thành công!")
                return
            }

            // Phase 3: Closed-Loop Micro-Fan Feather-Drive (tracks ±1..3px dynamically if sweet spot shifts!)
            lockpickMovePick(to: bestX, currentX: &currentX, displayArc: arc)
            autoLockpickStatus = "Pha 3: Đẩy bung chốt Vàng tại \(autoLockpickAngleDeg)°!"
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()

            let dither = [0, 1, -1, 2, -2, 0, 1, -1, 3, -3, 0]
            for b in 0..<20 {
                let off = dither[b % dither.count]
                let target = max(0, bestX + off)
                guard let driveScore = await lockpickPulseProbe(
                    at: target, currentX: &currentX, displayArc: arc,
                    pulseSec: 0.056, rttSec: rttSec * 0.45, noiseFloor: noiseFloor, scale: scale, frameHook: frameHook
                ) else {
                    cancelled = true; break
                }
                if off != 0 && driveScore > bestScore + max(0.06, bestScore * 0.025) {
                    bestScore = driveScore
                    bestX = target
                }
                if lockpickVisionSensor.didLockScreenClose(initialGlobalPatch: initialGlobal, noiseFloor: noiseFloor) {
                    unlockedEarly = true
                    break
                }
            }
            if cancelled { dispatcher.releaseKey(.f); return }
            if unlockedEarly {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                stopAutoLockpick(statusMessage: "ĐÃ MỞ KHÓA VÀNG THÀNH CÔNG!")
                showToast("Đã cậy mở khóa thành công!")
                return
            }

            if settings.autoLockpickRetryLoop {
                autoLockpickStatus = "Đang quét lại tâm RNG mới (Lần \(attempt + 1))..."
                guard await lockpickSleep(0.30, scale: scale) else { break }
            }
        } while !Task.isCancelled && autoLockpickRunning && settings.autoLockpickRetryLoop

        dispatcher.releaseKey(.f)
        if !Task.isCancelled && autoLockpickRunning {
            stopAutoLockpick(statusMessage: "Đã hoàn tất lượt cậy tại \(autoLockpickAngleDeg)° — Bấm lại nếu đổi ổ")
        }
    }

    func toggleInvShift() {
        invShiftActive.toggle()
        if invShiftActive { dispatcher.pressKey(.shift) } else { dispatcher.releaseKey(.shift) }
    }

    func toggleInvCtrl() {
        inspectInfoPulseWorkItem?.cancel()
        inspectInfoPulseWorkItem = nil
        invCtrlActive.toggle()
        if invCtrlActive { dispatcher.pressKey(.ctrl) } else { dispatcher.releaseKey(.ctrl) }
    }

    /// 1-tap full weapon/item details inspector (`ctrl + hold for more` in SCUM):
    /// holds Ctrl cleanly for 4 seconds so the player can read full gun stats / caliber / attachments / calories
    /// with zero keyboard or trackpad, and auto-releases Ctrl safely!
    func toggleInspectDetailsInfo() {
        inspectInfoPulseWorkItem?.cancel()
        inspectInfoPulseWorkItem = nil
        if invCtrlActive {
            invCtrlActive = false
            dispatcher.releaseKey(.ctrl)
            showToast("Đã tắt xem chi tiết")
            return
        }
        invCtrlActive = true
        dispatcher.pressKey(.ctrl)
        showToast("Đang hiện chi tiết súng/đồ (4s)")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.inspectInfoPulseWorkItem = nil
            if self.invCtrlActive {
                self.invCtrlActive = false
                self.dispatcher.releaseKey(.ctrl)
            }
        }
        inspectInfoPulseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    func startContinuousScroll(notches: Int) {
        if scrollRepeatTimer != nil && activeScrollDirection == notches { return }
        stopContinuousScroll()
        activeScrollDirection = notches
        dispatcher.scrollWheel(notches: notches)
        scrollRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.dispatcher.scrollWheel(notches: notches)
            }
        }
    }

    func stopContinuousScroll() {
        scrollRepeatTimer?.invalidate()
        scrollRepeatTimer = nil
        activeScrollDirection = nil
    }

    func updateButtonPosition(_ id: ScumHudButtonID, normalized: ScumNormalizedPoint) {
        let clamped = ScumNormalizedPoint(
            x: min(max(normalized.x, 0.04), 0.96),
            y: min(max(normalized.y, 0.14), 0.96)
        )
        settings.customPositions[id.rawValue] = clamped
        saveSettings()
    }

    func resetLayoutPositions() {
        settings.customPositions.removeAll()
        saveSettings()
        showToast("Đã đặt lại vị trí nút mặc định")
    }

    func applyControlPreset(_ preset: ScumArkControlPreset) {
        switch preset {
        case .arkBalanced:
            settings.fpsSensitivity = 1.65
            settings.verticalLookRatio = 0.56
            settings.arkCameraInertia = true
            settings.arkInertiaStrength = 1.0
            settings.leftStickZoneWidth = 0.38
            settings.rightTapAttack = false
            settings.cleanMinimalHud = true
            settings.floatingLeftStick = true
            settings.joystickAutoSprint = true
        case .fastPvP:
            settings.fpsSensitivity = 2.35
            settings.verticalLookRatio = 0.50
            settings.arkCameraInertia = true
            settings.arkInertiaStrength = 0.70
            settings.leftStickZoneWidth = 0.34
            settings.rightTapAttack = false
            settings.cleanMinimalHud = true
            settings.floatingLeftStick = true
            settings.joystickAutoSprint = true
        case .precisionAim:
            settings.fpsSensitivity = 1.15
            settings.verticalLookRatio = 0.62
            settings.arkCameraInertia = false
            settings.arkInertiaStrength = 0.50
            settings.leftStickZoneWidth = 0.40
            settings.rightTapAttack = false
            settings.cleanMinimalHud = true
            settings.floatingLeftStick = true
            settings.joystickAutoSprint = true
        }
        saveSettings()
        refreshGyroState()
        showToast("Đã áp dụng cấu hình \(preset.title)")
    }

    func resetAllSettingsToDefaults() {
        let keptSector = settings.currentMapSector
        let keptNeed = settings.preferredLootNeed
        settings = ScumArkSettings()
        settings.currentMapSector = keptSector
        settings.preferredLootNeed = keptNeed
        saveSettings()
        refreshGyroState()
        showToast("Đã khôi phục toàn bộ cài đặt ARK mặc định")
    }

    func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
        syncHackEngineState()
        onVisualHackChanged?(settings.hackVisualMode, settings.hackNightVisionIntensity)
    }

    func openVipHackSheet(tab: Int = 0) {
        if showLockpickPanel || autoLockpickRunning {
            stopAutoLockpick()
            showLockpickPanel = false
        }
        showLootRadarSheet = false
        showSettingsSheet = false
        showChatSheet = false
        showExtraDrawer = false
        vipHackTab = min(max(tab, 0), 4)
        showVipHackSheet = true
    }

    func selectRecoilWeaponPreset(_ preset: ScumRecoilWeaponPreset) {
        settings.hackRecoilWeapon = preset
        if preset != .custom {
            settings.hackNoRecoilVertical = preset.defaultVerticalPerTick
            settings.hackNoRecoilHorizontal = preset.defaultHorizontalPerTick
        }
        saveSettings()
        showToast("Đã chọn kìm tâm \(preset.label)")
    }

    func applyFullPvpHackCombo() {
        settings.hackEspEnabled = true
        settings.hackFullScreenEnemyTracer = true
        settings.hackLootItemEspEnabled = true
        settings.hackAimbotEnabled = true
        settings.hackAimbotActivation = .adsOrFire
        settings.hackAimbotBone = .head
        settings.hackTriggerbotEnabled = true
        settings.hackTriggerbotRequireAds = true
        settings.hackNoRecoilEnabled = true
        if settings.hackCrosshairStyle == .off {
            settings.hackCrosshairStyle = .redDot
        }
        if settings.hackDigitalScopeMode == .off {
            settings.hackDigitalScopeMode = .ads4x
        }
        settings.hackAutoSpamFEnabled = true
        saveSettings()
        showToast("Đã bật Full Combo Hack PvP + Quét Địch & Đồ")
    }

    func disableAllHacks() {
        settings.hackEspEnabled = false
        settings.hackFullScreenEnemyTracer = false
        settings.hackLootItemEspEnabled = false
        settings.hackAimbotEnabled = false
        settings.hackTriggerbotEnabled = false
        settings.hackNoRecoilEnabled = false
        settings.hackRapidFireEnabled = false
        settings.hackVisualMode = .off
        settings.hackCrosshairStyle = .off
        settings.hackDigitalScopeMode = .off
        settings.hackAutoSpamFEnabled = false
        detectedTargets.removeAll()
        digitalScopeCGImage = nil
        saveSettings()
        showToast("Đã tắt toàn bộ Hack")
    }

    /// Works on ALL servers (including Official Online PvP): rapidly pulses F and sweeps double-clicks
    /// down SCUM's left VICINITY loot column (`x: 0.12..0.18, y: 0.22..0.76`) to vacuum nearby items into backpack!
    func triggerAutoLootVicinitySweep() {
        showVipHackSheet = false
        dispatcher.tapKey(.f)
        let openedHere = (overlayMode == .fps)
        if openedHere {
            triggerInventoryTab(ignoreDebounce: true)
        }
        let rows: [CGFloat] = [0.22, 0.30, 0.38, 0.46, 0.54, 0.62, 0.70, 0.78]
        for (idx, ny) in rows.enumerated() {
            let delay = (openedHere ? 0.14 : 0.02) + Double(idx) * 0.045
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let normPt = CGPoint(x: 0.13, y: ny)
                let streamPt = CGPoint(x: normPt.x * 1920.0, y: normPt.y * 1080.0)
                self.dispatcher.anchorAndTeleportCursor(to: streamPt, normalizedPoint: normPt)
                self.dispatcher.doubleTapMouse(1)
            }
        }
        showToast("Đang tự động gom sạch đồ quanh người (Vicinity)")
    }

    /// Executes 1 or more SCUM `#SpawnItem` / `#SpawnVehicle` / `#ShowOtherPlayerInfo` / `#Teleport` commands via chat (`T`).
    func executeScumAdminCommands(_ commands: [String], label: String) {
        guard !commands.isEmpty else { return }
        showVipHackSheet = false
        for (index, cmd) in commands.enumerated() {
            let delay = Double(index) * 0.42
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.dispatcher.sendChatMessage(cmd)
            }
        }
        showToast("Đã nạp lệnh Hack: \(label)")
    }

    /// Converts the currently pinned Loot POI (or nearest POI) from 0..5 grid space into SCUM Unreal world coordinates (`#Teleport X Y 0`).
    func teleportToPinnedOrNearestLoot() {
        let targetPoi: ScumMapPOI
        if let pinned = pinnedLootWaypoint?.poi {
            targetPoi = pinned
        } else if let nearest = ScumLootIntelligenceDB.nearestPOIs(
            fromGridX: playerGridX,
            gridY: playerGridY,
            category: settings.preferredLootNeed,
            limit: 1
        ).first?.poi {
            targetPoi = nearest
        } else {
            return
        }
        // SCUM 15.2km x 15.2km island world coordinate mapping (cm/m scale centered around B2)
        let worldX = Int(((2.50 - targetPoi.gridX) * 304_000.0).rounded())
        let worldY = Int(((2.50 - targetPoi.gridY) * 304_000.0).rounded())
        setPlayerPosition(gridX: targetPoi.gridX, gridY: targetPoi.gridY, showFeedback: false)
        executeScumAdminCommands(["#Teleport \(worldX) \(worldY) 0"], label: "Dịch chuyển tới \(targetPoi.shortLabel)")
    }

    func setCombatFireHeld(_ held: Bool) {
        isHoldingFireButton = held
        recoilRemainderX = 0
        recoilRemainderY = 0
        if held {
            rapidFirePhaseDown = true
            lastRapidFireToggleAt = ProcessInfo.processInfo.systemUptime
            dispatcher.pressMouse(1)
        } else {
            rapidFirePhaseDown = false
            dispatcher.releaseMouse(1)
        }
        syncHackEngineState()
    }

    func setInteractButtonHeld(_ held: Bool) {
        isHoldingInteractButton = held
        if held {
            if settings.hackAutoSpamFEnabled {
                lastSpamFAt = ProcessInfo.processInfo.systemUptime
                dispatcher.tapKey(.f)
            } else {
                dispatcher.pressKey(.f)
            }
        } else {
            dispatcher.releaseKey(.f)
        }
        syncHackEngineState()
    }

    var shouldRunAimbotNow: Bool {
        guard settings.hackAimbotEnabled, overlayMode == .fps, !isDrivingMode else { return false }
        switch settings.hackAimbotActivation {
        case .onFire:    return isHoldingFireButton
        case .onAds:     return isAdsActive
        case .adsOrFire: return isAdsActive || isHoldingFireButton
        case .always:    return true
        }
    }

    func syncHackEngineState() {
        let inFps = isEnabled && overlayMode == .fps && !isDrivingMode && !isEditingLayout
        let needVisionTargets = inFps && (settings.hackEspEnabled || settings.hackFullScreenEnemyTracer || settings.hackAimbotEnabled || settings.hackTriggerbotEnabled)
        let needLootScan = inFps && settings.hackLootItemEspEnabled
        let activeScopeZoom: Double = (inFps && settings.hackDigitalScopeMode.isActive(isAdsActive: isAdsActive))
            ? settings.hackDigitalScopeMode.zoomFactor
            : 0.0
        let fovNorm = min(max(settings.hackAimbotFovPt / 750.0, 0.045), 0.25)
        aimbotVisionSensor.configure(
            scanTargets: needVisionTargets,
            fullScreenEnemyScan: inFps && settings.hackFullScreenEnemyTracer,
            scanLootItems: needLootScan,
            fovRadiusNorm: fovNorm,
            scopeZoomFactor: activeScopeZoom
        )
        if !needVisionTargets && !needLootScan && !detectedTargets.isEmpty {
            detectedTargets.removeAll()
        }
        if activeScopeZoom <= 1.05 && digitalScopeCGImage != nil {
            digitalScopeCGImage = nil
        }

        let needCombatLoop = inFps && (
            (isHoldingFireButton && (settings.hackNoRecoilEnabled || settings.hackRapidFireEnabled))
            || (isHoldingInteractButton && settings.hackAutoSpamFEnabled)
            || shouldRunAimbotNow
            || settings.hackTriggerbotEnabled
        )
        if needCombatLoop {
            if combatHackTimer == nil {
                combatHackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.stepCombatHackTick()
                    }
                }
            }
        } else {
            combatHackTimer?.invalidate()
            combatHackTimer = nil
        }
    }

    func stepCombatHackTick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isEnabled, overlayMode == .fps, !isDrivingMode, !isEditingLayout else { return }

        // 1. Rapid-Fire Semi-Auto Macro (~18 CPS pulse while holding Fire)
        if isHoldingFireButton && settings.hackRapidFireEnabled {
            if (now - lastRapidFireToggleAt) >= 0.028 {
                lastRapidFireToggleAt = now
                rapidFirePhaseDown.toggle()
                if rapidFirePhaseDown {
                    dispatcher.pressMouse(1)
                } else {
                    dispatcher.releaseMouse(1)
                }
            }
        }

        // 2. Auto-Spam F Fast-Loot / Chop Macro (25Hz pulse while holding F)
        if isHoldingInteractButton && settings.hackAutoSpamFEnabled {
            if (now - lastSpamFAt) >= 0.040 {
                lastSpamFAt = now
                dispatcher.tapKey(.f)
            }
        }

        var totalDx: Int = 0
        var totalDy: Int = 0

        // 3. 60Hz Weapon No-Recoil Compensation
        if isHoldingFireButton && settings.hackNoRecoilEnabled {
            let vPull = settings.hackRecoilWeapon == .custom
                ? settings.hackNoRecoilVertical
                : settings.hackNoRecoilVertical
            let hPull = settings.hackRecoilWeapon == .custom
                ? settings.hackNoRecoilHorizontal
                : settings.hackNoRecoilHorizontal
            recoilRemainderX += hPull
            recoilRemainderY += vPull * (settings.invertY ? -1.0 : 1.0)
            let rDx = Int(recoilRemainderX.rounded(.towardZero))
            let rDy = Int(recoilRemainderY.rounded(.towardZero))
            recoilRemainderX -= Double(rDx)
            recoilRemainderY -= Double(rDy)
            totalDx += rDx
            totalDy += rDy
        }

        // 4. 60Hz Computer-Vision AI Aimbot & Triggerbot (locks strictly onto enemy targets, never loot items)
        let currentTargets = (detectedTargets.isEmpty ? aimbotVisionSensor.currentTargets() : detectedTargets).filter { $0.kind == .enemy }
        if let primary = currentTargets.first {
            let targetPt = (settings.hackAimbotBone == .head) ? primary.headPointNorm : primary.chestPointNorm
            let errX = Double(targetPt.x) - 0.50
            let errY = Double(targetPt.y) - 0.50

            if shouldRunAimbotNow {
                let strength = min(max(settings.hackAimbotStrength, 0.15), 1.0)
                let rawAimDx = errX * 150.0 * strength
                let rawAimDy = errY * 115.0 * strength * (settings.invertY ? -1.0 : 1.0)
                let clampedAimDx = min(max(Int(rawAimDx.rounded()), -28), 28)
                let clampedAimDy = min(max(Int(rawAimDy.rounded()), -24), 24)
                totalDx += clampedAimDx
                totalDy += clampedAimDy
            }

            if settings.hackTriggerbotEnabled,
               !isHoldingFireButton,
               (!settings.hackTriggerbotRequireAds || isAdsActive) {
                let hitBox = primary.boundingBoxNorm.insetBy(dx: -0.010, dy: -0.010)
                let onCrosshair = hitBox.contains(CGPoint(x: 0.50, y: 0.50)) || hypot(errX, errY) <= 0.024
                if onCrosshair && (now - lastTriggerbotShotAt) >= 0.095 {
                    lastTriggerbotShotAt = now
                    dispatcher.tapMouse(1)
                }
            }
        }

        if totalDx != 0 || totalDy != 0 {
            dispatcher.sendMouseDelta(dx: totalDx, dy: totalDy)
        }
    }

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.settingsKey),
              let decoded = try? JSONDecoder().decode(ScumArkSettings.self, from: data) else {
            return
        }
        settings = decoded
    }

    func showToast(_ message: String) {
        toastWorkItem?.cancel()
        toastText = message
        let work = DispatchWorkItem { [weak self] in
            self?.toastText = nil
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func releaseMovementAndCombatStates() {
        if isHoldingFireButton { setCombatFireHeld(false) }
        if isHoldingInteractButton { setInteractButtonHeld(false) }
        if autoRunActive { setAutoRun(false) }
        if adsToggledOn { toggleADSLock() }
        if leanState != .none { toggleLean(.none) }
        if slowWalkActive { toggleSlowWalk() }
        drivingGasHeld = false
        drivingReverseHeld = false
        updateMovementTelemetry(forward: 0, strafe: 0, paceGear: 0)
        dispatcher.setJoystickKeys([])
        releaseInventoryStates()
        syncHackEngineState()
    }

    private func releaseInventoryStates() {
        stopContinuousScroll()
        if dragDropHolding { setDragDropHold(false) }
        if dragLockActive { setDragLock(false) }
        if lockpickHoldingF { setLockpickHold(false) }
        if invShiftActive { toggleInvShift() }
        if invCtrlActive { toggleInvCtrl() }
    }

    /// Releases wire-level keyboard/mouse/gyro resources immediately without mutating SwiftUI
    /// `@Published` properties synchronously (safe to call from `dismantleUIView` / `layoutSubviews`).
    func releaseWireInputsOnly() {
        inventoryWatcher.disarm()
        postInteractPromptWorkItem?.cancel()
        postInteractPromptWorkItem = nil
        focusCompassWorkItem?.cancel()
        focusCompassWorkItem = nil
        inspectInfoPulseWorkItem?.cancel()
        inspectInfoPulseWorkItem = nil
        autoLockpickTask?.cancel()
        autoLockpickTask = nil
        lockpickVisionSensor.setEnabled(false)
        stopContinuousScroll()
        deadReckoningTimer?.invalidate()
        deadReckoningTimer = nil
        activeMoveForwardAxis = 0
        activeMoveStrafeAxis = 0
        activeMovePaceGear = 0
        drivingGasHeld = false
        drivingReverseHeld = false
        isHoldingADSButton = false
        if gyroRunning {
            gyroRunning = false
            motionManager.stopDeviceMotionUpdates()
        }
        dispatcher.releaseAll()
    }

    func resetPublishedToggleFlags() {
        if postInteractLootPromptVisible { postInteractLootPromptVisible = false }
        if autoRunActive { autoRunActive = false }
        if adsToggledOn { adsToggledOn = false }
        if leanState != .none { leanState = .none }
        if micActive { micActive = false }
        if slowWalkActive { slowWalkActive = false }
        if dragDropHolding { dragDropHolding = false }
        if dragLockActive { dragLockActive = false }
        if lockpickHoldingF { lockpickHoldingF = false }
        if autoLockpickRunning { autoLockpickRunning = false }
        if invShiftActive { invShiftActive = false }
        if invCtrlActive { invCtrlActive = false }
        refreshGyroState()
    }

    func releaseAllInputs() {
        releaseWireInputsOnly()
        resetPublishedToggleFlags()
    }

    func translateVietnameseToEnglish(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=vi&tl=en&dt=t&q=\(encoded)") else {
            return trimmed
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 4.0
            let (data, _) = try await URLSession.shared.data(for: request)
            if let root = try JSONSerialization.jsonObject(with: data) as? [Any],
               let sentences = root.first as? [Any] {
                let joined = sentences.compactMap { ($0 as? [Any])?.first as? String }.joined()
                if !joined.isEmpty { return joined }
            }
        } catch {
            // Fall back to original text if offline or rate-limited
        }
        return trimmed
    }
}

// MARK: - Unified UIKit Multi-Touch Surface (120Hz ARK-Mobile Feel)

private struct ScumArkTouchSurfaceRepresentable: UIViewRepresentable {
    @ObservedObject var store: ScumArkHudStore
    let safeInsets: EdgeInsets
    var touchGeometryProvider: (() -> NativeStreamTouchGeometry)?

    func makeUIView(context: Context) -> ScumArkTouchCanvasView {
        let view = ScumArkTouchCanvasView(store: store)
        view.geometryProvider = touchGeometryProvider
        view.hostSafeAreaInsets = UIEdgeInsets(
            top: safeInsets.top,
            left: safeInsets.leading,
            bottom: safeInsets.bottom,
            right: safeInsets.trailing
        )
        store.liveCanvas = view
        return view
    }

    func updateUIView(_ uiView: ScumArkTouchCanvasView, context: Context) {
        store.liveCanvas = uiView
        uiView.geometryProvider = touchGeometryProvider
        uiView.hostSafeAreaInsets = UIEdgeInsets(
            top: safeInsets.top,
            left: safeInsets.leading,
            bottom: safeInsets.bottom,
            right: safeInsets.trailing
        )
        uiView.syncFromStore()
    }

    static func dismantleUIView(_ uiView: ScumArkTouchCanvasView, coordinator: ()) {
        uiView.teardown()
    }
}

private final class ScumArkButtonNode: UIView {
    let buttonID: ScumHudButtonID
    private let bgView = UIView()
    private let borderLayer = CAShapeLayer()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()

    var isHighlightedState = false {
        didSet { updateAppearance() }
    }
    var isToggledActive = false {
        didSet { updateAppearance() }
    }
    var isEditingMode = false {
        didSet { updateAppearance() }
    }

    init(id: ScumHudButtonID) {
        self.buttonID = id
        super.init(frame: .zero)
        isUserInteractionEnabled = false

        bgView.clipsToBounds = true
        bgView.isUserInteractionEnabled = false
        addSubview(bgView)

        iconView.image = UIImage(systemName: id.symbolName)
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        iconView.layer.shadowColor = UIColor.black.cgColor
        iconView.layer.shadowOpacity = 0.75
        iconView.layer.shadowRadius = 2.0
        iconView.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(iconView)

        titleLabel.text = id.title
        titleLabel.textAlignment = .center
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.65
        titleLabel.layer.shadowColor = UIColor.black.cgColor
        titleLabel.layer.shadowOpacity = 0.85
        titleLabel.layer.shadowRadius = 1.5
        titleLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(titleLabel)

        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 1.0
        layer.addSublayer(borderLayer)

        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let d = min(bounds.width, bounds.height)
        bgView.frame = bounds
        bgView.layer.cornerRadius = d / 2
        borderLayer.frame = bounds
        borderLayer.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath

        let iconSize = d * 0.34
        iconView.frame = CGRect(x: (bounds.width - iconSize) / 2, y: d * 0.17, width: iconSize, height: iconSize)
        titleLabel.frame = CGRect(x: 3, y: d * 0.56, width: bounds.width - 6, height: d * 0.30)
    }

    private func updateAppearance() {
        let accent = buttonID.accentColor
        if isEditingMode {
            borderLayer.lineWidth = 1.4
            borderLayer.strokeColor = UIColor.systemCyan.cgColor
            borderLayer.lineDashPattern = [4, 3]
            bgView.backgroundColor = UIColor.systemCyan.withAlphaComponent(0.22)
            iconView.tintColor = .white
        } else {
            borderLayer.lineDashPattern = nil
            if isHighlightedState || isToggledActive {
                borderLayer.lineWidth = 1.5
                borderLayer.strokeColor = accent.withAlphaComponent(0.92).cgColor
                bgView.backgroundColor = accent.withAlphaComponent(0.36)
                iconView.tintColor = .white
                transform = isHighlightedState ? CGAffineTransform(scaleX: 0.91, y: 0.91) : .identity
            } else {
                // Keep menu shortcuts easy to spot against the stream.
                borderLayer.lineWidth = 1.0
                let usesAccent = buttonID.isBottomShortcut || buttonID == .fireRight || buttonID == .fireLeft || buttonID == .ads
                borderLayer.strokeColor = usesAccent
                    ? accent.withAlphaComponent(0.55).cgColor
                    : UIColor.white.withAlphaComponent(0.34).cgColor
                bgView.backgroundColor = UIColor.black.withAlphaComponent(buttonID.isBottomShortcut ? 0.62 : 0.28)
                iconView.tintColor = usesAccent
                    ? accent.withAlphaComponent(0.92)
                    : UIColor.white.withAlphaComponent(0.90)
                transform = .identity
            }
        }
    }
}

private final class ScumDrivingButtonNode: UIView {
    let buttonID: ScumDrivingButtonID
    private let bgView = UIView()
    private let borderLayer = CAShapeLayer()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()

    var isHighlightedState = false {
        didSet { updateAppearance() }
    }

    init(id: ScumDrivingButtonID) {
        self.buttonID = id
        super.init(frame: .zero)
        isUserInteractionEnabled = false

        bgView.clipsToBounds = true
        bgView.isUserInteractionEnabled = false
        addSubview(bgView)

        iconView.image = UIImage(systemName: id.symbolName)
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        iconView.layer.shadowColor = UIColor.black.cgColor
        iconView.layer.shadowOpacity = 0.75
        iconView.layer.shadowRadius = 2.0
        iconView.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(iconView)

        titleLabel.text = id.title
        titleLabel.textAlignment = .center
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 9.5, weight: .bold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.65
        titleLabel.layer.shadowColor = UIColor.black.cgColor
        titleLabel.layer.shadowOpacity = 0.85
        titleLabel.layer.shadowRadius = 1.5
        titleLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(titleLabel)

        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 1.1
        layer.addSublayer(borderLayer)

        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let d = min(bounds.width, bounds.height)
        bgView.frame = bounds
        bgView.layer.cornerRadius = d / 2
        borderLayer.frame = bounds
        borderLayer.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath

        let iconSize = d * 0.34
        iconView.frame = CGRect(x: (bounds.width - iconSize) / 2, y: d * 0.17, width: iconSize, height: iconSize)
        titleLabel.frame = CGRect(x: 3, y: d * 0.56, width: bounds.width - 6, height: d * 0.30)
    }

    private func updateAppearance() {
        let accent = buttonID.accentColor
        if isHighlightedState {
            borderLayer.lineWidth = 1.6
            borderLayer.strokeColor = accent.withAlphaComponent(0.95).cgColor
            bgView.backgroundColor = accent.withAlphaComponent(0.38)
            iconView.tintColor = .white
            transform = CGAffineTransform(scaleX: 0.91, y: 0.91)
        } else {
            borderLayer.lineWidth = 1.0
            let isPrimaryPedal = (buttonID == .gas || buttonID == .brakeReverse || buttonID == .steerLeft || buttonID == .steerRight)
            borderLayer.strokeColor = isPrimaryPedal
                ? accent.withAlphaComponent(0.56).cgColor
                : UIColor.white.withAlphaComponent(0.34).cgColor
            bgView.backgroundColor = UIColor.black.withAlphaComponent(0.30)
            iconView.tintColor = isPrimaryPedal
                ? accent.withAlphaComponent(0.94)
                : UIColor.white.withAlphaComponent(0.90)
            transform = .identity
        }
    }
}

final class ScumArkTouchCanvasView: UIView {
    private enum TouchRole {
        case joystick(origin: CGPoint)
        case look(lastPoint: CGPoint, startPoint: CGPoint, startTime: TimeInterval, moved: Bool)
        case lockpickSniper(lastPoint: CGPoint)
        case button(id: ScumHudButtonID, lastPoint: CGPoint)
        case drivingButton(id: ScumDrivingButtonID)
        case editDrag(id: ScumHudButtonID)
        case trackpad(lastPoint: CGPoint, startPoint: CGPoint, startTime: TimeInterval, moved: Bool)
        case directTouch(startScreen: CGPoint, startStream: CGPoint, startTime: TimeInterval, moved: Bool, isRepeatTap: Bool)
        case hotbarSlot(key: ScumPCKey)
    }

    private let store: ScumArkHudStore
    var geometryProvider: (() -> NativeStreamTouchGeometry)?
    private var roles: [ObjectIdentifier: TouchRole] = [:]
    private var buttonNodes: [ScumHudButtonID: ScumArkButtonNode] = [:]
    private var drivingNodes: [ScumDrivingButtonID: ScumDrivingButtonNode] = [:]
    private var hotbarButtons: [(ScumPCKey, UIView, UILabel)] = []

    // Dynamic ARK-Mobile Floating Joystick Visuals
    private let stickBaseRing = UIView()
    private let stickKnob = UIView()
    private let stickLockPill = UILabel()
    private var stickOrigin: CGPoint = .zero
    private var stickActive = false
    private var stickInLockZone = false
    private var stickSprintLatched = false
    private var currentJoystickPaceGear: Int = 0 // 0=idle, 1=walk, 2=jog, 3=maxSprint (SCUM Scroll-Wheel Pace)
    private var tabRadialWorkItem: DispatchWorkItem?
    private var tabRadialHeld = false
    private var crouchProneWorkItem: DispatchWorkItem?
    private var crouchProneTriggered = false
    private var reloadCheckWorkItem: DispatchWorkItem?
    private var reloadCheckTriggered = false

    // Inventory Mode: Trackpad & Direct 1:1 Finger Drag-and-Drop tracking
    private var trackpadTouches: [UITouch] = []
    private var lastTwoFingerMidY: CGFloat?
    private var twoFingerMoved = false
    private var twoFingerStartTime: TimeInterval = 0
    private var twoFingerScrollRemainder: CGFloat = 0
    private var lastTrackpadTapTime: TimeInterval = 0
    private var lastTrackpadTapPoint: CGPoint = .zero
    private var oneFingerDragTouchId: ObjectIdentifier?

    // Direct 1:1 Finger Loot state (with UE4 Slate 60fps fast-flick pickup & drop priming)
    private let directTouchRing = UIView()
    private var directAckedPixel: (x: Int, y: Int) = (0, 0)
    private var directLatestTargetPixel: (x: Int, y: Int) = (0, 0)
    private var directDragTouchId: ObjectIdentifier?
    private var directDragActive = false
    private var directDragPriming = false
    private var directRightClickTriggered = false
    private var directRightClickMenuSlid = false
    private var directHoldInspectWorkItem: DispatchWorkItem?
    private var directHoldInspectActive = false
    private var directHoldRightClickWorkItem: DispatchWorkItem?
    private var directRightClickTapWorkItem: DispatchWorkItem?
    private var directPendingTapWorkItem: DispatchWorkItem?
    private var directPendingTapAction: (() -> Void)?
    private var directDragCatchupWorkItem: DispatchWorkItem?
    private var directDropReleaseWorkItem: DispatchWorkItem?
    private var directDropNestedReleaseWorkItem: DispatchWorkItem?
    private var directPendingDropRelease = false
    private var timedDragTask: Task<Void, Never>?
    private var timedDragGeneration: Int = 0
    private var activePressedButtons: Set<ScumHudButtonID> = []
    private var activePressedDrivingButtons: Set<ScumDrivingButtonID> = []
    private var lastDirectTapTime: TimeInterval = 0
    private var lastDirectTapScreenPoint: CGPoint = .zero

    // ARK Mobile Direct Camera Rotation Engine (sub-pixel residual accumulator + 60/120Hz exponential inertia glide)
    private var lookResidualX: CGFloat = 0
    private var lookResidualY: CGFloat = 0
    private var lookVelX: CGFloat = 0
    private var lookVelY: CGFloat = 0
    private var lastLookMoveAt: TimeInterval = 0
    private var inertiaVelX: CGFloat = 0
    private var inertiaVelY: CGFloat = 0
    private var lastInertiaTimestamp: CFTimeInterval = 0
    nonisolated(unsafe) private var inertiaDisplayLink: CADisplayLink?

    /// Subtle pro trackpad acceleration: pinpoint precision for small tweaks, fast sweep across
    /// Vicinity -> Backpack in a single short thumb flick.
    static func acceleratedTrackpadDelta(dx: CGFloat, dy: CGFloat, sensitivity: CGFloat) -> CGPoint {
        let speed = hypot(dx, dy)
        let accel: CGFloat = speed <= 4.0 ? 1.0 : min(2.4, 1.0 + (speed - 4.0) * 0.085)
        let factor = sensitivity * accel
        return CGPoint(x: dx * factor, y: dy * factor)
    }

    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    private var lastRenderedHotbarFull = false
    private var lastRenderedInventoryMode = false
    private var lastRenderedDrivingMode = false
    private var lastRenderedDirectFingerMode = true
    private var lastRenderedLockpickPanel = false
    private var lastBoundsSize: CGSize = .zero
    private var lastSafeInsets: UIEdgeInsets = .zero

    /// Safe area insets forwarded from SwiftUI's GeometryReader so `.ignoresSafeArea()` on the
    /// full-screen canvas never drops hardware Dynamic Island / Notch insets.
    var hostSafeAreaInsets: UIEdgeInsets = .zero {
        didSet {
            if hostSafeAreaInsets != oldValue {
                if !roles.isEmpty { cancelAllActiveTouches(deferPublishedReset: true) }
                syncFromStore()
            }
        }
    }

    /// Optional override used only by automated Simulator layout tests to simulate Dynamic Island insets.
    var testOverrideSafeAreaInsets: UIEdgeInsets? {
        didSet { syncFromStore() }
    }

    var renderedSafeLayoutRect: CGRect { safeLayoutRect }
    var renderedButtonFrames: [ScumHudButtonID: CGRect] {
        var result: [ScumHudButtonID: CGRect] = [:]
        for (id, node) in buttonNodes where !node.isHidden {
            result[id] = node.frame
        }
        return result
    }
    var renderedDrivingButtonFrames: [ScumDrivingButtonID: CGRect] {
        var result: [ScumDrivingButtonID: CGRect] = [:]
        for (id, node) in drivingNodes where !node.isHidden {
            result[id] = node.frame
        }
        return result
    }
    var renderedHotbarFrames: [CGRect] {
        hotbarButtons.compactMap { $0.1.isHidden ? nil : $0.1.frame }
    }
    var renderedStickFrame: CGRect { stickBaseRing.frame }

    private var rawHorizontalNotchInsets: (left: CGFloat, right: CGFloat) {
        if let override = testOverrideSafeAreaInsets {
            return (override.left, override.right)
        }
        let winInsets = ScumHardwareSafeArea.windowInsets(for: self)
        return (
            max(hostSafeAreaInsets.left, safeAreaInsets.left, winInsets.left),
            max(hostSafeAreaInsets.right, safeAreaInsets.right, winInsets.right)
        )
    }

    /// Maps any physical screen touch onto `[0..1, 0..1]` inside the rendered SCUM video frame,
    /// accounting for Notch-Safe Full-Screen (`chỉ chừa tai thỏ`), aspect-fit bars, and pinch zoom.
    func normalizedVideoPoint(for viewPoint: CGPoint) -> CGPoint {
        let viewSize = bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let geom = geometryProvider?() ?? NativeStreamTouchGeometry()
        let effectiveStreamSize = (geom.streamSize.width > 0 && geom.streamSize.height > 0)
            ? geom.streamSize
            : viewSize

        if store.settings.notchSafeFullScreen && geom.stretchToFill {
            let notch = rawHorizontalNotchInsets
            let activeWidth = max(1, viewSize.width - notch.left - notch.right)
            let localTouch = CGPoint(x: viewPoint.x - notch.left, y: viewPoint.y)
            let activeSize = CGSize(width: activeWidth, height: viewSize.height)
            let mapped = NativeTouchGeometry.streamPoint(
                touch: localTouch,
                viewSize: activeSize,
                streamSize: effectiveStreamSize,
                stretchToFill: true,
                zoomScale: geom.zoomScale,
                zoomOffset: geom.zoomOffset,
                clamp: true
            )
            return CGPoint(
                x: min(max(mapped.x / effectiveStreamSize.width, 0), 1),
                y: min(max(mapped.y / effectiveStreamSize.height, 0), 1)
            )
        }

        let mapped = NativeTouchGeometry.streamPoint(
            touch: viewPoint,
            viewSize: viewSize,
            streamSize: effectiveStreamSize,
            stretchToFill: geom.stretchToFill,
            zoomScale: geom.zoomScale,
            zoomOffset: geom.zoomOffset,
            clamp: true
        )
        return CGPoint(
            x: min(max(mapped.x / effectiveStreamSize.width, 0), 1),
            y: min(max(mapped.y / effectiveStreamSize.height, 0), 1)
        )
    }

    func streamPixel(for viewPoint: CGPoint) -> CGPoint {
        let viewSize = bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let geom = geometryProvider?() ?? NativeStreamTouchGeometry()
        let effectiveStreamSize = (geom.streamSize.width > 0 && geom.streamSize.height > 0)
            ? geom.streamSize
            : viewSize
        let norm = normalizedVideoPoint(for: viewPoint)
        let scale = CGFloat(store.settings.directTouchScale)
        return CGPoint(
            x: norm.x * effectiveStreamSize.width * scale,
            y: norm.y * effectiveStreamSize.height * scale
        )
    }

    func simulateJoystickDrag(origin: CGPoint, to point: CGPoint) {
        stickActive = true
        stickOrigin = origin
        updateJoystickVisual(to: point)
    }

    func simulateJoystickRelease() {
        let shouldLock = stickInLockZone
        stickActive = false
        stickInLockZone = false
        stickSprintLatched = false
        currentJoystickPaceGear = 0
        stickLockPill.isHidden = true
        store.dispatcher.setJoystickKeys([])
        if shouldLock { store.setAutoRun(true) }
        syncFromStore()
    }

    var isJoystickSprintLatched: Bool { stickSprintLatched }
    var isStickActive: Bool { stickActive }
    var isDirectDragActive: Bool { directDragActive }
    var activeTouchRoleCount: Int { roles.count }

    func simulateButtonDown(_ id: ScumHudButtonID) { handleButtonDown(id) }
    func simulateButtonUp(_ id: ScumHudButtonID) { handleButtonUp(id) }
    func simulateDrivingButtonDown(_ id: ScumDrivingButtonID) { handleDrivingButtonDown(id) }
    func simulateDrivingButtonUp(_ id: ScumDrivingButtonID) { handleDrivingButtonUp(id) }

    /// Realistic timed async 1:1 finger drag-and-drop (used for live on-device testing of BOTH normal ~380ms drags
    /// and ultra-fast ~85ms flick drags over high-ping cloud streaming).
    func simulateTimedDirectFingerDrag(from start: CGPoint, to end: CGPoint, durationMs: Int = 380, steps: Int = 8) {
        timedDragTask?.cancel()
        timedDragGeneration += 1
        let gen = timedDragGeneration
        flushPendingDirectDragTransactions()
        let clampedDurMs = max(55, min(2000, durationMs))
        let clampedSteps = max(2, min(24, steps))
        let startNorm = normalizedVideoPoint(for: start)
        let startStream = streamPixel(for: start)
        let sx = Int(startStream.x.rounded())
        let sy = Int(startStream.y.rounded())

        directDragActive = true
        updateDirectTouchRing(at: start, grabbing: false)
        store.dispatcher.anchorAndTeleportCursor(to: startStream, normalizedPoint: startNorm)
        directAckedPixel = (sx, sy)
        directLatestTargetPixel = (sx, sy)

        timedDragTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.timedDragGeneration == gen {
                    self.directDragActive = false
                    self.directTouchRing.isHidden = true
                }
            }
            // Hover settle frame so UE4 Slate focuses the item slot before LMB Down
            let hoverMs = clampedDurMs <= 110 ? 18 : 32
            try? await Task.sleep(nanoseconds: UInt64(hoverMs) * 1_000_000)
            guard !Task.isCancelled else { return }

            self.updateDirectTouchRing(at: start, grabbing: true)
            self.store.dispatcher.pressMouse(1)

            // UE4 Slate 8px drag-initiation nudge inside the slot
            let endStream = self.streamPixel(for: end)
            let rawDx = Int(endStream.x.rounded()) - sx
            let rawDy = Int(endStream.y.rounded()) - sy
            let dist = hypot(Double(rawDx), Double(rawDy))
            if dist > 10.0 {
                let nx = Int((Double(rawDx) / dist * 8.0).rounded())
                let ny = Int((Double(rawDy) / dist * 8.0).rounded())
                if nx != 0 || ny != 0 {
                    self.directAckedPixel.x += nx
                    self.directAckedPixel.y += ny
                    self.store.dispatcher.sendRawMouseDelta(dx: nx, dy: ny)
                    let nudgeNorm = CGPoint(
                        x: min(max(startNorm.x + CGFloat(nx) / 1920.0, 0), 1),
                        y: min(max(startNorm.y + CGFloat(ny) / 1080.0, 0), 1)
                    )
                    self.store.dispatcher.sendAbsoluteCursor(normalized: nudgeNorm)
                }
            }

            let grabMs = clampedDurMs <= 110 ? 18 : 35
            try? await Task.sleep(nanoseconds: UInt64(grabMs) * 1_000_000)
            if Task.isCancelled {
                self.store.dispatcher.releaseMouse(1)
                return
            }

            let stepDelayMs = max(12, (clampedDurMs - hoverMs - grabMs) / clampedSteps)
            for i in 1...clampedSteps {
                let t = CGFloat(i) / CGFloat(clampedSteps)
                let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                let norm = self.normalizedVideoPoint(for: pt)
                let target = self.streamPixel(for: pt)
                let tx = Int(target.x.rounded())
                let ty = Int(target.y.rounded())
                let dx = tx - self.directAckedPixel.x
                let dy = ty - self.directAckedPixel.y
                if dx != 0 || dy != 0 {
                    self.directAckedPixel = (tx, ty)
                    self.directLatestTargetPixel = (tx, ty)
                    self.store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
                }
                self.store.dispatcher.sendAbsoluteCursor(normalized: norm)
                self.updateDirectTouchRing(at: pt, grabbing: true)
                try? await Task.sleep(nanoseconds: UInt64(stepDelayMs) * 1_000_000)
                if Task.isCancelled {
                    self.store.dispatcher.releaseMouse(1)
                    return
                }
            }

            // Drop settle frame before releasing LMB
            let endNorm = self.normalizedVideoPoint(for: end)
            self.store.dispatcher.sendAbsoluteCursor(normalized: endNorm)
            try? await Task.sleep(nanoseconds: UInt64(clampedDurMs <= 110 ? 20 : 38) * 1_000_000)
            self.store.dispatcher.releaseMouse(1)
        }
    }

    func simulateTwoFingerScroll(at point: CGPoint, notches: Int) {
        flushPendingDirectDragTransactions()
        let norm = normalizedVideoPoint(for: point)
        let streamPt = streamPixel(for: point)
        store.dispatcher.anchorAndTeleportCursor(to: streamPt, normalizedPoint: norm)
        let dir = notches >= 0 ? 1 : -1
        let count = min(12, abs(notches))
        for i in 0..<count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025 + Double(i) * 0.028) { [weak self] in
                self?.store.dispatcher.scrollWheel(notches: dir)
            }
        }
    }

    func simulateLockpickSniperDrag(totalDx: Int, steps: Int = 8) {
        let clampedSteps = max(1, min(20, steps))
        let perStep = totalDx / clampedSteps
        let rem = totalDx - perStep * clampedSteps
        for i in 0..<clampedSteps {
            let delta = perStep + (i == clampedSteps - 1 ? rem : 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.025) { [weak self] in
                guard let self, delta != 0 else { return }
                self.store.dispatcher.sendRawMouseDelta(dx: delta, dy: 0)
            }
        }
    }

    /// Simulates a real multi-frame ARK-Mobile thumb camera swipe (with micro-precision + inertia follow-through).
    func simulateArkCameraSwipe(dxPts: CGFloat, dyPts: CGFloat, steps: Int = 10, withInertia: Bool = true) {
        stopCameraInertia()
        let n = max(2, min(24, steps))
        let stepDx = dxPts / CGFloat(n)
        let stepDy = dyPts / CGFloat(n)
        for i in 0..<n {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.016) { [weak self] in
                guard let self else { return }
                self.applyArkTouchLook(dxPts: stepDx, dyPts: stepDy, dt: 0.016, now: ProcessInfo.processInfo.systemUptime)
                if i == n - 1 && withInertia {
                    self.startCameraInertiaIfEligible(now: ProcessInfo.processInfo.systemUptime)
                }
            }
        }
    }

    /// ARK Mobile-style direct sub-pixel camera rotation:
    /// - Linear, predictable 1:1 distance-to-angle turn (~1.06°/pt at default 1.65x -> effortless 1-swipe ~170° turn!)
    /// - Customizable horizon-stabilized vertical ratio (default 0.56x Y) so 360° spinning never pitches into ceiling/floor
    /// - Smooth micro-aim taper (<1.8pt/sample) + zero sub-pixel loss + single-packet per-frame flush (zero SCTP ping bloat!)
    private func applyArkTouchLook(dxPts: CGFloat, dyPts: CGFloat, dt: TimeInterval, now: TimeInterval, flush: Bool = true) {
        guard dxPts != 0 || dyPts != 0 else { return }
        let speedPts = hypot(dxPts, dyPts)
        let microEase: CGFloat = speedPts < 1.8 ? (0.68 + 0.32 * (speedPts / 1.8)) : 1.0
        let baseScale = CGFloat(store.settings.fpsSensitivity) * 3.75 * microEase
        let verticalRatio = CGFloat(min(max(store.settings.verticalLookRatio, 0.25), 1.0))
        let ySign: CGFloat = store.settings.invertY ? -1 : 1
        let scaledX = dxPts * baseScale
        let scaledY = dyPts * baseScale * verticalRatio * ySign

        lookResidualX += scaledX
        lookResidualY += scaledY
        if flush {
            flushArkLookResidual()
        }

        let safeDt = max(0.004, min(0.06, dt))
        let instVx = scaledX / CGFloat(safeDt)
        let instVy = scaledY / CGFloat(safeDt)
        if (now - lastLookMoveAt) > 0.07 {
            lookVelX = instVx
            lookVelY = instVy
        } else {
            lookVelX = lookVelX * 0.55 + instVx * 0.45
            lookVelY = lookVelY * 0.55 + instVy * 0.45
        }
        lastLookMoveAt = now
    }

    private func flushArkLookResidual() {
        let emitX = Int(lookResidualX.rounded(.towardZero))
        let emitY = Int(lookResidualY.rounded(.towardZero))
        lookResidualX -= CGFloat(emitX)
        lookResidualY -= CGFloat(emitY)

        if emitX != 0 || emitY != 0 {
            store.dispatcher.moveArkCamera(dx: emitX, dy: emitY)
        }
    }

    private func startCameraInertiaIfEligible(now: TimeInterval) {
        guard store.settings.arkCameraInertia,
              !store.isInventoryMouseMode,
              !store.showLockpickPanel,
              (now - lastLookMoveAt) < 0.065 else {
            lookVelX = 0
            lookVelY = 0
            return
        }
        // Only engage smooth ARK follow-through glide on intentional brisk swipes
        guard abs(lookVelX) > 360 else {
            lookVelX = 0
            lookVelY = 0
            return
        }
        // Scale peak glide velocity cleanly by user-configured ARK inertia strength (default 1.0x)
        let strength = CGFloat(min(max(store.settings.arkInertiaStrength, 0.2), 1.5))
        inertiaVelX = min(max(lookVelX * 0.52 * strength, -2400 * strength), 2400 * strength)
        inertiaVelY = min(max(lookVelY * 0.14 * strength, -420 * strength), 420 * strength)
        lookVelX = 0
        lookVelY = 0
        lastInertiaTimestamp = CACurrentMediaTime()
        if inertiaDisplayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(stepCameraInertia(_:)))
            link.add(to: .main, forMode: .common)
            inertiaDisplayLink = link
        }
    }

    private func stopCameraInertia() {
        inertiaDisplayLink?.invalidate()
        inertiaDisplayLink = nil
        inertiaVelX = 0
        inertiaVelY = 0
        lookVelX = 0
        lookVelY = 0
    }

    @objc private func stepCameraInertia(_ link: CADisplayLink) {
        guard !store.isInventoryMouseMode, !store.showLockpickPanel else {
            stopCameraInertia()
            return
        }
        let now = link.timestamp
        let dt = min(max(now - lastInertiaTimestamp, 1.0 / 120.0), 0.033)
        lastInertiaTimestamp = now

        let strength = min(max(store.settings.arkInertiaStrength, 0.2), 1.5)
        let decayBaseX = 0.00025 + 0.00060 * strength
        let decayX = CGFloat(pow(decayBaseX, dt))
        let decayY = CGFloat(pow(0.00015, dt))
        inertiaVelX *= decayX
        inertiaVelY *= decayY

        if hypot(inertiaVelX, inertiaVelY) < 42 {
            stopCameraInertia()
            return
        }

        lookResidualX += inertiaVelX * CGFloat(dt)
        lookResidualY += inertiaVelY * CGFloat(dt)
        flushArkLookResidual()
    }

    /// Deterministic end-to-end simulation of a 1:1 direct finger touch drag-and-drop across the screen,
    /// emitting both reliable relative anchoring and RI opcode 5 (`0x0800`) absolute cursor coordinates.
    func simulateDirectFingerDrag(from start: CGPoint, through waypoints: [CGPoint] = [], to end: CGPoint) {
        flushPendingDirectDragTransactions()
        let startNorm = normalizedVideoPoint(for: start)
        let startStream = streamPixel(for: start)
        let sx = Int(startStream.x.rounded())
        let sy = Int(startStream.y.rounded())
        store.dispatcher.anchorAndTeleportCursor(to: startStream, normalizedPoint: startNorm)
        directAckedPixel = (sx, sy)
        directLatestTargetPixel = (sx, sy)
        store.dispatcher.pressMouse(1)

        let allPoints = waypoints + [end]
        if let firstPt = allPoints.first {
            let firstTarget = streamPixel(for: firstPt)
            let ftx = Int(firstTarget.x.rounded())
            let fty = Int(firstTarget.y.rounded())
            let rawDx = ftx - sx
            let rawDy = fty - sy
            let dist = hypot(Double(rawDx), Double(rawDy))
            if dist > 10.0 {
                // Emit UE4 Slate 8px drag-detection nudge inside the 1x1 item slot before sweeping across screen
                let nx = Int((Double(rawDx) / dist * 8.0).rounded())
                let ny = Int((Double(rawDy) / dist * 8.0).rounded())
                if nx != 0 || ny != 0 {
                    directAckedPixel.x += nx
                    directAckedPixel.y += ny
                    store.dispatcher.sendRawMouseDelta(dx: nx, dy: ny)
                    let nudgeNorm = CGPoint(
                        x: min(max(startNorm.x + CGFloat(nx) / 1920.0, 0), 1),
                        y: min(max(startNorm.y + CGFloat(ny) / 1080.0, 0), 1)
                    )
                    store.dispatcher.sendAbsoluteCursor(normalized: nudgeNorm)
                }
            }
        }

        for pt in allPoints {
            let norm = normalizedVideoPoint(for: pt)
            let target = streamPixel(for: pt)
            let tx = Int(target.x.rounded())
            let ty = Int(target.y.rounded())
            let dx = tx - directAckedPixel.x
            let dy = ty - directAckedPixel.y
            if dx != 0 || dy != 0 {
                directAckedPixel = (tx, ty)
                directLatestTargetPixel = (tx, ty)
                store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
            }
            store.dispatcher.sendAbsoluteCursor(normalized: norm)
        }
        store.dispatcher.releaseMouse(1)
    }

    /// Deterministic simulation of direct finger single-tap and rapid double-tap (zero corner bounce on 2nd tap).
    func simulateDirectFingerTap(at point: CGPoint, now: TimeInterval) {
        flushPendingDirectDragTransactions()
        let isRepeat = (now - lastDirectTapTime) < 0.38
            && hypot(point.x - lastDirectTapScreenPoint.x, point.y - lastDirectTapScreenPoint.y) < 28
        if !isRepeat {
            let norm = normalizedVideoPoint(for: point)
            let px = streamPixel(for: point)
            store.dispatcher.anchorAndTeleportCursor(to: px, normalizedPoint: norm)
            directAckedPixel = (Int(px.x.rounded()), Int(px.y.rounded()))
            directLatestTargetPixel = directAckedPixel
            lastDirectTapTime = now
            lastDirectTapScreenPoint = point
            store.dispatcher.tapMouse(1)
        } else {
            lastDirectTapTime = 0
            store.dispatcher.doubleTapMouse(1)
        }
    }

    private var safeLayoutRect: CGRect {
        let effective: UIEdgeInsets
        if let override = testOverrideSafeAreaInsets {
            effective = override
        } else {
            let winInsets = ScumHardwareSafeArea.windowInsets(for: self)
            effective = UIEdgeInsets(
                top: max(hostSafeAreaInsets.top, safeAreaInsets.top, winInsets.top),
                left: max(hostSafeAreaInsets.left, safeAreaInsets.left, winInsets.left),
                bottom: max(hostSafeAreaInsets.bottom, safeAreaInsets.bottom, winInsets.bottom),
                right: max(hostSafeAreaInsets.right, safeAreaInsets.right, winInsets.right)
            )
        }
        let insets = UIEdgeInsets(
            top: max(effective.top, 4),
            left: max(effective.left, 8),
            bottom: max(effective.bottom, 6),
            right: max(effective.right, 8)
        )
        let insetRect = bounds.inset(by: insets)
        return (insetRect.width > 40 && insetRect.height > 40) ? insetRect : bounds
    }

    init(store: ScumArkHudStore) {
        self.store = store
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        setupJoystickVisuals()
        setupButtons()
        rebuildHotbar(fullTen: store.settings.fullTenSlotHotbar)

        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cancelAllActiveTouches()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        inertiaDisplayLink?.invalidate()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    func teardown() {
        // Called from UIViewRepresentable.dismantleUIView during SwiftUI GraphHost.invalidate().
        // Release hardware/NVST keys immediately and defer @Published resets to the next main tick
        // so SwiftUI never hits a simultaneous GraphHost exclusivity crash.
        cancelAllActiveTouches(deferPublishedReset: true)
    }

    private func setupJoystickVisuals() {
        stickBaseRing.isUserInteractionEnabled = false
        stickBaseRing.backgroundColor = UIColor.black.withAlphaComponent(0.14)
        stickBaseRing.layer.borderWidth = 1.1
        stickBaseRing.layer.borderColor = UIColor.white.withAlphaComponent(0.26).cgColor
        addSubview(stickBaseRing)

        stickKnob.isUserInteractionEnabled = false
        stickKnob.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        stickKnob.layer.borderWidth = 1.2
        stickKnob.layer.borderColor = UIColor.white.withAlphaComponent(0.70).cgColor
        addSubview(stickKnob)

        stickLockPill.isUserInteractionEnabled = false
        stickLockPill.text = "KHÓA CHẠY"
        stickLockPill.textAlignment = .center
        stickLockPill.font = .systemFont(ofSize: 9.5, weight: .bold)
        stickLockPill.textColor = .white
        stickLockPill.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.32)
        stickLockPill.layer.cornerRadius = 11
        stickLockPill.layer.masksToBounds = true
        stickLockPill.layer.borderWidth = 1.0
        stickLockPill.layer.borderColor = UIColor.systemGreen.withAlphaComponent(0.8).cgColor
        stickLockPill.isHidden = true
        addSubview(stickLockPill)

        directTouchRing.isUserInteractionEnabled = false
        directTouchRing.frame = CGRect(x: 0, y: 0, width: 34, height: 34)
        directTouchRing.layer.cornerRadius = 17
        directTouchRing.layer.borderWidth = 1.5
        directTouchRing.layer.borderColor = UIColor.cyan.withAlphaComponent(0.75).cgColor
        directTouchRing.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        directTouchRing.isHidden = true
        addSubview(directTouchRing)
    }

    private func setupButtons() {
        for id in ScumHudButtonID.allCases {
            let node = ScumArkButtonNode(id: id)
            addSubview(node)
            buttonNodes[id] = node
        }
        for id in ScumDrivingButtonID.allCases {
            let node = ScumDrivingButtonNode(id: id)
            node.isHidden = true
            addSubview(node)
            drivingNodes[id] = node
        }
    }

    private func rebuildHotbar(fullTen: Bool) {
        lastRenderedHotbarFull = fullTen
        for (_, view, _) in hotbarButtons { view.removeFromSuperview() }
        hotbarButtons.removeAll()

        let keys = fullTen ? ScumPCKey.hotbarTen : ScumPCKey.hotbarFive
        for (idx, key) in keys.enumerated() {
            let slot = UIView()
            slot.isUserInteractionEnabled = false
            slot.backgroundColor = UIColor.black.withAlphaComponent(0.28)
            slot.layer.cornerRadius = 7
            slot.layer.borderWidth = 1.0
            slot.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor

            let lbl = UILabel()
            lbl.text = idx == 9 ? "0" : "\(idx + 1)"
            lbl.textAlignment = .center
            lbl.textColor = UIColor.white.withAlphaComponent(0.88)
            lbl.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            slot.addSubview(lbl)

            addSubview(slot)
            hotbarButtons.append((key, slot, lbl))
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let hw = ScumHardwareSafeArea.windowInsets(for: self)
        store.reportHardwareSafeInsets(hw)
        syncFromStore()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        let hw = ScumHardwareSafeArea.windowInsets(for: self)
        store.reportHardwareSafeInsets(hw)
        if hw != lastSafeInsets {
            lastSafeInsets = hw
            if !roles.isEmpty { cancelAllActiveTouches(deferPublishedReset: true) }
            syncFromStore()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        store.reportHardwareSafeInsets(ScumHardwareSafeArea.windowInsets(for: self))
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            if !roles.isEmpty { cancelAllActiveTouches(deferPublishedReset: true) }
        }
        syncFromStore()
    }

    func syncFromStore() {
        store.refreshGyroState()
        if lastRenderedHotbarFull != store.settings.fullTenSlotHotbar {
            rebuildHotbar(fullTen: store.settings.fullTenSlotHotbar)
        }

        let inInventory = store.isInventoryMouseMode
        let driving = store.isDrivingMode && !inInventory && !store.isEditingLayout
        let directLoot = store.settings.directFingerLoot
        let lockpickOpen = store.showLockpickPanel
        if inInventory != lastRenderedInventoryMode
            || driving != lastRenderedDrivingMode
            || directLoot != lastRenderedDirectFingerMode
            || lockpickOpen != lastRenderedLockpickPanel {
            lastRenderedInventoryMode = inInventory
            lastRenderedDrivingMode = driving
            lastRenderedDirectFingerMode = directLoot
            lastRenderedLockpickPanel = lockpickOpen
            // Atomically drop in-flight canvas touches & hold timers so lifting a finger after a mode switch
            // can never leak held combat/joystick keys, YET preserve the Tab/M/Shift+Q tap that initiated the switch!
            if !roles.isEmpty || !trackpadTouches.isEmpty || stickActive || tabRadialHeld || directDragActive
                || directPendingDropRelease || crouchProneWorkItem != nil || reloadCheckWorkItem != nil
                || directPendingTapWorkItem != nil || timedDragTask != nil
                || !activePressedButtons.isEmpty || !activePressedDrivingButtons.isEmpty {
                cancelCanvasTouchesForModeTransition()
            }
        }
        let editing = store.isEditingLayout
        let opacity = CGFloat(store.settings.hudOpacity)
        let scale = CGFloat(store.settings.buttonScale)
        let safeRect = safeLayoutRect

        // Keep controls inside the safe area in either landscape orientation.
        let minimalClean = store.settings.cleanMinimalHud && !store.settings.showSecondaryLeftButtons
        let essentialRightPads: Set<ScumHudButtonID> = [.fireRight, .interact, .ads, .jump, .crouch, .reload]

        for (id, node) in buttonNodes {
            let hiddenBySecondary = !store.settings.showSecondaryLeftButtons && (id == .slowWalk || id == .freeLook || id == .holsterCancel)
            let hiddenByMinimal = minimalClean && !id.isBottomShortcut && !essentialRightPads.contains(id)
            node.isHidden = inInventory || driving || hiddenBySecondary || hiddenByMinimal || (id.isBottomShortcut && lockpickOpen && !editing)
            node.alpha = editing ? 0.95 : (id.isBottomShortcut ? max(opacity, 0.75) : opacity)
            node.isEditingMode = editing

            let pos = store.settings.customPositions[id.rawValue]
                ?? (minimalClean ? id.arkCleanEdgePosition : id.defaultPosition)
            let scaledDiameter = id.baseDiameter * scale
            let diameter = id.isBottomShortcut ? min(max(scaledDiameter, 38), id.baseDiameter) : scaledDiameter
            let radius = diameter / 2
            let rawCx = safeRect.minX + safeRect.width * CGFloat(pos.x)
            let rawCy = safeRect.minY + safeRect.height * CGFloat(pos.y)
            // Keep full circular button strictly inside safeRect so Dynamic Island / Notch never clips it
            let cx = min(max(rawCx, safeRect.minX + radius + 2), safeRect.maxX - radius - 2)
            let cy = min(max(rawCy, safeRect.minY + radius + 2), safeRect.maxY - radius - 2)
            node.frame = CGRect(x: cx - radius, y: cy - radius, width: diameter, height: diameter)

            switch id {
            case .autoRun: node.isToggledActive = store.autoRunActive
            case .ads: node.isToggledActive = store.adsToggledOn
            case .leanLeft: node.isToggledActive = store.leanState == .left
            case .leanRight: node.isToggledActive = store.leanState == .right
            case .slowWalk: node.isToggledActive = store.slowWalkActive
            default: node.isToggledActive = false
            }
        }

        // Position dedicated SCUM Vehicle Driving Controls when Driving Mode is active
        for (id, node) in drivingNodes {
            node.isHidden = !driving
            node.alpha = min(0.88, opacity + 0.14)
            let pos = id.position
            let diameter = id.baseDiameter * scale
            let radius = diameter / 2
            let rawCx = safeRect.minX + safeRect.width * CGFloat(pos.x)
            let rawCy = safeRect.minY + safeRect.height * CGFloat(pos.y)
            let cx = min(max(rawCx, safeRect.minX + radius + 2), safeRect.maxX - radius - 2)
            let cy = min(max(rawCy, safeRect.minY + radius + 2), safeRect.maxY - radius - 2)
            node.frame = CGRect(x: cx - radius, y: cy - radius, width: diameter, height: diameter)
        }

        // Hide duplicate overlay hotbar boxes in Clean Touch Mode (player taps SCUM's real bottom weapon bar directly!)
        let slotCount = hotbarButtons.count
        let slotSize: CGFloat = (slotCount > 5 ? 30 : 34) * min(scale, 1.12)
        let spacing: CGFloat = slotCount > 5 ? 4 : 6
        let totalW = CGFloat(slotCount) * slotSize + CGFloat(max(0, slotCount - 1)) * spacing
        let startX = safeRect.midX - totalW / 2
        let bottomY = safeRect.maxY - slotSize - 4
        for (index, (_, slotView, label)) in hotbarButtons.enumerated() {
            slotView.isHidden = inInventory || driving || editing || minimalClean
            slotView.alpha = opacity
            slotView.frame = CGRect(
                x: startX + CGFloat(index) * (slotSize + spacing),
                y: bottomY,
                width: slotSize,
                height: slotSize
            )
            label.frame = slotView.bounds
        }

        // Hide idle Left Movement Stick ring in Clean Touch Mode (appears smoothly under thumb when touched!)
        let ringSize: CGFloat = 114 * scale
        let knobSize: CGFloat = 46 * scale
        if !stickActive {
            stickOrigin = CGPoint(x: safeRect.minX + safeRect.width * 0.195, y: safeRect.minY + safeRect.height * 0.72)
            stickBaseRing.frame = CGRect(x: stickOrigin.x - ringSize / 2, y: stickOrigin.y - ringSize / 2, width: ringSize, height: ringSize)
            stickBaseRing.layer.cornerRadius = ringSize / 2
            stickKnob.frame = CGRect(x: stickOrigin.x - knobSize / 2, y: stickOrigin.y - knobSize / 2, width: knobSize, height: knobSize)
            stickKnob.layer.cornerRadius = knobSize / 2
            stickBaseRing.isHidden = inInventory || driving || editing
            stickKnob.isHidden = inInventory || driving || editing
            if minimalClean && store.settings.floatingLeftStick {
                stickBaseRing.alpha = 0
                stickKnob.alpha = 0
            } else {
                stickBaseRing.alpha = store.settings.floatingLeftStick ? opacity * 0.42 : opacity * 0.85
                stickKnob.alpha = store.settings.floatingLeftStick ? opacity * 0.45 : opacity * 0.90
            }
            stickLockPill.isHidden = true
        } else {
            stickBaseRing.isHidden = inInventory || driving
            stickKnob.isHidden = inInventory || driving
            stickBaseRing.alpha = min(0.85, opacity + 0.15)
            stickKnob.alpha = 0.90
        }
    }

    // MARK: - Multi-Touch Hit Testing & Routing

    private func hitButton(at point: CGPoint) -> ScumHudButtonID? {
        // Check in reverse order so top-most visually drawn button wins; small generous hit padding
        for id in ScumHudButtonID.allCases.reversed() {
            guard let node = buttonNodes[id], !node.isHidden else { continue }
            let padding = id.isBottomShortcut ? max(0, (44 - node.frame.width) / 2) : 5
            if node.frame.insetBy(dx: -padding, dy: -padding).contains(point) {
                return id
            }
        }
        return nil
    }

    private func hitDrivingButton(at point: CGPoint) -> ScumDrivingButtonID? {
        for id in ScumDrivingButtonID.allCases.reversed() {
            guard let node = drivingNodes[id], !node.isHidden else { continue }
            if node.frame.insetBy(dx: -6, dy: -6).contains(point) {
                return id
            }
        }
        return nil
    }

    private func hitHotbar(at point: CGPoint) -> (ScumPCKey, UIView)? {
        for (key, view, _) in hotbarButtons {
            guard !view.isHidden else { continue }
            if view.frame.insetBy(dx: -3, dy: -3).contains(point) {
                return (key, view)
            }
        }
        return nil
    }

    /// Direct Hand-Touch Hit-Testing on SCUM's Native Bottom UI (`[HANDS][1..0]` Weapon Bar & `❤️` Vitals Circles)
    func hitScumNativeBottomHudZone(at point: CGPoint) -> (() -> Void)? {
        let norm = normalizedVideoPoint(for: point)
        // 1. Bottom-Left SCUM Vitals Circles (❤️ HP / 🏃 STA / 🍖 / 💧) -> Open Medical (Shift+Q)
        // Tightened to exact vitals corner so low left-thumb joystick placement never accidentally opens Health!
        if norm.y >= 0.90 && norm.x >= 0.005 && norm.x <= 0.155 {
            return { [weak self] in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.store.triggerHealthOverlay()
            }
        }
        // 2. Bottom-Center SCUM Quick-Access Weapon Bar ([HANDS] [1] [2] [3] [4] [5] [6] [7] [8] [9] [0])
        if norm.y >= 0.885 && norm.x >= 0.180 && norm.x <= 0.778 {
            if norm.x < 0.238 {
                return { [weak self] in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    self?.store.dispatcher.tapKey(.h)
                    self?.store.showToast("Cất / Rút đồ trên tay (H)")
                }
            }
            let slotIndex = min(9, max(0, Int(((norm.x - 0.238) / 0.054).rounded(.down))))
            let keys = ScumPCKey.hotbarTen
            let key = keys[slotIndex]
            let label = slotIndex == 9 ? "0" : "\(slotIndex + 1)"
            return { [weak self] in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.store.dispatcher.tapKey(key)
                self?.store.showToast("Ô vũ khí [\(label)]")
            }
        }
        return nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = ProcessInfo.processInfo.systemUptime
        // Immediately arrest any active ARK camera glide the microsecond a finger touches glass!
        stopCameraInertia()

        // Ignore background game-canvas touches while a full-screen HUD modal sheet is open
        if store.showLootRadarSheet || store.showChatSheet || store.showSettingsSheet {
            return
        }

        // Mode 1: Layout Edit Mode — drag any button to reposition
        if store.isEditingLayout {
            for touch in touches {
                let pt = touch.location(in: self)
                if let id = hitButton(at: pt) {
                    roles[ObjectIdentifier(touch)] = .editDrag(id: id)
                }
            }
            return
        }

        // Mode 1B: Active Lockpicking Panel — Palm-rejection during AI scan, or 0.22x Sniper Dial in Semi-Auto
        if store.showLockpickPanel {
            if store.autoLockpickRunning && store.settings.autoLockpickMode == .aiGoldSolver {
                // Protect the AI's sub-degree bobby-pin angle from stray palm/thumb screen touches
                return
            }
            for touch in touches {
                let pt = touch.location(in: self)
                roles[ObjectIdentifier(touch)] = .lockpickSniper(lastPoint: pt)
            }
            return
        }

        // Mode 2A: Inventory / Health / Map — Direct 1:1 Finger Touch Drag-and-Drop Mode
        if store.isInventoryMouseMode && store.settings.directFingerLoot {
            handleDirectFingerTouchesBegan(touches, now: now)
            return
        }

        // Mode 2B: Inventory / Health / Map — Precision Relative Trackpad Mode
        if store.isInventoryMouseMode {
            for touch in touches {
                let pt = touch.location(in: self)
                let tid = ObjectIdentifier(touch)
                trackpadTouches.append(touch)
                roles[tid] = .trackpad(lastPoint: pt, startPoint: pt, startTime: now, moved: false)

                // MacBook-style 1-finger double-tap-and-hold drag:
                // Quickly tap once, then hold & slide on 2nd tap to drag items effortlessly with 1 thumb!
                if trackpadTouches.count == 1,
                   oneFingerDragTouchId == nil,
                   (now - lastTrackpadTapTime) < 0.28,
                   hypot(pt.x - lastTrackpadTapPoint.x, pt.y - lastTrackpadTapPoint.y) < 30 {
                    oneFingerDragTouchId = tid
                    lastTrackpadTapTime = 0
                    store.dispatcher.pressMouse(1)
                }
            }
            if trackpadTouches.count >= 2 {
                if oneFingerDragTouchId != nil {
                    oneFingerDragTouchId = nil
                    store.dispatcher.releaseMouse(1)
                }
                let p0 = trackpadTouches[0].location(in: self)
                let p1 = trackpadTouches[1].location(in: self)
                lastTwoFingerMidY = (p0.y + p1.y) / 2
                twoFingerMoved = false
                twoFingerStartTime = now
                twoFingerScrollRemainder = 0
            }
            return
        }

        // Mode 3A: SCUM Vehicle Driving Mode (Dedicated Pedals + Steering + 360° Camera Look)
        if store.isDrivingMode {
            for touch in touches {
                let pt = touch.location(in: self)
                let tid = ObjectIdentifier(touch)
                if let drvID = hitDrivingButton(at: pt) {
                    roles[tid] = .drivingButton(id: drvID)
                    handleDrivingButtonDown(drvID)
                } else {
                    roles[tid] = .look(lastPoint: pt, startPoint: pt, startTime: now, moved: false)
                }
            }
            return
        }

        // Mode 3B: FPS Combat / Survival Mode (ARK Mobile Multi-Touch)
        for touch in touches {
            let pt = touch.location(in: self)
            let tid = ObjectIdentifier(touch)

            // 1. Check dedicated action buttons first
            if let buttonID = hitButton(at: pt) {
                roles[tid] = .button(id: buttonID, lastPoint: pt)
                handleButtonDown(buttonID)
                continue
            }

            // 2. Check bottom ARK-style hotbar slots (or direct hand tap on SCUM's native bottom weapon/vitals bar!)
            if let (key, slotView) = hitHotbar(at: pt) {
                roles[tid] = .hotbarSlot(key: key)
                slotView.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.5)
                store.dispatcher.tapKey(key)
                continue
            }
            if store.settings.cleanMinimalHud, let nativeHudAction = hitScumNativeBottomHudZone(at: pt) {
                nativeHudAction()
                continue
            }

            // 3. Open Left Zone (default 38%, customizable 25%-50%) = ARK Mobile Floating Movement Joystick
            let leftZoneRatio = CGFloat(min(max(store.settings.leftStickZoneWidth, 0.25), 0.50))
            if pt.x < bounds.width * leftZoneRatio && !stickActive {
                let safeRect = safeLayoutRect
                let origin = store.settings.floatingLeftStick
                    ? pt
                    : CGPoint(x: safeRect.minX + safeRect.width * 0.195, y: safeRect.minY + safeRect.height * 0.72)
                stickActive = true
                stickOrigin = origin
                stickInLockZone = false
                if store.autoRunActive {
                    store.setAutoRun(false)
                }
                roles[tid] = .joystick(origin: origin)
                updateJoystickVisual(to: pt)
                continue
            }

            // 4. Open Right Half (or second finger anywhere open) = 360° Smooth FPS Look
            roles[tid] = .look(lastPoint: pt, startPoint: pt, startTime: now, moved: false)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if store.showLockpickPanel {
            if store.autoLockpickRunning && store.settings.autoLockpickMode == .aiGoldSolver { return }
            for touch in touches {
                let tid = ObjectIdentifier(touch)
                guard case .lockpickSniper(let lastPt) = roles[tid] else { continue }
                let pt = touch.location(in: self)
                // 0.22x ultra-slow Sniper Gear so 1° Gold sweet spot feels wide & effortless under thumb
                let dx = Int(((pt.x - lastPt.x) * 0.35).rounded())
                let dy = Int(((pt.y - lastPt.y) * 0.25).rounded())
                if dx != 0 || dy != 0 {
                    store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
                    roles[tid] = .lockpickSniper(lastPoint: pt)
                }
            }
            return
        }

        if store.isInventoryMouseMode {
            if store.settings.directFingerLoot {
                handleDirectFingerTouchesMoved(touches)
            } else {
                handleInventoryTrackpadMove(touches)
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime

        for touch in touches {
            let tid = ObjectIdentifier(touch)
            guard let role = roles[tid] else { continue }
            let pt = touch.preciseLocation(in: self)

            switch role {
            case .editDrag(let id):
                let safeRect = safeLayoutRect
                let nx = Double((pt.x - safeRect.minX) / max(safeRect.width, 1))
                let ny = Double((pt.y - safeRect.minY) / max(safeRect.height, 1))
                store.updateButtonPosition(id, normalized: ScumNormalizedPoint(x: nx, y: ny))

            case .joystick:
                updateJoystickVisual(to: touch.location(in: self))

            case .look(var lastPt, let startPt, let startTime, let wasMoved):
                let samples = event?.coalescedTouches(for: touch) ?? [touch]
                var sampleDt = max(0.004, min(0.033, (now - lastLookMoveAt))) / Double(max(1, samples.count))
                if lastLookMoveAt == 0 || (now - lastLookMoveAt) > 0.08 {
                    sampleDt = 1.0 / 120.0
                }
                for sample in samples {
                    let spt = sample.preciseLocation(in: self)
                    applyArkTouchLook(dxPts: spt.x - lastPt.x, dyPts: spt.y - lastPt.y, dt: sampleDt, now: now, flush: false)
                    lastPt = spt
                }
                flushArkLookResidual()
                let swipeDist = hypot(pt.x - startPt.x, pt.y - startPt.y)
                if swipeDist > 25 && store.postInteractLootPromptVisible {
                    store.inventoryWatcher.disarm()
                    store.postInteractLootPromptVisible = false
                }
                let moved = wasMoved || swipeDist > 9
                roles[tid] = .look(lastPoint: lastPt, startPoint: startPt, startTime: startTime, moved: moved)

            case .button(let id, var lastPt):
                if id.allowsDragAim || id == .interact {
                    let samples = event?.coalescedTouches(for: touch) ?? [touch]
                    let sampleDt = 1.0 / 120.0
                    for sample in samples {
                        let spt = sample.preciseLocation(in: self)
                        applyArkTouchLook(dxPts: spt.x - lastPt.x, dyPts: spt.y - lastPt.y, dt: sampleDt, now: now, flush: false)
                        lastPt = spt
                    }
                    flushArkLookResidual()
                    roles[tid] = .button(id: id, lastPoint: lastPt)
                }

            case .drivingButton, .lockpickSniper, .trackpad, .directTouch, .hotbarSlot:
                break
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        let now = ProcessInfo.processInfo.systemUptime

        if store.showLockpickPanel {
            for touch in touches {
                roles.removeValue(forKey: ObjectIdentifier(touch))
            }
            return
        }

        if store.isInventoryMouseMode {
            if store.settings.directFingerLoot {
                handleDirectFingerTouchesEnd(touches, cancelled: cancelled, now: now)
            } else {
                handleInventoryTrackpadEnd(touches, cancelled: cancelled, now: now)
            }
            return
        }

        for touch in touches {
            let tid = ObjectIdentifier(touch)
            guard let role = roles.removeValue(forKey: tid) else { continue }

            switch role {
            case .joystick:
                let shouldLockAutoRun = !cancelled && stickInLockZone
                stickActive = false
                stickInLockZone = false
                stickSprintLatched = false
                currentJoystickPaceGear = 0
                stickLockPill.isHidden = true
                store.updateMovementTelemetry(forward: 0, strafe: 0, paceGear: 0)
                store.dispatcher.setJoystickKeys([])
                if shouldLockAutoRun {
                    store.setAutoRun(true)
                }
                syncFromStore()

            case .button(let id, _):
                let releasedOutsideShortcut = id.isBottomShortcut && hitButton(at: touch.location(in: self)) != id
                handleButtonUp(id, cancelled: cancelled || releasedOutsideShortcut)

            case .drivingButton(let drvID):
                handleDrivingButtonUp(drvID)

            case .look(_, _, let startTime, let moved):
                if !cancelled && moved {
                    startCameraInertiaIfEligible(now: now)
                } else if !cancelled && !moved && !store.isDrivingMode && store.settings.rightTapAttack && (now - startTime) < 0.22 {
                    store.dispatcher.tapMouse(1)
                }

            case .hotbarSlot(let key):
                if let match = hotbarButtons.first(where: { $0.0 == key }) {
                    match.1.backgroundColor = UIColor.black.withAlphaComponent(0.28)
                }

            case .editDrag, .lockpickSniper, .trackpad, .directTouch:
                break
            }
        }
    }

    private func releaseDirectHoldInspectIfNeeded() {
        directHoldInspectWorkItem?.cancel()
        directHoldInspectWorkItem = nil
        if directHoldInspectActive {
            directHoldInspectActive = false
            store.dispatcher.releaseKey(.ctrl)
        }
    }

    private func flushPendingDirectDragTransactions() {
        releaseDirectHoldInspectIfNeeded()
        directDragCatchupWorkItem?.cancel()
        directDragCatchupWorkItem = nil
        directDropReleaseWorkItem?.cancel()
        directDropReleaseWorkItem = nil
        directDropNestedReleaseWorkItem?.cancel()
        directDropNestedReleaseWorkItem = nil
        directRightClickTapWorkItem?.cancel()
        directRightClickTapWorkItem = nil
        if let pendingTap = directPendingTapWorkItem {
            pendingTap.cancel()
            directPendingTapWorkItem = nil
            let action = directPendingTapAction
            directPendingTapAction = nil
            // Flush the prior tap immediately at its ALREADY-anchored cursor position BEFORE the new touch teleports away!
            action?()
        }
        if directDragPriming {
            directDragPriming = false
            let remX = directLatestTargetPixel.x - directAckedPixel.x
            let remY = directLatestTargetPixel.y - directAckedPixel.y
            if remX != 0 || remY != 0 {
                directAckedPixel = directLatestTargetPixel
                store.dispatcher.sendRawMouseDelta(dx: remX, dy: remY)
            }
        }
        if directPendingDropRelease {
            directPendingDropRelease = false
            store.dispatcher.releaseMouse(1)
        }
    }

    private func schedulePendingDirectTap(delay: TimeInterval, action: @escaping () -> Void) {
        directPendingTapWorkItem?.cancel()
        directPendingTapAction = action
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.directPendingTapWorkItem = nil
            let fn = self.directPendingTapAction
            self.directPendingTapAction = nil
            fn?()
        }
        directPendingTapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Drops active canvas touches, hold timers, joystick WASD, held combat/driving buttons, and drag state
    /// during an in-session mode transition (FPS <-> Inventory/Map/Lockpick) WITHOUT cutting short a freshly
    /// dispatched `Tab` / `M` / `Shift+Q` tap that triggered the mode change.
    private func cancelCanvasTouchesForModeTransition() {
        stopCameraInertia()
        lookResidualX = 0
        lookResidualY = 0
        timedDragTask?.cancel()
        timedDragTask = nil
        tabRadialWorkItem?.cancel()
        tabRadialWorkItem = nil
        if tabRadialHeld {
            tabRadialHeld = false
            store.dispatcher.releaseKey(.tab)
        }
        crouchProneWorkItem?.cancel()
        crouchProneWorkItem = nil
        crouchProneTriggered = false
        reloadCheckWorkItem?.cancel()
        reloadCheckWorkItem = nil
        reloadCheckTriggered = false
        releaseDirectHoldInspectIfNeeded()
        directHoldRightClickWorkItem?.cancel()
        directHoldRightClickWorkItem = nil
        directRightClickTapWorkItem?.cancel()
        directRightClickTapWorkItem = nil
        directPendingTapWorkItem?.cancel()
        directPendingTapWorkItem = nil
        directPendingTapAction = nil
        directDragCatchupWorkItem?.cancel()
        directDragCatchupWorkItem = nil
        directDropReleaseWorkItem?.cancel()
        directDropReleaseWorkItem = nil
        directDropNestedReleaseWorkItem?.cancel()
        directDropNestedReleaseWorkItem = nil
        directDragPriming = false
        if directPendingDropRelease || directDragActive || oneFingerDragTouchId != nil {
            directPendingDropRelease = false
            directDragActive = false
            directDragTouchId = nil
            oneFingerDragTouchId = nil
            store.dispatcher.releaseMouse(1)
        }
        directRightClickTriggered = false
        directRightClickMenuSlid = false
        directTouchRing.isHidden = true
        lastDirectTapTime = 0
        lastTrackpadTapTime = 0

        let priorButtons = activePressedButtons
        let priorDriving = activePressedDrivingButtons
        roles.removeAll()
        activePressedButtons.removeAll()
        activePressedDrivingButtons.removeAll()
        trackpadTouches.removeAll()
        lastTwoFingerMidY = nil
        twoFingerMoved = false
        twoFingerScrollRemainder = 0
        if stickActive {
            stickActive = false
            stickInLockZone = false
            stickSprintLatched = false
            currentJoystickPaceGear = 0
            stickLockPill.isHidden = true
            store.dispatcher.setJoystickKeys([])
        }
        for id in priorButtons {
            switch id {
            case .fireLeft, .fireRight: store.setCombatFireHeld(false)
            case .ads:
                store.isHoldingADSButton = false
                if !store.settings.adsToggleMode { store.dispatcher.releaseMouse(3) }
                store.syncHackEngineState()
            case .interact: store.setInteractButtonHeld(false)
            case .reload: store.dispatcher.releaseKey(.r)
            case .jump: store.dispatcher.releaseKey(.space)
            case .leanLeft: if !store.settings.leanToggleMode { store.dispatcher.releaseKey(.q) }
            case .leanRight: if !store.settings.leanToggleMode { store.dispatcher.releaseKey(.e) }
            case .freeLook: store.dispatcher.releaseKey(.alt)
            default: break
            }
        }
        for drv in priorDriving {
            handleDrivingButtonUp(drv)
        }
        for (_, node) in buttonNodes {
            node.isHighlightedState = false
        }
        for (_, node) in drivingNodes {
            node.isHighlightedState = false
        }
    }

    private func cancelAllActiveTouches(deferPublishedReset: Bool = false) {
        stopCameraInertia()
        lookResidualX = 0
        lookResidualY = 0
        timedDragTask?.cancel()
        timedDragTask = nil
        tabRadialWorkItem?.cancel()
        tabRadialWorkItem = nil
        tabRadialHeld = false
        crouchProneWorkItem?.cancel()
        crouchProneWorkItem = nil
        crouchProneTriggered = false
        reloadCheckWorkItem?.cancel()
        reloadCheckWorkItem = nil
        reloadCheckTriggered = false
        releaseDirectHoldInspectIfNeeded()
        directHoldRightClickWorkItem?.cancel()
        directHoldRightClickWorkItem = nil
        directRightClickTapWorkItem?.cancel()
        directRightClickTapWorkItem = nil
        directPendingTapWorkItem?.cancel()
        directPendingTapWorkItem = nil
        directPendingTapAction = nil
        directDragCatchupWorkItem?.cancel()
        directDragCatchupWorkItem = nil
        directDropReleaseWorkItem?.cancel()
        directDropReleaseWorkItem = nil
        directDropNestedReleaseWorkItem?.cancel()
        directDropNestedReleaseWorkItem = nil
        directDragPriming = false
        directPendingDropRelease = false
        directDragTouchId = nil
        directDragActive = false
        directRightClickTriggered = false
        directRightClickMenuSlid = false
        directTouchRing.isHidden = true
        lastDirectTapTime = 0
        oneFingerDragTouchId = nil
        lastTrackpadTapTime = 0
        roles.removeAll()
        activePressedButtons.removeAll()
        activePressedDrivingButtons.removeAll()
        trackpadTouches.removeAll()
        lastTwoFingerMidY = nil
        twoFingerMoved = false
        twoFingerScrollRemainder = 0
        stickActive = false
        stickInLockZone = false
        stickSprintLatched = false
        currentJoystickPaceGear = 0
        stickLockPill.isHidden = true
        for (_, node) in buttonNodes {
            node.isHighlightedState = false
        }
        for (_, node) in drivingNodes {
            node.isHighlightedState = false
        }
        if deferPublishedReset {
            store.releaseWireInputsOnly()
            let storeRef = store
            DispatchQueue.main.async {
                storeRef.resetPublishedToggleFlags()
            }
        } else {
            store.releaseAllInputs()
            syncFromStore()
        }
    }

    // MARK: - ARK Mobile Floating Joystick -> WASD + Auto-Sprint + Lock

    private func updateJoystickVisual(to point: CGPoint) {
        let scale = CGFloat(store.settings.buttonScale)
        let ringSize: CGFloat = 114 * scale
        let radius = ringSize * 0.44
        let knobSize: CGFloat = 46 * scale

        let rawDx = point.x - stickOrigin.x
        let rawDy = point.y - stickOrigin.y
        let dist = hypot(rawDx, rawDy)
        let clampedDist = min(dist, radius)
        let angle = atan2(rawDy, rawDx)
        let knobX = stickOrigin.x + cos(angle) * clampedDist
        let knobY = stickOrigin.y + sin(angle) * clampedDist

        stickBaseRing.frame = CGRect(x: stickOrigin.x - ringSize / 2, y: stickOrigin.y - ringSize / 2, width: ringSize, height: ringSize)
        stickBaseRing.layer.cornerRadius = ringSize / 2
        stickBaseRing.isHidden = false
        stickBaseRing.alpha = min(0.85, CGFloat(store.settings.hudOpacity) + 0.18)

        stickKnob.frame = CGRect(x: knobX - knobSize / 2, y: knobY - knobSize / 2, width: knobSize, height: knobSize)
        stickKnob.layer.cornerRadius = knobSize / 2
        stickKnob.isHidden = false
        stickKnob.alpha = 0.92

        // Show slide-up Auto-Run Lock target deliberately high above joystick so fast sprinting NEVER false-locks Auto-Run!
        let lockW: CGFloat = 82
        let lockH: CGFloat = 22
        let lockCenter = CGPoint(x: stickOrigin.x, y: max(56, stickOrigin.y - ringSize * 1.05))
        stickLockPill.frame = CGRect(x: lockCenter.x - lockW / 2, y: lockCenter.y - lockH / 2, width: lockW, height: lockH)

        let deadzone = radius * 0.18
        var desiredKeys: Set<ScumPCKey> = []

        if dist > deadzone {
            let nx = rawDx / max(dist, 1)
            let ny = rawDy / max(dist, 1)
            // Wider forward cone (-0.26) so diagonal sprint steering never drops W/Shift in SCUM
            if ny < -0.26 { desiredKeys.insert(.w) }
            if ny > 0.35  { desiredKeys.insert(.s) }
            if nx < -0.35 { desiredKeys.insert(.a) }
            if nx > 0.35  { desiredKeys.insert(.d) }

            // SCUM Real Movement Pacing (Scroll Wheel controls Walk -> Jog -> Sprint, NOT holding Shift!):
            // Engage Max Sprint >= 56% radius (latch down to 42%) and immediately scroll wheel UP (+6 notches)
            // so the character never stays stuck in SCUM's slow walk!
            if store.settings.joystickAutoSprint && !desiredKeys.isEmpty {
                if !stickSprintLatched && dist >= radius * 0.56 {
                    stickSprintLatched = true
                } else if stickSprintLatched && dist < radius * 0.42 {
                    stickSprintLatched = false
                }

                let targetGear: Int
                if stickSprintLatched {
                    targetGear = 3
                } else if dist >= radius * 0.34 {
                    targetGear = 2
                } else {
                    targetGear = 1
                }

                if targetGear != currentJoystickPaceGear {
                    if targetGear == 3 {
                        store.dispatcher.scrollWheel(notches: 6)
                    } else if targetGear == 2 {
                        if currentJoystickPaceGear == 3 {
                            store.dispatcher.scrollWheel(notches: -2)
                        } else {
                            store.dispatcher.scrollWheel(notches: 3)
                        }
                    } else if currentJoystickPaceGear >= 2 {
                        store.dispatcher.scrollWheel(notches: -4)
                    }
                    currentJoystickPaceGear = targetGear
                }
            } else {
                stickSprintLatched = false
            }

            if stickSprintLatched {
                stickKnob.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.84)
            } else {
                stickKnob.backgroundColor = UIColor.white.withAlphaComponent(0.55)
            }

            let pushingUp = ny < -0.60 && dist >= radius * 0.56
            stickLockPill.isHidden = !pushingUp
            stickInLockZone = pushingUp && (point.y <= lockCenter.y + 14 && abs(point.x - lockCenter.x) <= lockW * 0.72)
            stickLockPill.backgroundColor = stickInLockZone
                ? UIColor.systemGreen.withAlphaComponent(0.82)
                : UIColor.systemGreen.withAlphaComponent(0.28)
        } else {
            stickLockPill.isHidden = true
            stickInLockZone = false
            stickSprintLatched = false
            currentJoystickPaceGear = 0
            stickKnob.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        }

        if !desiredKeys.isEmpty && store.postInteractLootPromptVisible {
            // Player resumed walking -> dismiss post-F container prompt cleanly
            store.inventoryWatcher.disarm()
            store.postInteractLootPromptVisible = false
        }
        let fwdAxis = (desiredKeys.contains(.w) ? 1.0 : 0.0) - (desiredKeys.contains(.s) ? 1.0 : 0.0)
        let strAxis = (desiredKeys.contains(.d) ? 1.0 : 0.0) - (desiredKeys.contains(.a) ? 1.0 : 0.0)
        let effectiveGear = store.settings.joystickAutoSprint ? max(1, currentJoystickPaceGear) : 2
        store.updateMovementTelemetry(forward: fwdAxis, strafe: strAxis, paceGear: desiredKeys.isEmpty ? 0 : effectiveGear)
        store.dispatcher.setJoystickKeys(desiredKeys)
    }

    // MARK: - Action Button Handlers

    private func handleButtonDown(_ id: ScumHudButtonID) {
        activePressedButtons.insert(id)
        buttonNodes[id]?.isHighlightedState = true
        switch id {
        case .fireLeft, .fireRight:
            store.setCombatFireHeld(true)
        case .ads:
            if store.settings.adsToggleMode {
                store.toggleADSLock()
            } else {
                store.isHoldingADSButton = true
                store.dispatcher.pressMouse(3)
                store.syncHackEngineState()
            }
        case .interact:
            store.setInteractButtonHeld(true)
        case .reload:
            reloadCheckWorkItem?.cancel()
            reloadCheckTriggered = false
            store.dispatcher.pressKey(.r)
            if store.settings.cleanMinimalHud {
                let holdDelay = min(max(store.settings.holdActionDelaySec, 0.22), 0.50) + 0.04
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.reloadCheckTriggered = true
                    self.store.dispatcher.releaseKey(.r)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.store.dispatcher.tapCombo(modifier: .shift, key: .r)
                    self.store.showToast("Kiểm tra đạn (Shift+R)")
                }
                reloadCheckWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
            }
        case .jump:
            store.dispatcher.pressKey(.space)
        case .crouch:
            crouchProneWorkItem?.cancel()
            crouchProneTriggered = false
            if store.settings.cleanMinimalHud {
                let holdDelay = min(max(store.settings.holdActionDelaySec, 0.22), 0.50)
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.crouchProneTriggered = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.store.dispatcher.tapKey(.x)
                    self.store.showToast("Nằm sát đất (X)")
                }
                crouchProneWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
            } else {
                store.dispatcher.tapKey(.c)
            }
        case .prone:
            store.dispatcher.tapKey(.x)
        case .inventoryTab:
            // Quick tap -> Open Vicinity/Inventory (Tab) + Mouse mode.
            // Hold >= 0.30s -> Hold Tab for SCUM Radial Action Wheel (drag to choose, release to execute).
            tabRadialWorkItem?.cancel()
            tabRadialHeld = false
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.tabRadialHeld = true
                self.store.dispatcher.pressKey(.tab)
            }
            tabRadialWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
        case .mapToggle:
            break
        case .leanLeft:
            if store.settings.leanToggleMode {
                store.toggleLean(.left)
            } else {
                store.dispatcher.pressKey(.q)
            }
        case .leanRight:
            if store.settings.leanToggleMode {
                store.toggleLean(.right)
            } else {
                store.dispatcher.pressKey(.e)
            }
        case .autoRun:
            store.toggleAutoRun()
        case .freeLook:
            store.dispatcher.pressKey(.alt)
        case .speedUp:
            store.dispatcher.scrollWheel(notches: 2)
        case .speedDown:
            store.dispatcher.scrollWheel(notches: -2)
        case .combatMode:
            store.dispatcher.tapKey(.v)
        case .viewToggle:
            store.dispatcher.tapKey(.enter)
        case .holsterCancel:
            store.dispatcher.tapKey(.h)
        case .slowWalk:
            store.toggleSlowWalk()
        }
    }

    private func handleButtonUp(_ id: ScumHudButtonID, cancelled: Bool = false) {
        activePressedButtons.remove(id)
        buttonNodes[id]?.isHighlightedState = false
        switch id {
        case .fireLeft, .fireRight:
            store.setCombatFireHeld(false)
        case .ads:
            if !store.settings.adsToggleMode {
                store.isHoldingADSButton = false
                store.dispatcher.releaseMouse(3)
                store.syncHackEngineState()
            }
        case .interact:
            store.setInteractButtonHeld(false)
            store.armPostInteractContainerHelper()
        case .reload:
            reloadCheckWorkItem?.cancel()
            reloadCheckWorkItem = nil
            if !reloadCheckTriggered {
                store.dispatcher.releaseKey(.r)
            }
            reloadCheckTriggered = false
        case .crouch:
            crouchProneWorkItem?.cancel()
            crouchProneWorkItem = nil
            if store.settings.cleanMinimalHud && !crouchProneTriggered {
                store.dispatcher.tapKey(.c)
            }
            crouchProneTriggered = false
        case .jump:
            store.dispatcher.releaseKey(.space)
        case .inventoryTab:
            tabRadialWorkItem?.cancel()
            tabRadialWorkItem = nil
            if tabRadialHeld {
                tabRadialHeld = false
                store.dispatcher.releaseKey(.tab)
            } else if !cancelled {
                store.triggerInventoryTab()
            }
        case .mapToggle:
            if !cancelled { store.triggerMapToggle() }
        case .leanLeft:
            if !store.settings.leanToggleMode {
                store.dispatcher.releaseKey(.q)
            }
        case .leanRight:
            if !store.settings.leanToggleMode {
                store.dispatcher.releaseKey(.e)
            }
        case .freeLook:
            store.dispatcher.releaseKey(.alt)
        default:
            break
        }
    }

    private func handleDrivingButtonDown(_ id: ScumDrivingButtonID) {
        activePressedDrivingButtons.insert(id)
        drivingNodes[id]?.isHighlightedState = true
        switch id {
        case .steerLeft:
            store.dispatcher.pressKey(.a)
        case .steerRight:
            store.dispatcher.pressKey(.d)
        case .gas:
            store.updateDrivingPedalTelemetry(gas: true)
            store.dispatcher.pressKey(.w)
        case .brakeReverse:
            store.updateDrivingPedalTelemetry(reverse: true)
            store.dispatcher.pressKey(.s)
        case .handbrake:
            store.dispatcher.pressKey(.space)
        case .headlights:
            store.dispatcher.tapKey(.l)
        case .horn:
            store.dispatcher.pressMouse(1)
        case .vehicleInventory:
            store.triggerInventoryTab()
        case .exitVehicle:
            store.dispatcher.tapKey(.f)
            store.isDrivingMode = false
            store.showToast("Đã xuống xe — Chế độ FPS")
        case .cameraToggle:
            store.dispatcher.tapKey(.enter)
        }
    }

    private func handleDrivingButtonUp(_ id: ScumDrivingButtonID) {
        activePressedDrivingButtons.remove(id)
        drivingNodes[id]?.isHighlightedState = false
        switch id {
        case .steerLeft:
            store.dispatcher.releaseKey(.a)
        case .steerRight:
            store.dispatcher.releaseKey(.d)
        case .gas:
            store.updateDrivingPedalTelemetry(gas: false)
            store.dispatcher.releaseKey(.w)
        case .brakeReverse:
            store.updateDrivingPedalTelemetry(reverse: false)
            store.dispatcher.releaseKey(.s)
        case .handbrake:
            store.dispatcher.releaseKey(.space)
        case .horn:
            store.dispatcher.releaseMouse(1)
        default:
            break
        }
    }

    // MARK: - Direct 1:1 Finger Touch Drag-and-Drop Handlers (SCUM Inventory / Health / Chest)

    private func updateDirectTouchRing(at point: CGPoint, grabbing: Bool) {
        directTouchRing.isHidden = false
        directTouchRing.center = point
        if grabbing {
            directTouchRing.layer.borderColor = UIColor.systemGreen.withAlphaComponent(0.92).cgColor
            directTouchRing.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.22)
            directTouchRing.transform = CGAffineTransform(scaleX: 1.15, y: 1.15)
        } else {
            directTouchRing.layer.borderColor = UIColor.cyan.withAlphaComponent(0.75).cgColor
            directTouchRing.backgroundColor = UIColor.white.withAlphaComponent(0.10)
            directTouchRing.transform = .identity
        }
    }

    private func handleDirectFingerTouchesBegan(_ touches: Set<UITouch>, now: TimeInterval) {
        flushPendingDirectDragTransactions()
        for touch in touches {
            trackpadTouches.append(touch)
        }

        if trackpadTouches.count >= 2 {
            releaseDirectHoldInspectIfNeeded()
            directHoldRightClickWorkItem?.cancel()
            directHoldRightClickWorkItem = nil
            directTouchRing.isHidden = true
            if directDragActive {
                directDragActive = false
                directDragPriming = false
                directDragTouchId = nil
                store.dispatcher.releaseMouse(1)
            }
            let p0 = trackpadTouches[0].location(in: self)
            let p1 = trackpadTouches[1].location(in: self)
            let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
            let midNorm = normalizedVideoPoint(for: mid)
            let midStream = streamPixel(for: mid)
            store.dispatcher.anchorAndTeleportCursor(to: midStream, normalizedPoint: midNorm)
            let mx = Int(midStream.x.rounded())
            let my = Int(midStream.y.rounded())
            directAckedPixel = (mx, my)
            directLatestTargetPixel = (mx, my)
            lastTwoFingerMidY = mid.y
            twoFingerMoved = false
            twoFingerStartTime = now
            twoFingerScrollRemainder = 0
            return
        }

        guard let touch = touches.first else { return }
        let pt = touch.location(in: self)
        let tid = ObjectIdentifier(touch)
        let normPt = normalizedVideoPoint(for: pt)
        let streamPt = streamPixel(for: pt)
        let isRepeatTap = (now - lastDirectTapTime) < 0.40
            && hypot(pt.x - lastDirectTapScreenPoint.x, pt.y - lastDirectTapScreenPoint.y) < 28

        if !isRepeatTap {
            store.dispatcher.anchorAndTeleportCursor(to: streamPt, normalizedPoint: normPt)
            let sx = Int(streamPt.x.rounded())
            let sy = Int(streamPt.y.rounded())
            directAckedPixel = (sx, sy)
            directLatestTargetPixel = (sx, sy)
        }

        updateDirectTouchRing(at: pt, grabbing: store.dragLockActive)
        directRightClickTriggered = false
        directRightClickMenuSlid = false
        roles[tid] = .directTouch(
            startScreen: pt,
            startStream: streamPt,
            startTime: now,
            moved: false,
            isRepeatTap: isRepeatTap
        )

        // Pure Hand-Touch 2-Stage Hold on ANY Gun / Item / Wound:
        // Stage 1 (0.16s still): Automatically holds Ctrl so SCUM expands full detailed gun/item stats ("ctrl + hold for more")!
        //   Lift between 0.16s..0.46s -> cleanly closes detailed preview with ZERO stray click!
        // Stage 2 (0.48s still): Releases Ctrl + opens Right-Click Action Menu ("Take in Hands / Unload / Examine / Eat / Drop")
        //   so the player can slide onto any option and release in 1 fluid hand gesture!
        releaseDirectHoldInspectIfNeeded()
        directHoldRightClickWorkItem?.cancel()
        if !isRepeatTap && !store.dragLockActive && !store.lockpickHoldingF {
            let holdNorm = normPt
            let menuHoldSec = min(max(store.settings.directRightClickHoldSec, 0.32), 0.70)
            let inspectHoldSec = min(0.18, max(0.12, menuHoldSec * 0.33))
            let inspectWork = DispatchWorkItem { [weak self] in
                guard let self, self.trackpadTouches.count == 1, !self.directRightClickTriggered, !self.directDragActive else { return }
                self.directHoldInspectWorkItem = nil
                self.directHoldInspectActive = true
                self.store.dispatcher.sendAbsoluteCursor(normalized: holdNorm)
                self.store.dispatcher.pressKey(.ctrl)
            }
            directHoldInspectWorkItem = inspectWork
            DispatchQueue.main.asyncAfter(deadline: .now() + inspectHoldSec, execute: inspectWork)

            let work = DispatchWorkItem { [weak self] in
                guard let self, self.trackpadTouches.count == 1 else { return }
                self.releaseDirectHoldInspectIfNeeded()
                self.directRightClickTriggered = true
                self.directRightClickMenuSlid = false
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                self.store.dispatcher.sendAbsoluteCursor(normalized: holdNorm)
                self.directRightClickTapWorkItem?.cancel()
                let rmbWork = DispatchWorkItem { [weak self] in
                    self?.directRightClickTapWorkItem = nil
                    self?.store.dispatcher.tapMouse(3)
                }
                self.directRightClickTapWorkItem = rmbWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.018, execute: rmbWork)
            }
            directHoldRightClickWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + menuHoldSec, execute: work)
        }
    }

    private func handleDirectFingerTouchesMoved(_ touches: Set<UITouch>) {
        // Two-finger vertical drag -> smooth mouse wheel scroll
        if trackpadTouches.count >= 2 {
            let p0 = trackpadTouches[0].location(in: self)
            let p1 = trackpadTouches[1].location(in: self)
            let midY = (p0.y + p1.y) / 2
            if let prevY = lastTwoFingerMidY {
                let dy = midY - prevY
                if abs(dy) > 4 { twoFingerMoved = true }
                twoFingerScrollRemainder += dy
                let stepThreshold: CGFloat = 18
                while abs(twoFingerScrollRemainder) >= stepThreshold {
                    let dir = twoFingerScrollRemainder > 0 ? 1 : -1
                    store.dispatcher.scrollWheel(notches: dir)
                    twoFingerScrollRemainder -= CGFloat(dir) * stepThreshold
                }
            }
            lastTwoFingerMidY = midY
            return
        }

        for touch in touches {
            let tid = ObjectIdentifier(touch)
            guard case .directTouch(let startScreen, let startStream, let startTime, let wasMoved, let isRepeatTap) = roles[tid] else {
                continue
            }
            let pt = touch.location(in: self)
            let dist = hypot(pt.x - startScreen.x, pt.y - startScreen.y)

            // Support fluid Hold (0.34s) -> Slide onto "Take into hands" -> Release to execute in 1 gesture!
            if directRightClickTriggered {
                let menuNorm = normalizedVideoPoint(for: pt)
                let menuStream = streamPixel(for: pt)
                let mx = Int(menuStream.x.rounded())
                let my = Int(menuStream.y.rounded())
                let dx = mx - directAckedPixel.x
                let dy = my - directAckedPixel.y
                if dx != 0 || dy != 0 {
                    directAckedPixel = (mx, my)
                    directLatestTargetPixel = (mx, my)
                    store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
                }
                store.dispatcher.sendAbsoluteCursor(normalized: menuNorm)
                updateDirectTouchRing(at: pt, grabbing: true)
                if dist >= 16.0 {
                    directRightClickMenuSlid = true
                }
                continue
            }

            // Customizable deadzone (default 9.5pt) absorbs adult fingertip pad roll during Gun-Info / Action-Menu Hold!
            let holdDeadzone = CGFloat(min(max(store.settings.directHoldDeadzonePt, 5.0), 16.0))
            guard wasMoved || dist >= holdDeadzone else { continue }

            releaseDirectHoldInspectIfNeeded()
            directHoldRightClickWorkItem?.cancel()
            directHoldRightClickWorkItem = nil

            let targetNorm = normalizedVideoPoint(for: pt)
            let targetStream = streamPixel(for: pt)
            let targetX = Int(targetStream.x.rounded())
            let targetY = Int(targetStream.y.rounded())
            directLatestTargetPixel = (targetX, targetY)

            if !wasMoved {
                let startNorm = normalizedVideoPoint(for: startScreen)
                if isRepeatTap {
                    store.dispatcher.anchorAndTeleportCursor(to: startStream, normalizedPoint: startNorm)
                    let sx = Int(startStream.x.rounded())
                    let sy = Int(startStream.y.rounded())
                    directAckedPixel = (sx, sy)
                } else {
                    store.dispatcher.sendAbsoluteCursor(normalized: startNorm)
                }
                if !directDragActive && !store.dragLockActive && !store.lockpickHoldingF {
                    directDragActive = true
                    directDragTouchId = tid
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    store.dispatcher.pressMouse(1)
                }

                // UE4 Slate Fast-Flick Safeguard:
                // Send an 8px drag-initiation nudge inside the item slot first, then sweep to current finger
                // 18ms later (1 game frame) so UE4 NativeOnDragDetected always grabs tiny 1x1 items cleanly.
                let rawDx = targetX - directAckedPixel.x
                let rawDy = targetY - directAckedPixel.y
                let pixelJump = hypot(Double(rawDx), Double(rawDy))
                if pixelJump > 10.0 && directDragActive {
                    let nx = Int((Double(rawDx) / pixelJump * 8.0).rounded())
                    let ny = Int((Double(rawDy) / pixelJump * 8.0).rounded())
                    if nx != 0 || ny != 0 {
                        directAckedPixel.x += nx
                        directAckedPixel.y += ny
                        store.dispatcher.sendRawMouseDelta(dx: nx, dy: ny)
                        let nudgeNorm = CGPoint(
                            x: min(max(startNorm.x + CGFloat(nx) / 1920.0, 0), 1),
                            y: min(max(startNorm.y + CGFloat(ny) / 1080.0, 0), 1)
                        )
                        store.dispatcher.sendAbsoluteCursor(normalized: nudgeNorm)
                    }
                    directDragPriming = true
                    directDragCatchupWorkItem?.cancel()
                    let latestNorm = targetNorm
                    let catchup = DispatchWorkItem { [weak self] in
                        guard let self, self.directDragPriming else { return }
                        self.directDragPriming = false
                        let remX = self.directLatestTargetPixel.x - self.directAckedPixel.x
                        let remY = self.directLatestTargetPixel.y - self.directAckedPixel.y
                        if remX != 0 || remY != 0 {
                            self.directAckedPixel = self.directLatestTargetPixel
                            self.store.dispatcher.sendRawMouseDelta(dx: remX, dy: remY)
                        }
                        self.store.dispatcher.sendAbsoluteCursor(normalized: latestNorm)
                    }
                    directDragCatchupWorkItem = catchup
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.018, execute: catchup)
                } else {
                    if rawDx != 0 || rawDy != 0 {
                        directAckedPixel = (targetX, targetY)
                        store.dispatcher.sendRawMouseDelta(dx: rawDx, dy: rawDy)
                    }
                    store.dispatcher.sendAbsoluteCursor(normalized: targetNorm)
                }
            } else if !directDragPriming {
                let dx = targetX - directAckedPixel.x
                let dy = targetY - directAckedPixel.y
                if dx != 0 || dy != 0 {
                    directAckedPixel = (targetX, targetY)
                    store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
                }
                store.dispatcher.sendAbsoluteCursor(normalized: targetNorm)
            }

            updateDirectTouchRing(at: pt, grabbing: directDragActive || store.dragLockActive)
            roles[tid] = .directTouch(
                startScreen: startScreen,
                startStream: startStream,
                startTime: startTime,
                moved: true,
                isRepeatTap: isRepeatTap
            )
        }
    }

    private func handleDirectFingerTouchesEnd(_ touches: Set<UITouch>, cancelled: Bool, now: TimeInterval) {
        let wasHoldingInspectPeek = directHoldInspectActive
        releaseDirectHoldInspectIfNeeded()
        directHoldRightClickWorkItem?.cancel()
        directHoldRightClickWorkItem = nil

        let wasTwoFinger = trackpadTouches.count >= 2
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            let role = roles.removeValue(forKey: tid)
            trackpadTouches.removeAll { $0 === touch }
            if trackpadTouches.isEmpty {
                directTouchRing.isHidden = true
            }

            if tid == directDragTouchId && directDragActive {
                directDragActive = false
                directDragTouchId = nil
                if cancelled {
                    directDragCatchupWorkItem?.cancel()
                    directDragCatchupWorkItem = nil
                    directDragPriming = false
                    store.dispatcher.releaseMouse(1)
                    continue
                }

                let endPt = touch.location(in: self)
                let endNorm = normalizedVideoPoint(for: endPt)
                let endStream = streamPixel(for: endPt)
                let tx = Int(endStream.x.rounded())
                let ty = Int(endStream.y.rounded())
                directLatestTargetPixel = (tx, ty)

                if directDragPriming {
                    directPendingDropRelease = true
                    let dropWork = DispatchWorkItem { [weak self] in
                        guard let self, self.directPendingDropRelease else { return }
                        self.directDropReleaseWorkItem = nil
                        self.store.dispatcher.sendAbsoluteCursor(normalized: endNorm)
                        let nested = DispatchWorkItem { [weak self] in
                            guard let self, self.directPendingDropRelease else { return }
                            self.directDropNestedReleaseWorkItem = nil
                            self.directPendingDropRelease = false
                            self.store.dispatcher.releaseMouse(1)
                        }
                        self.directDropNestedReleaseWorkItem = nested
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.018, execute: nested)
                    }
                    directDropReleaseWorkItem = dropWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.026, execute: dropWork)
                } else {
                    let dx = tx - directAckedPixel.x
                    let dy = ty - directAckedPixel.y
                    if dx != 0 || dy != 0 {
                        directAckedPixel = (tx, ty)
                        store.dispatcher.sendRawMouseDelta(dx: dx, dy: dy)
                    }
                    store.dispatcher.sendAbsoluteCursor(normalized: endNorm)
                    directPendingDropRelease = true
                    let dropWork = DispatchWorkItem { [weak self] in
                        guard let self, self.directPendingDropRelease else { return }
                        self.directDropReleaseWorkItem = nil
                        self.directPendingDropRelease = false
                        self.store.dispatcher.releaseMouse(1)
                    }
                    directDropReleaseWorkItem = dropWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.022, execute: dropWork)
                }
                continue
            }

            if directRightClickTriggered {
                let shouldSelectContextItem = !cancelled && directRightClickMenuSlid
                let releaseNorm = normalizedVideoPoint(for: touch.location(in: self))
                directRightClickTriggered = false
                directRightClickMenuSlid = false
                if shouldSelectContextItem {
                    store.dispatcher.sendAbsoluteCursor(normalized: releaseNorm)
                    schedulePendingDirectTap(delay: 0.018) { [weak self] in
                        self?.store.dispatcher.tapMouse(1)
                    }
                }
                continue
            }

            if !wasTwoFinger, !cancelled,
               case .directTouch(let startScreen, _, let startTime, let moved, let isRepeatTap) = role,
               !moved {
                let tapNorm = normalizedVideoPoint(for: startScreen)
                if store.dragLockActive {
                    store.dispatcher.sendAbsoluteCursor(normalized: tapNorm)
                    schedulePendingDirectTap(delay: 0.018) { [weak self] in
                        self?.store.setDragLock(false)
                    }
                } else if !wasHoldingInspectPeek && (now - startTime) < 0.36 {
                    store.dispatcher.sendAbsoluteCursor(normalized: tapNorm)
                    if isRepeatTap {
                        lastDirectTapTime = 0
                        schedulePendingDirectTap(delay: 0.016) { [weak self] in
                            self?.store.dispatcher.doubleTapMouse(1)
                        }
                    } else {
                        lastDirectTapTime = now
                        lastDirectTapScreenPoint = startScreen
                        // 16ms hover frame ensures UE4 Slate highlights "Take into hands" / button before LMB Down,
                        // while flushing cleanly if a rapid second finger lands elsewhere within 16ms!
                        schedulePendingDirectTap(delay: 0.016) { [weak self] in
                            self?.store.dispatcher.tapMouse(1)
                        }
                    }
                }
            }
        }

        if wasTwoFinger && trackpadTouches.isEmpty {
            if !cancelled && !twoFingerMoved && (now - twoFingerStartTime) < 0.30 {
                store.dispatcher.tapMouse(3)
            }
            lastTwoFingerMidY = nil
            twoFingerMoved = false
            twoFingerScrollRemainder = 0
        }
    }

    // MARK: - Inventory / Map Precision Trackpad Handlers

    private func handleInventoryTrackpadMove(_ touches: Set<UITouch>) {
        let mouseSens = CGFloat(store.settings.mouseSensitivity)

        // Two-finger vertical drag -> smooth mouse wheel scroll (inventory / crafting / map zoom)
        if trackpadTouches.count >= 2 {
            let p0 = trackpadTouches[0].location(in: self)
            let p1 = trackpadTouches[1].location(in: self)
            let midY = (p0.y + p1.y) / 2
            if let prevY = lastTwoFingerMidY {
                let dy = midY - prevY
                if abs(dy) > 3 { twoFingerMoved = true }
                twoFingerScrollRemainder += dy
                let stepThreshold: CGFloat = 18
                while abs(twoFingerScrollRemainder) >= stepThreshold {
                    let dir = twoFingerScrollRemainder > 0 ? 1 : -1
                    store.dispatcher.scrollWheel(notches: dir)
                    twoFingerScrollRemainder -= CGFloat(dir) * stepThreshold
                }
            }
            lastTwoFingerMidY = midY
            return
        }

        // Single-finger drag -> accelerated precision cursor move
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            guard case .trackpad(let lastPt, let startPt, let startTime, let wasMoved) = roles[tid] else { continue }
            let pt = touch.location(in: self)
            let delta = Self.acceleratedTrackpadDelta(dx: pt.x - lastPt.x, dy: pt.y - lastPt.y, sensitivity: mouseSens)
            store.dispatcher.moveMouse(dx: delta.x, dy: delta.y)
            let moved = wasMoved || hypot(pt.x - startPt.x, pt.y - startPt.y) > 8
            roles[tid] = .trackpad(lastPoint: pt, startPoint: startPt, startTime: startTime, moved: moved)
        }
    }

    private func handleInventoryTrackpadEnd(_ touches: Set<UITouch>, cancelled: Bool, now: TimeInterval) {
        let wasTwoFinger = trackpadTouches.count >= 2
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            let role = roles.removeValue(forKey: tid)
            trackpadTouches.removeAll { $0 === touch }

            if tid == oneFingerDragTouchId {
                oneFingerDragTouchId = nil
                store.dispatcher.releaseMouse(1)
                continue
            }

            if !wasTwoFinger, !cancelled,
               case .trackpad(_, let startPt, let startTime, let moved) = role,
               !moved, (now - startTime) < 0.25 {
                // Single-finger quick tap -> Left Click (also arms 1-finger double-tap-drag window)
                lastTrackpadTapTime = now
                lastTrackpadTapPoint = startPt
                store.dispatcher.tapMouse(1)
            }
        }

        if wasTwoFinger && trackpadTouches.isEmpty {
            if !cancelled && !twoFingerMoved && (now - twoFingerStartTime) < 0.28 {
                // Two-finger quick tap -> Right Click (SCUM item context menu)
                store.dispatcher.tapMouse(3)
            }
            lastTwoFingerMidY = nil
            twoFingerMoved = false
            twoFingerScrollRemainder = 0
        }
    }
}

// MARK: - Top SwiftUI HUD Overlay, Extra Keys Drawer, Trackpad Dock & Sheets

struct ScumArkTouchHUDLayer: View {
    @ObservedObject var store: ScumArkHudStore
    let streamControlsVisible: Bool
    var statsOverlayVisible: Bool = true
    var statsPosition: StreamStatsPosition = .right
    var stretchToFill: Bool = false
    var isVpnActive: Bool = false
    var vpnReconnectPromptReady: Bool = false
    var touchGeometryProvider: (() -> NativeStreamTouchGeometry)? = nil
    var onToggleStretchToFill: ((Bool) -> Void)? = nil
    var onReconnectDirect: (() -> Void)? = nil
    var onApplyLowLatencyPreset: (() -> Void)? = nil

    private func topBarHorizontalOffset(for proxy: GeometryProxy) -> CGFloat {
        // OpenNOW places 3 round buttons on top-left (~148pt + leading notch inset) and a compact Stats Pill
        // on top-right (~235pt + trailing notch inset when visible). Use true UIWindow hardware insets so
        // ContentView's outer .ignoresSafeArea() never lets the Notch cover HUD elements.
        let effLeading = max(proxy.safeAreaInsets.leading, store.hardwareSafeInsets.left)
        let effTrailing = max(proxy.safeAreaInsets.trailing, store.hardwareSafeInsets.right)
        let leftZone: CGFloat = (statsOverlayVisible && statsPosition == .left)
            ? max(effLeading + 240, 248)
            : max(effLeading + 148, 154)
        let rightZone: CGFloat = (statsOverlayVisible && statsPosition == .right)
            ? max(effTrailing + 240, 248)
            : max(effTrailing + 16, 20)
        let corridorMidX = (leftZone + (proxy.size.width - rightZone)) / 2
        let desiredOffset = corridorMidX - (proxy.size.width / 2)
        return min(max(desiredOffset, -110), 110)
    }

    var body: some View {
        if store.isEnabled && streamControlsVisible {
            GeometryReader { proxy in
                let effLeading = max(proxy.safeAreaInsets.leading, store.hardwareSafeInsets.left)
                let effTrailing = max(proxy.safeAreaInsets.trailing, store.hardwareSafeInsets.right)
                let notchCenterShift = (effLeading - effTrailing) / 2
                let cleanCenteredTop = store.settings.cleanMinimalHud && !store.showStreamSystemChrome
                let topOffsetX = (store.isInventoryMouseMode || cleanCenteredTop) ? notchCenterShift : topBarHorizontalOffset(for: proxy)
                let topRowY: CGFloat = cleanCenteredTop ? 8 : ((statsOverlayVisible && statsPosition == .center) ? 62 : 24)

                ZStack {
                    // 1. High-frequency UIKit Multi-Touch Canvas (receives true safeAreaInsets & live stream geometry)
                    ScumArkTouchSurfaceRepresentable(
                        store: store,
                        safeInsets: proxy.safeAreaInsets,
                        touchGeometryProvider: touchGeometryProvider
                    )
                    .ignoresSafeArea()

                    // 1B. Live FPS Combat Hack Overlay (ESP Target Boxes, Aimbot FOV Circle, Laser Crosshair & 4x/8x Digital Sniper Scope)
                    if store.overlayMode == .fps && !store.isEditingLayout {
                        ScumCombatHackLiveOverlay(
                            store: store,
                            leftInset: effLeading,
                            rightInset: effTrailing
                        )
                        .allowsHitTesting(false)
                    }

                    // 2. Top Stack — 100% HIDDEN during Inventory/Loot mode so SCUM's VICINITY, CRAFTING, Pick Up All & HANDS are 0% covered!
                    VStack(spacing: 6) {
                        if !store.isInventoryMouseMode {
                            topUtilityBar(compact: proxy.size.width < 760)
                                .offset(x: topOffsetX)
                                .padding(.top, topRowY)
                        }

                        if !store.isInventoryMouseMode && vpnReconnectPromptReady && !isVpnActive && !store.showExtraDrawer && !store.isEditingLayout {
                            Button {
                                onReconnectDirect?()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.green)
                                    Text("VPN vừa tắt — Bấm hạ Ping ngay (chớp 2s)")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.32), in: Capsule())
                                .overlay(Capsule().stroke(Color.green.opacity(0.85), lineWidth: 0.9))
                            }
                            .buttonStyle(.plain)
                            .offset(x: topOffsetX)
                        } else if isVpnActive && !store.showExtraDrawer && !store.isEditingLayout && !store.isInventoryMouseMode {
                            Button {
                                onReconnectDirect?()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.yellow)
                                    Text("VPN đang bật — Tắt VPN để hạ ping")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.92))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(Color.black.opacity(0.58), in: Capsule())
                                .overlay(Capsule().stroke(Color.yellow.opacity(0.45), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .offset(x: topOffsetX)
                        }

                        if store.postInteractLootPromptVisible,
                           store.overlayMode == .fps,
                           !store.showLockpickPanel,
                           !store.showExtraDrawer,
                           !store.showLootRadarSheet,
                           !store.isEditingLayout {
                            postInteractContainerBar
                                .offset(x: topOffsetX)
                        }

                        if let route = store.pinnedLootWaypoint,
                           !store.isInventoryMouseMode,
                           !store.showLockpickPanel,
                           !store.showExtraDrawer,
                           !store.showLootRadarSheet,
                           !store.isEditingLayout {
                            pinnedWaypointBanner(route: route, screenWidth: proxy.size.width)
                                .offset(x: topOffsetX)
                        }

                        if store.showLockpickPanel && !store.isEditingLayout {
                            ScumAutoLockpickOverlay(store: store)
                                .padding(.top, store.isInventoryMouseMode ? 8 : 0)
                                .offset(x: store.isInventoryMouseMode ? notchCenterShift : 0)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        } else if store.showExtraDrawer && !store.isEditingLayout && !store.isInventoryMouseMode {
                            extraKeysDrawer
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let toast = store.toastText,
                           !store.isInventoryMouseMode,
                           !store.showExtraDrawer,
                           !store.showLockpickPanel,
                           !store.showChatSheet,
                           !store.showSettingsSheet,
                           !store.showVipHackSheet,
                           !store.showLootRadarSheet {
                            Text(toast)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.68), in: Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                                .allowsHitTesting(false)
                        }

                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    // 2B. Direct Zero-Grid Loot POI Dots & Names right over SCUM's real Map (M) + Side Filter Rail in empty right margin
                    if store.overlayMode == .map && !store.isEditingLayout && !store.showLootRadarSheet && !store.showSettingsSheet && !store.showVipHackSheet && !store.showChatSheet {
                        ScumGameMapPoiOverlay(
                            store: store,
                            leftInset: effLeading,
                            rightInset: effTrailing
                        )
                        .zIndex(14)
                    }

                    // 3. Inventory / Health Bottom-Center Waist Bar (hidden in Map mode so 0% of SCUM Map Z-row is covered!)
                    if store.isInventoryMouseMode && store.overlayMode != .map && !store.isEditingLayout {
                        inventoryBottomDock
                            .offset(x: notchCenterShift)
                            .padding(.bottom, 6)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }

                    // 4. Layout Editing Bottom Control Bar
                    if store.isEditingLayout {
                        layoutEditBottomBar
                            .padding(.bottom, max(14, proxy.safeAreaInsets.bottom + 8))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }

                    // 5. Vietnamese -> English Quick Chat Modal
                    if store.showChatSheet {
                        ScumQuickChatOverlay(store: store)
                            .zIndex(20)
                    }

                    // 5B. SCUM Building Pre-Loot Scanner & Nearest Loot Sector GPS Radar
                    if store.showLootRadarSheet {
                        ScumLootRadarOverlay(store: store)
                            .zIndex(24)
                    }

                    // 5C. SCUM VIP Cloud Hack Suite Modal (ESP, AI Aimbot, 60Hz No-Recoil, Night Vision GPU, 4x/8x Scope)
                    if store.showVipHackSheet {
                        ScumVipHackOverlay(store: store)
                            .zIndex(24.5)
                    }

                    // 6. Sensitivity, Display, Ping & Control Settings Sheet
                    if store.showSettingsSheet {
                        ScumHudSettingsOverlay(
                            store: store,
                            stretchToFill: stretchToFill,
                            isVpnActive: isVpnActive,
                            onToggleStretchToFill: onToggleStretchToFill,
                            onReconnectDirect: onReconnectDirect,
                            onApplyLowLatencyPreset: onApplyLowLatencyPreset
                        )
                        .zIndex(25)
                    }
                }
                .animation(.easeInOut(duration: 0.16), value: store.showExtraDrawer)
                .animation(.easeInOut(duration: 0.16), value: store.overlayMode)
                .animation(.easeInOut(duration: 0.16), value: store.isDrivingMode)
                .animation(.easeInOut(duration: 0.16), value: store.isEditingLayout)
            }
        }
    }

    private func compactWaypointWidth(for screenWidth: CGFloat) -> CGFloat {
        screenWidth < 760 ? 105 : 155
    }

    private var postInteractContainerBar: some View {
        HStack(spacing: 6) {
            Text("Mở Hòm/Xác?")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white)

            Button {
                store.enterInventoryTouchWithoutKey(autoDetected: false)
            } label: {
                Text("Chạm Kéo Đồ")
                    .font(.system(size: 9.5, weight: .heavy))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.green, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                store.closeContainerWhileStayingInFps()
            } label: {
                Text("Đóng Hòm")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.red.opacity(0.78), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                store.postInteractLootPromptVisible = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.72))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(Color.black.opacity(0.74), in: Capsule())
        .overlay(Capsule().stroke(Color.cyan.opacity(0.75), lineWidth: 0.9))
    }

    private func pinnedWaypointBanner(route: ScumLootRouteResult, screenWidth: CGFloat) -> some View {
        let arrived = route.distanceKm < 0.18
        return VStack(spacing: 2.5) {
            if store.settings.showLootCompassBar {
                ScumLiveCompassTapeView(
                    headingDeg: store.estimatedHeadingDeg,
                    targetBearingDeg: Double(route.bearingDegrees),
                    headingCalibrated: store.headingCalibrated,
                    width: screenWidth < 760 ? 196 : 236
                )
            }

            pinnedWaypointTopCapsule(route: route, screenWidth: screenWidth, arrived: arrived)

            if store.showHeadingSyncBar {
                headingCalibrationStrip
            }
        }
    }

    private func pinnedWaypointTopCapsule(route: ScumLootRouteResult, screenWidth: CGFloat, arrived: Bool) -> some View {
        let distText = ScumLootIntelligenceDB.formattedDistance(route.distanceKm)
        let etaSpeed = store.currentMoveSpeedMps > 1.2 ? store.currentMoveSpeedMps : (store.isDrivingMode ? 16.0 : 5.8)
        let etaText = ScumLootIntelligenceDB.formattedETA(distanceKm: route.distanceKm, speedMps: etaSpeed)
        let turn = store.turnGuidance(toward: route.bearingDegrees)
        let statusColor: Color = arrived ? .green : (store.headingCalibrated ? (turn.onTrack ? .green : .yellow) : .yellow)
        let arrowRotation = store.headingCalibrated ? Double(turn.deltaDeg) : Double(route.bearingDegrees)
        let distanceSummary = arrived
            ? "ĐÃ TỚI (\(distText))"
            : "\(distText) • \(etaText)"
        let syncTitle = store.headingCalibrated
            ? "\(Int(store.estimatedHeadingDeg.rounded()))°"
            : "Hướng"

        return HStack(spacing: 5) {
            Button {
                store.openLootRadar(tab: 0)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: arrived ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(statusColor)
                        .rotationEffect(.degrees(arrived ? 0 : arrowRotation))
                        .animation(.linear(duration: 0.08), value: arrowRotation)
                    Text("[\(route.poi.sector)]")
                        .font(.system(size: 9, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                    Text(distanceSummary)
                        .font(.system(size: 9, weight: .heavy).monospacedDigit())
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            if arrived {
                Button {
                    store.pinNextNearestLootStop()
                } label: {
                    Text("Tiếp")
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                store.showHeadingSyncBar.toggle()
            } label: {
                Text(syncTitle)
                    .font(.system(size: 8, weight: .bold).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(store.headingCalibrated ? Color.cyan : Color.yellow, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                store.clearPinnedLootRoute()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.70))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.black.opacity(0.54), in: Capsule())
        .overlay(Capsule().stroke((arrived || (store.headingCalibrated && turn.onTrack)) ? Color.green.opacity(0.75) : Color.white.opacity(0.22), lineWidth: 0.8))
    }

    private var headingCalibrationStrip: some View {
        HStack(spacing: 3.5) {
            Text("Hướng Map(M):")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.cyan)

            headingQuickChip("B", degrees: 0)
            headingQuickChip("ĐB", degrees: 45)
            headingQuickChip("Đ", degrees: 90)
            headingQuickChip("ĐN", degrees: 135)
            headingQuickChip("N", degrees: 180)
            headingQuickChip("TN", degrees: 225)
            headingQuickChip("T", degrees: 270)
            headingQuickChip("TB", degrees: 315)

            Button {
                store.pulseInGameAwarenessCompass()
            } label: {
                Text("La bàn")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.mint, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Color.black.opacity(0.78), in: Capsule())
        .overlay(Capsule().stroke(Color.cyan.opacity(0.65), lineWidth: 0.8))
    }

    private func headingQuickChip(_ label: String, degrees: Double) -> some View {
        let current = Int(store.estimatedHeadingDeg.rounded()) % 360
        let active = store.headingCalibrated && abs(current - Int(degrees)) <= 22
        let fg: Color = active ? .black : .white
        let bg: Color = active ? .green : Color.white.opacity(0.14)

        return Button {
            store.syncPlayerHeading(degrees)
        } label: {
            Text(label)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(fg)
                .padding(.horizontal, 5)
                .padding(.vertical, 2.5)
                .background(bg, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func topUtilityBar(compact: Bool) -> some View {
        HStack(spacing: compact ? 2.5 : 3.5) {
            switch store.overlayMode {
            case .inventory:
                hudPill(title: "Đóng Túi", icon: "xmark", tint: .red, emphasized: true) {
                    store.closeOverlayWithKey(.tab)
                }
                hudPill(title: "Máu", icon: "heart.text.square", tint: .pink, emphasized: true) {
                    store.triggerHealthOverlay(ignoreDebounce: true)
                }
                hudPill(title: compact ? "" : "Soi Nhà", icon: "building.2.fill", tint: .cyan, emphasized: true) {
                    store.openLootRadar(tab: 1)
                }
                hudPill(title: "Đã Đóng", icon: "figure.run", tint: .green, emphasized: true) {
                    store.returnToFpsWithoutKey()
                }
                hudPill(title: "Esc", icon: "escape", tint: .white) {
                    store.closeOverlayWithKey(.escape)
                }
            case .health:
                hudPill(title: "Đóng Máu", icon: "xmark", tint: .red, emphasized: true) {
                    store.closeOverlayWithKey(.tab)
                }
                hudPill(title: "Túi", icon: "backpack.fill", tint: .orange, emphasized: true) {
                    store.triggerInventoryTab(ignoreDebounce: true)
                }
                hudPill(title: "Đã Đóng", icon: "figure.run", tint: .green, emphasized: true) {
                    store.returnToFpsWithoutKey()
                }
                hudPill(title: "Esc", icon: "escape", tint: .white) {
                    store.closeOverlayWithKey(.escape)
                }
            case .map:
                hudPill(title: "Đóng Map", icon: "xmark", tint: .orange, emphasized: true) {
                    store.closeOverlayWithKey(.m)
                }
                hudPill(
                    title: compact ? "Tìm Đồ" : "Tìm Đồ Gần Nhất",
                    icon: "location.north.line.fill",
                    tint: .green,
                    highlighted: store.showLootRadarSheet,
                    emphasized: true
                ) {
                    store.openLootRadar(tab: 0)
                }
                hudPill(title: "Đã Đóng", icon: "figure.run", tint: .green, emphasized: true) {
                    store.returnToFpsWithoutKey()
                }
                hudPill(title: "Esc", icon: "escape", tint: .white) {
                    store.closeOverlayWithKey(.escape)
                }
            case .freeMouse:
                hudPill(title: "Về FPS", icon: "scope", tint: .green, emphasized: true) {
                    store.returnToFpsWithoutKey()
                }
                hudPill(title: "Tab", icon: "backpack.fill", tint: .white) {
                    store.triggerInventoryTab()
                }
                hudPill(title: "Máu", icon: "heart.text.square", tint: .pink, emphasized: true) {
                    store.triggerHealthOverlay()
                }
                hudPill(title: "Esc", icon: "escape", tint: .white) {
                    store.closeOverlayWithKey(.escape)
                }
            case .fps:
                if store.settings.cleanMinimalHud {
                    fpsMinimalTouchPills
                } else {
                    fpsFullClassicPills(compact: compact)
                }
            }
        }
        .padding(.horizontal, compact ? 4.5 : 5.5)
        .padding(.vertical, 3)
        .background(Color.black.opacity(store.settings.cleanMinimalHud ? 0.30 : 0.42), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
    }

    @ViewBuilder
    private var fpsMinimalTouchPills: some View {
        if store.isDrivingMode || store.showLockpickPanel {
            hudPill(title: "Túi", icon: "backpack.fill", tint: .orange, emphasized: true) {
                store.triggerInventoryTab()
            }
        }
        hudPill(
            title: "Loot",
            icon: "dot.radiowaves.left.and.right",
            tint: .green,
            highlighted: store.showLootRadarSheet || store.pinnedLootWaypoint != nil,
            emphasized: true
        ) {
            store.openLootRadar()
        }
        hudPill(
            title: "Cậy",
            icon: "lock.open.fill",
            tint: .yellow,
            highlighted: store.showLockpickPanel || store.autoLockpickRunning
        ) {
            store.toggleLockpickPanel()
        }
        let hackCount = store.activeHackCount
        hudPill(
            title: hackCount > 0 ? "Hack \(hackCount)" : "Hack",
            icon: "scope",
            tint: hackCount > 0 ? .red : .pink,
            highlighted: store.showVipHackSheet || hackCount > 0,
            emphasized: true
        ) {
            store.openVipHackSheet()
        }
        if store.isDrivingMode {
            hudPill(title: "Xuống Xe", icon: "car.fill", tint: .mint, highlighted: true) {
                store.toggleDrivingMode()
            }
        }
        hudPill(
            title: "",
            icon: store.showExtraDrawer ? "xmark" : "line.3.horizontal",
            tint: .white,
            highlighted: store.showExtraDrawer
        ) {
            store.showExtraDrawer.toggle()
        }
    }

    @ViewBuilder
    private func fpsFullClassicPills(compact: Bool) -> some View {
        hudPill(title: compact ? "" : "Máu", icon: "heart.text.square", tint: .pink) {
            store.triggerHealthOverlay()
        }
        hudPill(
            title: compact ? "" : "Loot",
            icon: "dot.radiowaves.left.and.right",
            tint: .green,
            highlighted: store.showLootRadarSheet || store.pinnedLootWaypoint != nil,
            emphasized: true
        ) {
            store.openLootRadar()
        }
        hudPill(
            title: compact ? "" : "Cậy",
            icon: "lock.open.fill",
            tint: .yellow,
            highlighted: store.showLockpickPanel || store.autoLockpickRunning
        ) {
            store.toggleLockpickPanel()
        }
        let hackCount = store.activeHackCount
        hudPill(
            title: compact ? (hackCount > 0 ? "\(hackCount)" : "Hack") : (hackCount > 0 ? "Hack \(hackCount)" : "Hack"),
            icon: "scope",
            tint: hackCount > 0 ? .red : .pink,
            highlighted: store.showVipHackSheet || hackCount > 0,
            emphasized: true
        ) {
            store.openVipHackSheet()
        }
        hudPill(
            title: store.isDrivingMode ? (compact ? "Lái" : "Đang lái") : (compact ? "" : "Xe"),
            icon: "car.fill",
            tint: .mint,
            highlighted: store.isDrivingMode
        ) {
            store.toggleDrivingMode()
        }
        if store.isDrivingMode || store.showLockpickPanel {
            hudPill(title: compact ? "" : "Map", icon: "map", tint: .white) {
                store.triggerMapToggle()
            }
        }
        hudPill(title: "", icon: "cursorarrow", tint: .white) {
            store.toggleInventoryMouseMode(manual: true)
        }
        hudPill(title: "", icon: "keyboard", tint: .white) {
            openChatFromBar()
        }
        hudPill(title: "", icon: store.showExtraDrawer ? "chevron.up" : "ellipsis", tint: .white, highlighted: store.showExtraDrawer) {
            store.showExtraDrawer.toggle()
        }
        hudPill(title: "", icon: "gearshape", tint: .white, highlighted: store.isEditingLayout) {
            openSettingsFromBar()
        }
    }

    private func openChatFromBar() {
        if store.showLockpickPanel || store.autoLockpickRunning {
            store.stopAutoLockpick()
            store.showLockpickPanel = false
        }
        store.showLootRadarSheet = false
        store.showExtraDrawer = false
        store.releaseAllInputs()
        store.showChatSheet = true
        store.refreshGyroState()
    }

    private func openSettingsFromBar() {
        if store.showLockpickPanel || store.autoLockpickRunning {
            store.stopAutoLockpick()
            store.showLockpickPanel = false
        }
        store.showLootRadarSheet = false
        store.showExtraDrawer = false
        store.releaseAllInputs()
        store.showSettingsSheet = true
        store.refreshGyroState()
    }

    private var extraKeysDrawer: some View {
        VStack(spacing: 6) {
            extraDrawerPrimaryRow
            extraDrawerSecondaryRow
            extraDrawerSystemRow
        }
        .padding(8)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.20), lineWidth: 0.8))
    }

    private var extraDrawerPrimaryRow: some View {
        HStack(spacing: 5) {
            extraKeyChip(store.isDrivingMode ? "Đi bộ" : "Lái xe", sub: "", tint: .mint) {
                store.showExtraDrawer = false
                store.toggleDrivingMode()
            }
            extraKeyChip("Bản đồ", sub: "M", tint: .cyan) {
                store.showExtraDrawer = false
                store.triggerMapToggle(ignoreDebounce: true)
            }
            extraKeyChip("Máu", sub: "Shift+Q", tint: .pink) {
                store.showExtraDrawer = false
                store.triggerHealthOverlay(ignoreDebounce: true)
            }
            extraKeyChip("Chat", sub: "Việt→Anh", tint: .green) {
                openChatFromBar()
            }
            extraKeyChip("1P/3P", sub: "Góc nhìn", tint: .yellow) {
                store.dispatcher.tapKey(.enter)
                store.showExtraDrawer = false
            }
            extraKeyChip("Thủ thế", sub: "V", tint: .orange) {
                store.dispatcher.tapKey(.v)
                store.showExtraDrawer = false
            }
        }
    }

    private var extraDrawerSecondaryRow: some View {
        HStack(spacing: 5) {
            extraKeyChip(store.micActive ? "Mic BẬT" : "Mic", sub: "B", tint: store.micActive ? .green : .white) {
                store.toggleMic()
                store.showExtraDrawer = false
            }
            extraKeyChip("Đạn", sub: "Shift+R", tint: .cyan) {
                store.dispatcher.tapCombo(modifier: .shift, key: .r)
                store.showExtraDrawer = false
            }
            extraKeyChip("Kẹt đạn", sub: "Ctrl+R", tint: .orange) {
                store.dispatcher.tapCombo(modifier: .ctrl, key: .r)
                store.showExtraDrawer = false
            }
            extraKeyChip("Đèn/Cất", sub: "H", tint: .yellow) {
                store.dispatcher.tapKey(.h)
                store.showExtraDrawer = false
            }
            extraKeyChip("Đêm", sub: "N", tint: .green) {
                store.dispatcher.tapKey(.n)
                store.showExtraDrawer = false
            }
            extraKeyChip("Thả đồ", sub: "G", tint: .red) {
                store.dispatcher.tapKey(.g)
                store.showExtraDrawer = false
            }
        }
    }

    private var extraDrawerSystemRow: some View {
        HStack(spacing: 5) {
            extraKeyChip(store.showStreamSystemChrome ? "Ẩn FPS/Ping" : "FPS/Ping", sub: "", tint: .cyan) {
                store.showStreamSystemChrome.toggle()
                store.showExtraDrawer = false
            }
            extraKeyChip("Cài đặt", sub: "HUD", tint: .green) {
                openSettingsFromBar()
            }
            extraKeyChip("Stream", sub: "Thoát/Độ nét", tint: .orange) {
                store.showExtraDrawer = false
                store.onOpenStreamMenu?()
            }
            extraKeyChip("Hạ Ping", sub: "Nối lại", tint: .mint) {
                store.showExtraDrawer = false
                onReconnectDirect?()
            }
            extraKeyChip("Esc", sub: "Menu Game", tint: .gray) {
                store.showExtraDrawer = false
                store.dispatcher.tapKey(.escape)
            }
        }
    }

    @ViewBuilder
    private var inventoryBottomDock: some View {
        VStack(spacing: 4) {
            if let toast = store.toastText {
                Text(toast)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .allowsHitTesting(false)
            }

            if store.overlayMode == .map {
                mapBottomDockRow
            } else {
                if !store.settings.directFingerLoot {
                    trackpadExtraMiniRow
                }
                lootBottomMainRow
            }
        }
    }

    private var mapBottomDockRow: some View {
        HStack(spacing: 4) {
            dockActionBtn("Đóng Map", width: 62, height: 26, bg: Color.orange.opacity(0.72), stroke: .orange) {
                store.closeOverlayWithKey(.m)
            }
            dockActionBtn("Tìm Đồ Gần Nhất", width: 92, height: 26, bg: Color.green.opacity(0.45), stroke: .green) {
                store.openLootRadar(tab: 0)
            }
            dockActionBtn("Đã Đóng", width: 52, height: 26, bg: Color.green.opacity(0.38), stroke: .green) {
                store.returnToFpsWithoutKey()
            }
            dockActionBtn("Esc", width: 32, height: 26, bg: Color.black.opacity(0.55), stroke: Color.white.opacity(0.30)) {
                store.closeOverlayWithKey(.escape)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.68), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.8))
    }

    private var lootBottomMainRow: some View {
        let isHealth = (store.overlayMode == .health)
        let medLabel = isHealth ? "Túi" : "Máu"
        let medBg = isHealth ? Color.orange.opacity(0.44) : Color.pink.opacity(0.38)
        let medStroke: Color = isHealth ? .orange : .pink
        let inspectActive = store.invCtrlActive

        return HStack(spacing: 2.5) {
            dockActionBtn("Đóng", width: 40, height: 25, bg: Color.red.opacity(0.72), stroke: .red) {
                store.closeOverlayWithKey(.tab)
            }
            dockActionBtn("FPS", width: 32, height: 25, bg: Color.green.opacity(0.42), stroke: .green) {
                store.returnToFpsWithoutKey()
            }
            dockActionBtn("x2", width: 26, height: 25, bg: Color.black.opacity(0.52), stroke: Color.green.opacity(0.70)) {
                store.dispatcher.doubleTapMouse(1)
            }
            dockActionBtn("Tay", width: 32, height: 25, bg: Color.black.opacity(0.52), stroke: Color.cyan.opacity(0.75)) {
                store.dispatcher.tapMouse(3)
            }
            dockActionBtn("↻90°", width: 30, height: 25, bg: Color.black.opacity(0.52), stroke: Color.white.opacity(0.30)) {
                store.dispatcher.rotateItemInInventory()
            }
            bottomLockpickPillButton
            dockActionBtn(medLabel, width: 33, height: 25, bg: medBg, stroke: medStroke) {
                if isHealth {
                    store.triggerInventoryTab(ignoreDebounce: true)
                } else {
                    store.triggerHealthOverlay(ignoreDebounce: true)
                }
            }
            dockActionBtn("Soi", width: 30, height: 25, bg: Color.cyan.opacity(0.30), stroke: .cyan) {
                store.openLootRadar(tab: 1)
            }
            dockActionBtn(
                "Xem",
                width: 34,
                height: 25,
                bg: inspectActive ? Color.cyan.opacity(0.75) : Color.blue.opacity(0.42),
                stroke: .cyan
            ) {
                store.toggleInspectDetailsInfo()
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.68), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.8))
    }

    private var bottomLockpickPillButton: some View {
        let running = store.autoLockpickRunning
        let fg: Color = running ? .black : .white
        let bg: Color = running ? .yellow : Color.yellow.opacity(0.26)
        return Button {
            store.toggleLockpickPanel()
        } label: {
            Text(running ? "DỪNG" : "Cậy")
                .font(.system(size: 9, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(fg)
                .frame(width: 34, height: 25)
                .background(bg, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.yellow.opacity(0.85), lineWidth: 0.85))
        }
        .buttonStyle(.plain)
    }

    private var trackpadExtraMiniRow: some View {
        HStack(spacing: 3.5) {
            ZStack {
                Text(store.dragDropHolding ? "KÉO" : "Giữ Kéo")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 23)
                    .background(
                        store.dragDropHolding ? Color.orange.opacity(0.75) : Color.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                ScumHoldTouchOverlay { holding in
                    store.setDragDropHold(holding)
                }
                .frame(width: 48, height: 23)
            }

            ZStack {
                Text(store.lockpickHoldingF ? "GIỮ F" : "Giữ F")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 23)
                    .background(
                        store.lockpickHoldingF ? Color.orange.opacity(0.75) : Color.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                ScumHoldTouchOverlay { holding in
                    store.setLockpickHold(holding)
                }
                .frame(width: 46, height: 23)
            }

            dockActionBtn(
                "Ghim",
                width: 34,
                height: 23,
                bg: store.dragLockActive ? Color.orange.opacity(0.72) : Color.black.opacity(0.50),
                stroke: Color.white.opacity(0.24)
            ) {
                store.toggleDragLock()
            }

            dockActionBtn("−", width: 22, height: 23, bg: Color.black.opacity(0.50), stroke: Color.white.opacity(0.24)) {
                store.adjustMouseSensitivity(delta: -0.35)
            }
            Text(String(format: "%.1fx", store.settings.mouseSensitivity))
                .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 30, height: 23)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            dockActionBtn("+", width: 22, height: 23, bg: Color.black.opacity(0.50), stroke: Color.green.opacity(0.45)) {
                store.adjustMouseSensitivity(delta: 0.35)
            }

            dockActionBtn(
                "Shift",
                width: 34,
                height: 23,
                bg: store.invShiftActive ? Color.green.opacity(0.55) : Color.black.opacity(0.50),
                stroke: Color.white.opacity(0.20)
            ) {
                store.toggleInvShift()
            }
            dockActionBtn(
                "Ctrl",
                width: 32,
                height: 23,
                bg: store.invCtrlActive ? Color.green.opacity(0.55) : Color.black.opacity(0.50),
                stroke: Color.white.opacity(0.20)
            ) {
                store.toggleInvCtrl()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Color.black.opacity(0.66), in: Capsule())
    }

    private func dockActionBtn(
        _ title: String,
        width: CGFloat,
        height: CGFloat,
        bg: Color,
        stroke: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .frame(width: width, height: height)
                .background(bg, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(stroke, lineWidth: 0.85))
        }
        .buttonStyle(.plain)
    }

    private var layoutEditBottomBar: some View {
        HStack(spacing: 12) {
            Text("Kéo từng nút tới vị trí ưng ý")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)

            Button("Đặt lại") {
                store.resetLayoutPositions()
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.82), in: Capsule())
            .foregroundStyle(.white)

            Button("Lưu & Xong") {
                store.isEditingLayout = false
                store.saveSettings()
                store.showToast("Đã lưu bố cục nút")
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.green.opacity(0.90), in: Capsule())
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.95), in: Capsule())
        .overlay(Capsule().stroke(Color.cyan.opacity(0.82), lineWidth: 1.4))
        .preferredColorScheme(.dark)
    }

    private func hudPill(
        title: String,
        icon: String,
        tint: Color,
        highlighted: Bool = false,
        emphasized: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                if !title.isEmpty {
                    Text(title)
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(highlighted ? .black : .white.opacity(0.94))
            .padding(.horizontal, title.isEmpty ? 5.5 : 6.5)
            .padding(.vertical, 4)
            .background(
                highlighted
                    ? tint
                    : (emphasized ? tint.opacity(0.34) : Color.white.opacity(0.08)),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(
                    emphasized ? tint.opacity(0.55) : Color.clear,
                    lineWidth: 0.8
                )
            )
        }
        .buttonStyle(.plain)
    }

    private func extraKeyChip(_ label: String, sub: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(label)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                if !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(tint.opacity(0.32), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Grandmaster AI Gold Auto-Lockpick Floating HUD Panel

private struct ScumAutoLockpickOverlay: View {
    @ObservedObject var store: ScumArkHudStore

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if store.autoLockpickRunning {
                        store.stopAutoLockpick()
                    } else {
                        store.startAutoLockpick()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.autoLockpickRunning ? "stop.fill" : "bolt.shield.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(store.autoLockpickRunning ? "DỪNG NGAY" : "BẮT ĐẦU CẬY VÀNG")
                            .font(.system(size: 10.5, weight: .heavy))
                    }
                    .foregroundStyle(store.autoLockpickRunning ? .white : .black)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        store.autoLockpickRunning ? Color.red : Color.yellow,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                ForEach(ScumAutoLockpickMode.allCases) { mode in
                    Button {
                        store.settings.autoLockpickMode = mode
                        store.saveSettings()
                        if store.autoLockpickRunning {
                            store.startAutoLockpick()
                        }
                    } label: {
                        Text(mode == .aiGoldSolver ? "AI Vàng" : "Nhấp F+0.2x")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(store.settings.autoLockpickMode == mode ? .black : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                store.settings.autoLockpickMode == mode
                                    ? Color.cyan
                                    : Color.white.opacity(0.12),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }

                // Manual F feather/hold backup button
                ZStack {
                    Text(store.lockpickHoldingF ? "GIỮ F" : "Giữ F")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            store.lockpickHoldingF ? Color.orange : Color.white.opacity(0.12),
                            in: Capsule()
                        )
                    ScumHoldTouchOverlay { holding in
                        store.setLockpickHold(holding)
                    }
                    .frame(width: 48, height: 24)
                }

                Button {
                    store.settings.autoLockpickRetryLoop.toggle()
                    store.saveSettings()
                } label: {
                    Text("Lặp")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(store.settings.autoLockpickRetryLoop ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(
                            store.settings.autoLockpickRetryLoop ? Color.green : Color.white.opacity(0.10),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)

                Button {
                    store.stopAutoLockpick()
                    store.showLockpickPanel = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Text(store.autoLockpickStatus)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.yellow)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("Góc \(store.autoLockpickAngleDeg)° • Xoay \(store.autoLockpickRotationPct)%")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.green)

                HStack(spacing: 3) {
                    Button { store.adjustLockpickArc(delta: -40) } label: {
                        Text("−").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 18, height: 18).background(Color.white.opacity(0.14), in: Circle())
                    }.buttonStyle(.plain)
                    Text("\(store.settings.lockpickArcMickeys)p")
                        .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                    Button { store.adjustLockpickArc(delta: 40) } label: {
                        Text("+").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 18, height: 18).background(Color.white.opacity(0.14), in: Circle())
                    }.buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: 470)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.yellow.opacity(0.65), lineWidth: 1.0)
        )
    }
}

// MARK: - Live PUBG-Style Sliding Compass Tape, Heading-Up Mini-Radar & SCUM Map (M) 1-Swipe GPS Calibration

private struct ScumLiveCompassTapeView: View {
    let headingDeg: Double
    let targetBearingDeg: Double
    let headingCalibrated: Bool
    let width: CGFloat

    private func signedAngleDelta(from: Double, to: Double) -> Double {
        let diff = (to - from + 540.0).truncatingRemainder(dividingBy: 360.0) - 180.0
        return diff < -180.0 ? diff + 360.0 : diff
    }

    private func cardinalLabel(for deg: Int) -> String? {
        switch ((deg % 360) + 360) % 360 {
        case 0:   return "B"
        case 45:  return "ĐB"
        case 90:  return "Đ"
        case 135: return "ĐN"
        case 180: return "N"
        case 225: return "TN"
        case 270: return "T"
        case 315: return "TB"
        default:  return nil
        }
    }

    var body: some View {
        let delta = signedAngleDelta(from: headingDeg, to: targetBearingDeg)
        let onTrack = headingCalibrated && abs(delta) <= 15.0
        let halfFov: Double = 75.0 // 150° visible ribbon

        ZStack {
            Canvas { context, size in
                let midX = size.width / 2
                let pxPerDeg = size.width / CGFloat(halfFov * 2)
                let startStep = Int(floor((headingDeg - halfFov - 15.0) / 15.0)) * 15
                let endStep = Int(ceil((headingDeg + halfFov + 15.0) / 15.0)) * 15

                var d = startStep
                while d <= endStep {
                    let diff = Double(d) - headingDeg
                    let x = midX + CGFloat(diff) * pxPerDeg
                    if x >= 10 && x <= size.width - 10 {
                        let norm = ((d % 360) + 360) % 360
                        let isCardinal = (norm % 45 == 0)
                        let tickH: CGFloat = isCardinal ? 3.5 : 2.2
                        var tick = Path()
                        tick.move(to: CGPoint(x: x, y: 0))
                        tick.addLine(to: CGPoint(x: x, y: tickH))
                        context.stroke(
                            tick,
                            with: .color(isCardinal ? .white.opacity(0.75) : .white.opacity(0.32)),
                            lineWidth: isCardinal ? 1.0 : 0.7
                        )

                        if let card = cardinalLabel(for: norm) {
                            let isNorth = (norm == 0)
                            let text = Text(card)
                                .font(.system(size: isNorth ? 8.5 : 7.5, weight: .heavy))
                                .foregroundColor(isNorth ? .cyan : .white.opacity(0.92))
                            context.draw(text, at: CGPoint(x: x, y: 10.5))
                        } else if norm % 30 == 0 {
                            let text = Text(String(format: "%03d", norm))
                                .font(.system(size: 7, weight: .semibold).monospacedDigit())
                                .foregroundColor(.white.opacity(0.55))
                            context.draw(text, at: CGPoint(x: x, y: 10.5))
                        }
                    }
                    d += 15
                }

                // Target marker diamond on the compass ribbon (or glowing turn chevron on left/right edge!)
                let clampedDelta = min(max(delta, -halfFov + 6), halfFov - 6)
                let markerX = midX + CGFloat(clampedDelta) * pxPerDeg
                let markerColor: Color = onTrack ? .green : .yellow

                if abs(delta) <= halfFov - 5 {
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: markerX, y: 1.5))
                    diamond.addLine(to: CGPoint(x: markerX + 3.8, y: 5.0))
                    diamond.addLine(to: CGPoint(x: markerX, y: 8.5))
                    diamond.addLine(to: CGPoint(x: markerX - 3.8, y: 5.0))
                    diamond.closeSubpath()
                    context.fill(diamond, with: .color(markerColor))
                } else {
                    let isRight = delta > 0
                    let edgeX: CGFloat = isRight ? (size.width - 9) : 9
                    let chevron = Text(isRight ? ">>" : "<<")
                        .font(.system(size: 7.5, weight: .black))
                        .foregroundColor(.yellow)
                    context.draw(chevron, at: CGPoint(x: edgeX, y: 9.0))
                }

                // Fixed top-center hairline needle
                var needle = Path()
                needle.move(to: CGPoint(x: midX, y: 0))
                needle.addLine(to: CGPoint(x: midX, y: size.height))
                context.stroke(needle, with: .color(onTrack ? .green : .white.opacity(0.85)), lineWidth: 1.3)
            }
            .frame(width: width, height: 17)
        }
        .background(Color.black.opacity(0.46), in: Capsule())
        .overlay(Capsule().stroke(onTrack ? Color.green.opacity(0.85) : Color.white.opacity(0.20), lineWidth: 0.8))
        .allowsHitTesting(false)
    }
}

private struct ScumGameMapPoiOverlay: View {
    @ObservedObject var store: ScumArkHudStore
    let leftInset: CGFloat
    let rightInset: CGFloat

    private var visiblePois: [ScumMapPOI] {
        guard store.mapPoiFilter != .hidden else { return [] }
        return ScumLootIntelligenceDB.pois.filter { store.mapPoiFilter.matches($0) }
    }

    var body: some View {
        let pois = visiblePois
        let activeFilter = store.mapPoiFilter
        let notchSafe = store.settings.notchSafeFullScreen
        let pinnedId = store.pinnedLootWaypoint?.poi.id

        GeometryReader { proxy in
            let leftCut = notchSafe ? leftInset : 0
            let rightCut = notchSafe ? rightInset : 0
            let activeW = max(1, proxy.size.width - leftCut - rightCut)
            // Empirically measured exact SCUM Map (M) 5x5 island bounds on live iPhone 12 Pro (`x: 0.2193..0.7807, y: 0..1`)
            let mapRect = CGRect(
                x: leftCut + activeW * 0.2193,
                y: 0,
                width: activeW * 0.5614,
                height: proxy.size.height
            )

            ZStack {
                // 1. Pure pass-through POI Dots + Short Names directly on SCUM's real Map (0% grid lines, 0% top/bottom bars!)
                if !pois.isEmpty {
                    Canvas { context, _ in
                        var placedLabelRects: [CGRect] = []
                        let ordered: [ScumMapPOI]
                        if activeFilter == .all {
                            ordered = pois.sorted { a, b in
                                func rank(_ p: ScumMapPOI) -> Int {
                                    if p.id == pinnedId { return 0 }
                                    if p.categories.contains(.traderSafeZone) { return 1 }
                                    if p.id == "airfield_b2" || p.id == "naval_a4" || p.id == "nuclear_c0" || p.id == "police_samobor_d4" { return 2 }
                                    if p.categories.contains(.policeEarlyGuns) { return 3 }
                                    if p.categories.contains(.medicalMeds) { return 4 }
                                    if p.categories.contains(.lockpickTools) { return 5 }
                                    return 6
                                }
                                return rank(a) < rank(b)
                            }
                        } else {
                            ordered = pois
                        }

                        for poi in ordered {
                            let px = mapRect.minX + CGFloat(poi.gridX / 5.0) * mapRect.width
                            let py = mapRect.minY + CGFloat(poi.gridY / 5.0) * mapRect.height
                            let isPinned = (poi.id == pinnedId)
                            let dotColor = poi.mapDotColor
                            let r: CGFloat = isPinned ? 4.4 : 3.3

                            let haloRect = CGRect(x: px - (r + 1.3), y: py - (r + 1.3), width: (r + 1.3) * 2, height: (r + 1.3) * 2)
                            context.fill(Path(ellipseIn: haloRect), with: .color(.black.opacity(0.85)))
                            let dotRect = CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)
                            context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
                            if isPinned {
                                context.stroke(Path(ellipseIn: haloRect), with: .color(.yellow), lineWidth: 1.3)
                            }

                            let labelW = max(32.0, CGFloat(poi.shortLabel.count) * 4.9 + 8.0)
                            let labelH: CGFloat = 12.5
                            let preferAbove = py > (mapRect.minY + 22)
                            let rawLabelY = preferAbove ? (py - r - labelH / 2 - 2.5) : (py + r + labelH / 2 + 2.5)
                            let clampedX = min(max(px, mapRect.minX + labelW / 2 + 3), mapRect.maxX - labelW / 2 - 3)
                            let clampedY = min(max(rawLabelY, mapRect.minY + labelH / 2 + 3), mapRect.maxY - labelH / 2 - 3)
                            let candidateRect = CGRect(x: clampedX - labelW / 2, y: clampedY - labelH / 2, width: labelW, height: labelH)

                            let collides = placedLabelRects.contains { $0.insetBy(dx: -2, dy: -1.5).intersects(candidateRect) }
                            if !collides || activeFilter != .all || isPinned {
                                placedLabelRects.append(candidateRect)
                                let bgPath = Path(roundedRect: candidateRect, cornerRadius: 4)
                                context.fill(bgPath, with: .color(.black.opacity(0.76)))
                                context.stroke(bgPath, with: .color(dotColor.opacity(0.85)), lineWidth: 0.75)
                                let txt = Text(poi.shortLabel)
                                    .font(.system(size: 7.5, weight: .bold))
                                    .foregroundColor(.white)
                                context.draw(txt, at: CGPoint(x: candidateRect.midX, y: candidateRect.midY))
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }

                // 2. Compact Vertical Controls & Filter Rail tucked strictly inside the EMPTY RIGHT MARGIN (0% overlap on SCUM Map!)
                VStack(spacing: 4) {
                    Button {
                        store.closeOverlayWithKey(.m)
                    } label: {
                        Text("Đóng Map")
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(.white)
                            .frame(width: 74, height: 24)
                            .background(Color.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    VStack(spacing: 3) {
                        ForEach(ScumMapOverlayFilter.allCases) { filter in
                            let selected = (store.mapPoiFilter == filter)
                            Button {
                                store.mapPoiFilter = filter
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(filter.tint)
                                        .frame(width: 6, height: 6)
                                    Text(filter.label)
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(selected ? .black : .white.opacity(0.90))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 6)
                                .frame(width: 74, height: 21)
                                .background(
                                    selected ? filter.tint : Color.black.opacity(0.62),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(selected ? filter.tint : Color.white.opacity(0.18), lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 3) {
                        Button {
                            store.openLootRadar(tab: 1)
                        } label: {
                            Text("Soi nhà")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 21)
                                .background(Color.cyan.opacity(0.38), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.cyan.opacity(0.75), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.closeOverlayWithKey(.escape)
                        } label: {
                            Text("Esc")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 27, height: 21)
                                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.28), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        store.returnToFpsWithoutKey()
                    } label: {
                        Text("Về FPS")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 74, height: 21)
                            .background(Color.green.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.green.opacity(0.80), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.trailing, max(rightCut + 8, 10))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Live FPS Combat Hack Overlay (ESP Boxes, Aimbot FOV Circle, Laser Crosshair & 4x/8x Digital Sniper Scope)

private struct ScumCombatHackLiveOverlay: View {
    @ObservedObject var store: ScumArkHudStore
    let leftInset: CGFloat
    let rightInset: CGFloat

    var body: some View {
        let notchSafe = store.settings.notchSafeFullScreen
        let espOn = store.settings.hackEspEnabled
        let fullTracerOn = store.settings.hackFullScreenEnemyTracer
        let lootEspOn = store.settings.hackLootItemEspEnabled
        let aimbotOn = store.settings.hackAimbotEnabled
        let triggerOn = store.settings.hackTriggerbotEnabled
        let bone = store.settings.hackAimbotBone
        let fovPt = CGFloat(store.settings.hackAimbotFovPt)
        let crosshair = store.settings.hackCrosshairStyle
        let targets = store.detectedTargets
        let scopeMode = store.settings.hackDigitalScopeMode
        let scopeActive = scopeMode.isActive(isAdsActive: store.isAdsActive)
        let scopeZoom = Int(scopeMode.zoomFactor.rounded())
        let scopeImg = store.digitalScopeCGImage

        GeometryReader { proxy in
            let leftCut = notchSafe ? leftInset : 0
            let rightCut = notchSafe ? rightInset : 0
            let activeW = max(1, proxy.size.width - leftCut - rightCut)
            let activeH = max(1, proxy.size.height)
            let centerX = leftCut + activeW * 0.50
            let centerY = activeH * 0.50

            ZStack {
                // 1. High-Speed Canvas for FOV Circle, Real-Time ESP Bounding Boxes, Enemy Tracers, Ground Loot ESP & Laser Reticles
                if espOn || fullTracerOn || lootEspOn || aimbotOn || triggerOn || crosshair != .off {
                    Canvas { context, _ in
                        let center = CGPoint(x: centerX, y: centerY)
                        let bottomAnchor = CGPoint(x: centerX, y: activeH - 18)

                        // A. Aimbot FOV Ring
                        if aimbotOn {
                            let fovRect = CGRect(x: centerX - fovPt, y: centerY - fovPt, width: fovPt * 2, height: fovPt * 2)
                            let locked = targets.contains { $0.kind == .enemy }
                            let ringColor: Color = locked ? .green.opacity(0.78) : .red.opacity(0.45)
                            context.stroke(
                                Path(ellipseIn: fovRect),
                                with: .color(ringColor),
                                style: StrokeStyle(lineWidth: locked ? 1.4 : 1.0, dash: locked ? [] : [5, 4])
                            )
                        }

                        // B. ESP Enemy Bounding Boxes, Directional Snapline Tracers & Ground Loot Item Markers
                        if espOn || fullTracerOn || lootEspOn || aimbotOn {
                            var enemyRank = 0
                            for target in targets {
                                let b = target.boundingBoxNorm
                                if target.kind == .lootItem {
                                    guard lootEspOn else { continue }
                                    let rect = CGRect(
                                        x: leftCut + b.minX * activeW,
                                        y: b.minY * activeH,
                                        width: max(16, b.width * activeW),
                                        height: max(14, b.height * activeH)
                                    )
                                    context.stroke(Path(rect.insetBy(dx: -0.8, dy: -0.8)), with: .color(.black.opacity(0.85)), lineWidth: 2.0)
                                    context.stroke(Path(rect), with: .color(.cyan.opacity(0.95)), lineWidth: 1.2)
                                    let tagText = "ĐỒ LOOT \(target.estimatedDistanceMeters)m"
                                    let tagW = max(54, CGFloat(tagText.count) * 4.5 + 8)
                                    let tagH: CGFloat = 12
                                    let tagRect = CGRect(
                                        x: min(max(rect.midX - tagW / 2, leftCut + 4), leftCut + activeW - tagW - 4),
                                        y: max(8, rect.minY - tagH - 2),
                                        width: tagW,
                                        height: tagH
                                    )
                                    let tagPath = Path(roundedRect: tagRect, cornerRadius: 3.5)
                                    context.fill(tagPath, with: .color(.black.opacity(0.80)))
                                    context.stroke(tagPath, with: .color(.cyan.opacity(0.90)), lineWidth: 0.75)
                                    context.draw(
                                        Text(tagText).font(.system(size: 7, weight: .heavy)).foregroundColor(.cyan),
                                        at: CGPoint(x: tagRect.midX, y: tagRect.midY)
                                    )
                                    continue
                                }

                                guard espOn || fullTracerOn || aimbotOn else { continue }
                                let isPrimary = (enemyRank == 0)
                                enemyRank += 1
                                let rect = CGRect(
                                    x: leftCut + b.minX * activeW,
                                    y: b.minY * activeH,
                                    width: max(18, b.width * activeW),
                                    height: max(26, b.height * activeH)
                                )
                                let boxColor: Color = isPrimary ? .green : .red

                                // Outer dark shadow + tactical ESP frame
                                context.stroke(Path(rect.insetBy(dx: -0.8, dy: -0.8)), with: .color(.black.opacity(0.82)), lineWidth: 2.2)
                                context.stroke(Path(rect), with: .color(boxColor.opacity(0.92)), lineWidth: isPrimary ? 1.5 : 1.1)

                                let boneNorm = (bone == .head) ? target.headPointNorm : target.chestPointNorm
                                let bonePt = CGPoint(
                                    x: leftCut + boneNorm.x * activeW,
                                    y: boneNorm.y * activeH
                                )

                                // Full-Screen Enemy Tracer Line (from bottom-center radar anchor to enemy feet, or crosshair to bone)
                                if fullTracerOn {
                                    var tracerPath = Path()
                                    tracerPath.move(to: bottomAnchor)
                                    tracerPath.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                                    context.stroke(tracerPath, with: .color(boxColor.opacity(0.72)), lineWidth: isPrimary ? 1.3 : 1.0)
                                }
                                if isPrimary && aimbotOn {
                                    var snapPath = Path()
                                    snapPath.move(to: center)
                                    snapPath.addLine(to: bonePt)
                                    context.stroke(snapPath, with: .color(.green.opacity(0.65)), style: StrokeStyle(lineWidth: 1.0, dash: [3, 2]))
                                }

                                // Locked Head/Chest Bone Dot
                                let boneR: CGFloat = isPrimary ? 3.5 : 2.6
                                let boneRect = CGRect(x: bonePt.x - boneR, y: bonePt.y - boneR, width: boneR * 2, height: boneR * 2)
                                context.fill(Path(ellipseIn: boneRect), with: .color(.yellow))
                                context.stroke(Path(ellipseIn: boneRect.insetBy(dx: -0.8, dy: -0.8)), with: .color(.black), lineWidth: 1.0)

                                // Direction, Distance & Confidence Pill above ESP Box
                                let dirPrefix = fullTracerOn ? "ĐỊCH \(target.directionTag)" : "ĐỊCH"
                                let labelText = "\(dirPrefix) \(target.estimatedDistanceMeters)m • \(Int((target.confidence * 100).rounded()))%"
                                let pillW = max(68, CGFloat(labelText.count) * 4.6 + 10)
                                let pillH: CGFloat = 13
                                let pillRect = CGRect(
                                    x: min(max(rect.midX - pillW / 2, leftCut + 4), leftCut + activeW - pillW - 4),
                                    y: max(8, rect.minY - pillH - 3),
                                    width: pillW,
                                    height: pillH
                                )
                                let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                                context.fill(pillPath, with: .color(.black.opacity(0.80)))
                                context.stroke(pillPath, with: .color(boxColor.opacity(0.90)), lineWidth: 0.8)
                                context.draw(
                                    Text(labelText).font(.system(size: 7.5, weight: .heavy)).foregroundColor(.white),
                                    at: CGPoint(x: pillRect.midX, y: pillRect.midY)
                                )
                            }
                        }

                        // C. Always-On Precision Laser Crosshair
                        switch crosshair {
                        case .off:
                            break
                        case .redDot:
                            let outer = CGRect(x: centerX - 3.6, y: centerY - 3.6, width: 7.2, height: 7.2)
                            let inner = CGRect(x: centerX - 2.3, y: centerY - 2.3, width: 4.6, height: 4.6)
                            context.fill(Path(ellipseIn: outer), with: .color(.black.opacity(0.85)))
                            context.fill(Path(ellipseIn: inner), with: .color(.red))
                        case .precisionCross:
                            var cross = Path()
                            let gap: CGFloat = 3.5
                            let arm: CGFloat = 9.5
                            cross.move(to: CGPoint(x: centerX - gap - arm, y: centerY))
                            cross.addLine(to: CGPoint(x: centerX - gap, y: centerY))
                            cross.move(to: CGPoint(x: centerX + gap, y: centerY))
                            cross.addLine(to: CGPoint(x: centerX + gap + arm, y: centerY))
                            cross.move(to: CGPoint(x: centerX, y: centerY - gap - arm))
                            cross.addLine(to: CGPoint(x: centerX, y: centerY - gap))
                            cross.move(to: CGPoint(x: centerX, y: centerY + gap))
                            cross.addLine(to: CGPoint(x: centerX, y: centerY + gap + arm))
                            context.stroke(cross, with: .color(.black.opacity(0.85)), lineWidth: 2.4)
                            context.stroke(cross, with: .color(.green), lineWidth: 1.3)
                            let dot = CGRect(x: centerX - 1.3, y: centerY - 1.3, width: 2.6, height: 2.6)
                            context.fill(Path(ellipseIn: dot), with: .color(.green))
                        case .bowSniperDrop:
                            var sPath = Path()
                            sPath.move(to: CGPoint(x: centerX - 12, y: centerY))
                            sPath.addLine(to: CGPoint(x: centerX - 3, y: centerY))
                            sPath.move(to: CGPoint(x: centerX + 3, y: centerY))
                            sPath.addLine(to: CGPoint(x: centerX + 12, y: centerY))
                            sPath.move(to: CGPoint(x: centerX, y: centerY + 3))
                            sPath.addLine(to: CGPoint(x: centerX, y: centerY + 26))
                            let dropTicks: [CGFloat] = [9.0, 16.0, 23.0]
                            for dropY in dropTicks {
                                let tickW: CGFloat = (dropY == 16.0) ? 5.0 : 3.2
                                sPath.move(to: CGPoint(x: centerX - tickW, y: centerY + dropY))
                                sPath.addLine(to: CGPoint(x: centerX + tickW, y: centerY + dropY))
                            }
                            context.stroke(sPath, with: .color(.black.opacity(0.85)), lineWidth: 2.2)
                            context.stroke(sPath, with: .color(.cyan), lineWidth: 1.2)
                            let cDot = CGRect(x: centerX - 1.6, y: centerY - 1.6, width: 3.2, height: 3.2)
                            context.fill(Path(ellipseIn: cDot), with: .color(.red))
                        }
                    }
                }

                // 2. Live 4x / 8x Digital Sniper Scope Picture-in-Picture (PiP)
                if scopeActive {
                    let scopeSize: CGFloat = 112
                    let scopeCenterX = min(leftCut + activeW - scopeSize / 2 - 84, centerX + 122)
                    let scopeCenterY = max(scopeSize / 2 + 44, centerY - 68)

                    ZStack {
                        if let cg = scopeImg {
                            Image(decorative: cg, scale: 1.0)
                                .resizable()
                                .interpolation(.none)
                                .scaledToFill()
                                .frame(width: scopeSize, height: scopeSize)
                                .clipShape(Circle())
                        } else {
                            Circle()
                                .fill(Color.black.opacity(0.62))
                                .frame(width: scopeSize, height: scopeSize)
                        }

                        // Mil-Dot Sniper Reticle Overlay inside Scope
                        Canvas { ctx, sz in
                            let mid = CGPoint(x: sz.width / 2, y: sz.height / 2)
                            var cross = Path()
                            cross.move(to: CGPoint(x: 8, y: mid.y))
                            cross.addLine(to: CGPoint(x: sz.width - 8, y: mid.y))
                            cross.move(to: CGPoint(x: mid.x, y: 8))
                            cross.addLine(to: CGPoint(x: mid.x, y: sz.height - 8))
                            ctx.stroke(cross, with: .color(.green.opacity(0.75)), lineWidth: 0.9)
                            let cDot = CGRect(x: mid.x - 1.8, y: mid.y - 1.8, width: 3.6, height: 3.6)
                            ctx.fill(Path(ellipseIn: cDot), with: .color(.red))
                        }
                        .frame(width: scopeSize, height: scopeSize)

                        Circle()
                            .stroke(Color.green.opacity(0.88), lineWidth: 1.8)
                            .frame(width: scopeSize, height: scopeSize)

                        Text("ZOOM \(scopeZoom)X")
                            .font(.system(size: 8, weight: .heavy))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green, in: Capsule())
                            .offset(y: scopeSize / 2 - 8)
                    }
                    .position(x: scopeCenterX, y: scopeCenterY)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - SCUM VIP Cloud Hack Menu Modal (0 Emojis, 4 Sub-Tabs: Aimbot & ESP, No-Recoil, Night Vision & Scope, Macros)

private struct ScumVipHackOverlay: View {
    @ObservedObject var store: ScumArkHudStore

    private let tabTitles = [
        "Aimbot & ESP",
        "Kìm Tâm & Bắn",
        "Sáng Đêm & Ngắm",
        "Tiện Ích Loot",
        "Spawn Đồ & Admin"
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture {
                    store.showVipHackSheet = false
                    store.refreshGyroState()
                }

            VStack(spacing: 8) {
                // Header Row
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("BẢNG HACK SCUM VIP (CLOUD STREAM)")
                            .font(.system(size: 12, weight: .heavy))
                            .foregroundStyle(.white)
                        Text("Đọc hình ảnh CVPixelBuffer 60FPS & điều hướng chuột trực tiếp — Đang bật \(store.activeHackCount) tính năng")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }

                    Spacer(minLength: 4)

                    Button {
                        store.applyFullPvpHackCombo()
                    } label: {
                        Text("Bật Full Combo PvP")
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.green, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.disableAllHacks()
                    } label: {
                        Text("Tắt Hết")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.72), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.showVipHackSheet = false
                        store.refreshGyroState()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                // 4 Sub-Tab Switcher
                HStack(spacing: 4) {
                    ForEach(0..<tabTitles.count, id: \.self) { idx in
                        let selected = (store.vipHackTab == idx)
                        Button {
                            store.vipHackTab = idx
                        } label: {
                            Text(tabTitles[idx])
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5.5)
                                .background(
                                    selected ? Color.red : Color.white.opacity(0.09),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Sub-Tab Body
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 8) {
                        switch store.vipHackTab {
                        case 0:
                            aimbotEspTabContent
                        case 1:
                            noRecoilRapidFireTabContent
                        case 2:
                            nightVisionScopeTabContent
                        case 3:
                            utilityMacroTabContent
                        default:
                            adminItemSpawnerTabContent
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(12)
            .frame(width: 536, height: 326)
            .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.96), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.red.opacity(0.45), lineWidth: 1.1)
            )
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private var aimbotEspTabContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            hackToggleRow(
                title: "ESP Khung Địch & Khoảng Cách (CVPixelBuffer Vision)",
                subtitle: "Tự động đóng khung mục tiêu, chấm đầu/ngực và báo cự ly mét",
                isOn: Binding(
                    get: { store.settings.hackEspEnabled },
                    set: { store.settings.hackEspEnabled = $0; store.saveSettings() }
                )
            )

            hackToggleRow(
                title: "ESP Đường Kẻ Chỉ Vị Trí Địch Toàn Màn Hình (360° Tracer)",
                subtitle: "Quét toàn bộ màn hình, kẻ đường chỉ hướng Trái/Phải/Giữa tới từng tên địch trong bụi rậm",
                isOn: Binding(
                    get: { store.settings.hackFullScreenEnemyTracer },
                    set: { store.settings.hackFullScreenEnemyTracer = $0; store.saveSettings() }
                )
            )

            hackToggleRow(
                title: "ESP Soi Đồ Loot Dưới Đất & Trên Kệ (Đánh Dấu Vật Phẩm)",
                subtitle: "Tự động đóng khung xanh ĐỒ LOOT cho súng, đạn, tua-vít, thuốc rơi trên sàn tối",
                isOn: Binding(
                    get: { store.settings.hackLootItemEspEnabled },
                    set: { store.settings.hackLootItemEspEnabled = $0; store.saveSettings() }
                )
            )

            hackToggleRow(
                title: "AI Aimbot Khóa Tâm Tự Động 60Hz",
                subtitle: "Tự động kéo tâm chuột bám theo đầu hoặc ngực mục tiêu trong vòng FOV",
                isOn: Binding(
                    get: { store.settings.hackAimbotEnabled },
                    set: { store.settings.hackAimbotEnabled = $0; store.saveSettings() }
                )
            )

            HStack(spacing: 6) {
                Text("Kích hoạt Aimbot:")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                ForEach(ScumAimbotActivationMode.allCases) { mode in
                    let sel = (store.settings.hackAimbotActivation == mode)
                    Button {
                        store.settings.hackAimbotActivation = mode
                        store.saveSettings()
                    } label: {
                        Text(mode.label)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(sel ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(sel ? Color.green : Color.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 6) {
                Text("Điểm khóa mục tiêu:")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                ForEach(ScumAimbotBone.allCases) { bone in
                    let sel = (store.settings.hackAimbotBone == bone)
                    Button {
                        store.settings.hackAimbotBone = bone
                        store.saveSettings()
                    } label: {
                        Text(bone.label)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(sel ? .black : .white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(sel ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            hackSliderRow(
                title: "Bán kính vòng FOV Aimbot",
                valueText: "\(Int(store.settings.hackAimbotFovPt)) pt",
                value: Binding(
                    get: { store.settings.hackAimbotFovPt },
                    set: { store.settings.hackAimbotFovPt = $0; store.saveSettings() }
                ),
                range: 35...150
            )

            hackSliderRow(
                title: "Lực hút khóa tâm (Aimbot Speed)",
                valueText: "\(Int((store.settings.hackAimbotStrength * 100).rounded()))%",
                value: Binding(
                    get: { store.settings.hackAimbotStrength },
                    set: { store.settings.hackAimbotStrength = $0; store.saveSettings() }
                ),
                range: 0.20...1.00
            )

            hackToggleRow(
                title: "Triggerbot Tự Bắn Khi Tâm Chạm Địch",
                subtitle: "Tự động nhấp cò ngay khi tâm ngắm đi qua người mục tiêu",
                isOn: Binding(
                    get: { store.settings.hackTriggerbotEnabled },
                    set: { store.settings.hackTriggerbotEnabled = $0; store.saveSettings() }
                )
            )
        }
    }

    private var noRecoilRapidFireTabContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            hackToggleRow(
                title: "No-Recoil Kìm Tâm Chống Giật 60Hz",
                subtitle: "Tự động ghìm chuột xuống theo nhịp xả đạn khi giữ nút BẮN",
                isOn: Binding(
                    get: { store.settings.hackNoRecoilEnabled },
                    set: { store.settings.hackNoRecoilEnabled = $0; store.saveSettings() }
                )
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("Cấu hình súng SCUM (Chạm để nạp thông số ghìm tâm):")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                HStack(spacing: 4) {
                    ForEach(ScumRecoilWeaponPreset.allCases) { preset in
                        let sel = (store.settings.hackRecoilWeapon == preset)
                        Button {
                            store.selectRecoilWeaponPreset(preset)
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(sel ? .black : .white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4.5)
                                .background(sel ? Color.orange : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            hackSliderRow(
                title: "Lực ghìm tâm dọc (Vertical Recoil)",
                valueText: String(format: "%.1f px/nhịp", store.settings.hackNoRecoilVertical),
                value: Binding(
                    get: { store.settings.hackNoRecoilVertical },
                    set: {
                        store.settings.hackNoRecoilVertical = $0
                        store.settings.hackRecoilWeapon = .custom
                        store.saveSettings()
                    }
                ),
                range: 0.5...22.0
            )

            hackSliderRow(
                title: "Bù giật ngang (Horizontal Drift)",
                valueText: String(format: "%+.1f px/nhịp", store.settings.hackNoRecoilHorizontal),
                value: Binding(
                    get: { store.settings.hackNoRecoilHorizontal },
                    set: {
                        store.settings.hackNoRecoilHorizontal = $0
                        store.settings.hackRecoilWeapon = .custom
                        store.saveSettings()
                    }
                ),
                range: -8.0...8.0
            )

            hackToggleRow(
                title: "Rapid-Fire Bắn Liên Thanh Cho Súng Đơn / Lục (18 CPS)",
                subtitle: "Giữ nút BẮN để tự nhấp cò siêu tốc cho súng lục, M1 Garand, SVD, Shotgun",
                isOn: Binding(
                    get: { store.settings.hackRapidFireEnabled },
                    set: { store.settings.hackRapidFireEnabled = $0; store.saveSettings() }
                )
            )
        }
    }

    private var nightVisionScopeTabContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Hack Thị Giác GPU (Sáng Ban Đêm / Lọc Bụi Rậm / Kính Đêm NVG):")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                HStack(spacing: 5) {
                    ForEach(ScumVisualHackMode.allCases) { mode in
                        let sel = (store.settings.hackVisualMode == mode)
                        Button {
                            store.settings.hackVisualMode = mode
                            store.saveSettings()
                        } label: {
                            Text(mode.label)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(sel ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(sel ? Color.green : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            hackSliderRow(
                title: "Cường độ tăng sáng ban đêm & hầm tối",
                valueText: "\(Int((store.settings.hackNightVisionIntensity * 100).rounded()))%",
                value: Binding(
                    get: { store.settings.hackNightVisionIntensity },
                    set: { store.settings.hackNightVisionIntensity = $0; store.saveSettings() }
                ),
                range: 0.25...1.00
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("Tâm Laser Cố Định Giữa Màn Hình (Bắn Cung & Súng Không Cần Ngắm):")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                HStack(spacing: 5) {
                    ForEach(ScumLaserCrosshairStyle.allCases) { style in
                        let sel = (store.settings.hackCrosshairStyle == style)
                        Button {
                            store.settings.hackCrosshairStyle = style
                            store.saveSettings()
                        } label: {
                            Text(style.label)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(sel ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(sel ? Color.cyan : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Ống Ngắm Số Phóng Đại 4x / 8x Trực Tiếp Từ Luồng Video (Sniper PiP):")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                HStack(spacing: 4) {
                    ForEach(ScumDigitalScopeMode.allCases) { mode in
                        let sel = (store.settings.hackDigitalScopeMode == mode)
                        Button {
                            store.settings.hackDigitalScopeMode = mode
                            store.saveSettings()
                        } label: {
                            Text(mode.label)
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(sel ? .black : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(sel ? Color.yellow : Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var utilityMacroTabContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            hackToggleRow(
                title: "Auto-Spam F Nhặt Đồ & Chặt Cây Siêu Tốc (25Hz)",
                subtitle: "Giữ nút F để tự động nhấp phím F 25 lần/giây gom sạch đồ dưới đất",
                isOn: Binding(
                    get: { store.settings.hackAutoSpamFEnabled },
                    set: { store.settings.hackAutoSpamFEnabled = $0; store.saveSettings() }
                )
            )

            Button {
                store.triggerAutoLootVicinitySweep()
            } label: {
                Text("Auto Gom Sạch Đồ Quanh Người Vào Balo (1-Chạm Quét Vicinity)")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Button {
                    store.showVipHackSheet = false
                    store.toggleLockpickPanel()
                } label: {
                    Text("Mở Bot Cậy Khóa Vàng AI 60FPS")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    store.showVipHackSheet = false
                    store.openLootRadar(tab: 0)
                } label: {
                    Text("Mở Radar Dẫn Đường Điểm Loot")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.green, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var adminItemSpawnerTabContent: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Lệnh Hack Server Riêng / Chơi Đơn (Tự động mở Chat T & nạp lệnh #SpawnItem / #Teleport):")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.78))

            // 1. Wallhack Player Locations, GodMode, Immortality & Teleport
            HStack(spacing: 5) {
                adminCmdButton("Hiện Mọi Địch Trên Map", tint: .red) {
                    store.executeScumAdminCommands(
                        ["#ShowOtherPlayerInfo true", "#ShowNameplates true"],
                        label: "Hiện vị trí & tên toàn bộ người chơi"
                    )
                }
                adminCmdButton("Bất Tử Không Chết", tint: .green) {
                    store.executeScumAdminCommands(
                        ["#SetImmortality true", "#SetGodMode true"],
                        label: "Bất tử & Xây nhà không tốn đồ"
                    )
                }
                adminCmdButton("Bay Tới Điểm Loot", tint: .cyan) {
                    store.teleportToPinnedOrNearestLoot()
                }
            }

            Text("Hack Vũ Khí, Đạn, Kính Đêm & Giáp Quân Đội (Rớt ngay dưới chân):")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.yellow)

            HStack(spacing: 5) {
                adminCmdButton("Combo AK-47 + Đạn", tint: .orange) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Weapon_AK47 1", "#SpawnItem Magazine_AK47 3", "#SpawnItem Cal_7_62x39mm_Ammobox 3"],
                        label: "Combo AK-47 + 3 băng + đạn"
                    )
                }
                adminCmdButton("Combo M16A4 + Đạn", tint: .orange) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Weapon_M16A4 1", "#SpawnItem Magazine_M16 3", "#SpawnItem Cal_5_56x45mm_Ammobox 3"],
                        label: "Combo M16A4 + 3 băng + đạn"
                    )
                }
                adminCmdButton("Súng Tỉa SVD + Ngắm", tint: .orange) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Weapon_SVD_Dragunov 1", "#SpawnItem Magazine_SVD_Dragunov 3", "#SpawnItem WeaponScope_POSP 1"],
                        label: "Súng tỉa SVD + Ống ngắm"
                    )
                }
            }

            HStack(spacing: 5) {
                adminCmdButton("Súng Tỉa M82 .50BMG", tint: .red) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Weapon_M82A1_Black 1", "#SpawnItem Magazine_M82A1 3", "#SpawnItem Cal_50BMG_Ammobox 3"],
                        label: "Súng tỉa hạng nặng M82A1"
                    )
                }
                adminCmdButton("Kính Đêm Quân Đội NVG", tint: .green) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Night_Vision_Goggles_01 1"],
                        label: "Kính nhìn đêm NVG"
                    )
                }
                adminCmdButton("Giáp Nặng + Balo To", tint: .mint) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Backpack_02_01 1", "#SpawnItem Bulletproof_Vest_04_01 1", "#SpawnItem Military_Helmet_01_01 1"],
                        label: "Giáp chống đạn + Mũ + Balo Quân sự"
                    )
                }
            }

            Text("Hack Đồ Phá Khóa, Bom C4, Y Tế & Gọi Xe Cộ:")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.cyan)

            HStack(spacing: 5) {
                adminCmdButton("Tua-vít Đỏ + Ghim Vàng", tint: .yellow) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Screwdriver 3", "#SpawnItem Lockpick_Advanced_Item 5"],
                        label: "3 Tua-vít đỏ + 5 Bó ghim cậy khóa"
                    )
                }
                adminCmdButton("3 Quả Bom C4 Phá Base", tint: .red) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem C4 3"],
                        label: "3 quả bom C4 hoàn chỉnh"
                    )
                }
                adminCmdButton("Túi Cứu Thương + Thuốc", tint: .pink) {
                    store.executeScumAdminCommands(
                        ["#SpawnItem Emergency_Bandage_Big 3", "#SpawnItem Antibiotics_01 2", "#SpawnItem Painkillers_01 2"],
                        label: "Bộ băng cấp cứu + Kháng sinh"
                    )
                }
            }

            HStack(spacing: 5) {
                adminCmdButton("Gọi Xe Địa Hình Laika", tint: .cyan) {
                    store.executeScumAdminCommands(
                        ["#SpawnVehicle BPC_Laika"],
                        label: "Xe địa hình Laika"
                    )
                }
                adminCmdButton("Gọi Xe Bán Tải Rager", tint: .cyan) {
                    store.executeScumAdminCommands(
                        ["#SpawnVehicle BPC_Rager"],
                        label: "Xe bán tải Rager"
                    )
                }
                adminCmdButton("Gọi Mô-tô Dirtbike", tint: .cyan) {
                    store.executeScumAdminCommands(
                        ["#SpawnVehicle BPC_Dirtbike"],
                        label: "Mô-tô địa hình Dirtbike"
                    )
                }
            }
        }
    }

    private func adminCmdButton(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 8.5, weight: .heavy))
                .foregroundStyle(.black)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6.5)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func hackToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 8.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.68))
            }
            Spacer(minLength: 4)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(.green)
                .scaleEffect(0.82)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func hackSliderRow(title: String, valueText: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                Text(valueText)
                    .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(.green)
            }
            Slider(value: value, in: range)
                .tint(.red)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - SCUM Building Pre-Loot Scanner & Nearest-Loot 5x5 Sector GPS Navigator

private struct ScumLootRadarOverlay: View {
    @ObservedObject var store: ScumArkHudStore
    @State private var buildingFilter: Int = 0 // 0 = All, 1 = Worth Entering (4-5), 2 = Skip / Situational (1-3)

    private var rankedRoutes: [ScumLootRouteResult] {
        ScumLootIntelligenceDB.nearestPOIs(
            fromGridX: store.playerGridX,
            gridY: store.playerGridY,
            category: store.settings.preferredLootNeed,
            limit: 5
        )
    }

    private var filteredBuildings: [ScumBuildingLootGuide] {
        switch buildingFilter {
        case 1:  return ScumLootIntelligenceDB.buildingGuides.filter { $0.stars >= 4 }
        case 2:  return ScumLootIntelligenceDB.buildingGuides.filter { $0.stars <= 3 }
        default: return ScumLootIntelligenceDB.buildingGuides
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.54)
                .ignoresSafeArea()
                .onTapGesture {
                    store.showLootRadarSheet = false
                    store.refreshGyroState()
                }

            VStack(spacing: 8) {
                // Top Header: Mode Switcher + Quick Game Map (M) + Close
                HStack(spacing: 6) {
                    tabButton(title: "Cần Gì → Chỉ Chỗ Gần Nhất", tag: 0)
                    tabButton(title: "Soi Nhà Trước Khi Vào", tag: 1)

                    Spacer(minLength: 4)

                    Button {
                        switch store.settings.preferredLootNeed {
                        case .policeEarlyGuns, .sniperHunting: store.mapPoiFilter = .policeGuns
                        case .militaryEndgame, .highTierSpecial: store.mapPoiFilter = .military
                        case .medicalMeds: store.mapPoiFilter = .medical
                        case .lockpickTools, .vehiclePartsFuel: store.mapPoiFilter = .toolsVehicles
                        case .traderSafeZone: store.mapPoiFilter = .traders
                        }
                        store.showLootRadarSheet = false
                        store.triggerMapToggle(ignoreDebounce: true)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "map.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("Hiện trên Map (M)")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(Color.cyan, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.showLootRadarSheet = false
                        store.refreshGyroState()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white.opacity(0.80))
                    }
                    .buttonStyle(.plain)
                }

                if store.lootRadarTab == 0 {
                    nearestLootNavigatorBody
                } else {
                    buildingScannerBody
                }
            }
            .padding(10)
            .frame(maxWidth: 590, maxHeight: 344)
            .background(
                Color(red: 0.07, green: 0.09, blue: 0.11).opacity(0.96),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.green.opacity(0.45), lineWidth: 1.0)
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .preferredColorScheme(.dark)
    }

    private func tabButton(title: String, tag: Int) -> some View {
        let active = store.lootRadarTab == tag
        return Button {
            store.lootRadarTab = tag
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .foregroundStyle(active ? .black : .white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(active ? Color.green : Color.white.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Tab 0 — Interactive 5x5 SCUM Sector Grid + Nearest Loot Compass Finder

    private var nearestLootNavigatorBody: some View {
        let routes = rankedRoutes
        let primarySector = routes.first?.poi.sector
        let secondarySectors = Set(routes.dropFirst().map(\.poi.sector))

        return VStack(spacing: 6) {
            needCategorySelectorStrip
            radarHeadingSyncStrip

            HStack(alignment: .top, spacing: 10) {
                sectorGridPanel(primarySector: primarySector, secondarySectors: secondarySectors)
                rankedRoutesScrollList(routes: routes)
            }
        }
    }

    private var radarHeadingSyncStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Text("Mũi tên bạn trên Map(M):")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.cyan)

                radarHeadingChip("B", degrees: 0)
                radarHeadingChip("ĐB", degrees: 45)
                radarHeadingChip("Đ", degrees: 90)
                radarHeadingChip("ĐN", degrees: 135)
                radarHeadingChip("N", degrees: 180)
                radarHeadingChip("TN", degrees: 225)
                radarHeadingChip("T", degrees: 270)
                radarHeadingChip("TB", degrees: 315)
            }
        }
    }

    private func radarHeadingChip(_ label: String, degrees: Double) -> some View {
        let current = Int(store.estimatedHeadingDeg.rounded()) % 360
        let active = store.headingCalibrated && abs(current - Int(degrees)) <= 22
        let fg: Color = active ? .black : .white
        let bg: Color = active ? .green : Color.white.opacity(0.12)

        return Button {
            store.syncPlayerHeading(degrees)
        } label: {
            Text(label)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(fg)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3.5)
                .background(bg, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var needCategorySelectorStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(ScumLootNeedCategory.allCases) { category in
                    needCategoryChip(category)
                }
            }
        }
    }

    private func needCategoryChip(_ category: ScumLootNeedCategory) -> some View {
        let selected = (store.settings.preferredLootNeed == category)
        let fgColor: Color = selected ? .black : .white
        let bgColor: Color = selected ? .yellow : Color.white.opacity(0.11)
        let strokeColor: Color = selected ? .yellow : Color.white.opacity(0.18)

        return Button {
            store.settings.preferredLootNeed = category
            store.saveSettings()
        } label: {
            Text(category.label)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(fgColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(bgColor, in: Capsule())
                .overlay(Capsule().stroke(strokeColor, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func sectorGridPanel(primarySector: String?, secondarySectors: Set<String>) -> some View {
        let primaryPoi = rankedRoutes.first?.poi
        return VStack(spacing: 3) {
            HStack(spacing: 4) {
                Text(store.hasPrecisePlayerPosition ? "Vị trí: \(store.settings.currentMapSector) (chính xác)" : "Ô của bạn: \(store.settings.currentMapSector)")
                    .font(.system(size: 9.5, weight: .heavy))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            HStack(spacing: 2.5) {
                Text("").frame(width: 12)
                ForEach(ScumLootIntelligenceDB.colLabels, id: \.self) { col in
                    Text(col)
                        .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 29)
                }
            }

            VStack(spacing: 3) {
                ForEach(ScumLootIntelligenceDB.rowLabels, id: \.self) { row in
                    sectorGridRow(row: row, primarySector: primarySector, secondarySectors: secondarySectors)
                }
            }
            .overlay {
                sectorRouteVectorOverlay(primaryPoi: primaryPoi)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let gridMinX: CGFloat = 14.5
                        let gridW: CGFloat = 155.0
                        let gridH: CGFloat = 137.0
                        let gx = Double((value.location.x - gridMinX) / gridW) * 5.0
                        let gy = Double(value.location.y / gridH) * 5.0
                        guard gx >= 0 && gx <= 5.0 && gy >= 0 && gy <= 5.0 else { return }
                        store.setPlayerPosition(gridX: gx, gridY: gy, headingDeg: nil, showFeedback: false)
                    }
                    .onEnded { value in
                        let gridMinX: CGFloat = 14.5
                        let gridW: CGFloat = 155.0
                        let gridH: CGFloat = 137.0
                        let gx = Double((value.location.x - gridMinX) / gridW) * 5.0
                        let gy = Double(value.location.y / gridH) * 5.0
                        guard gx >= 0 && gx <= 5.0 && gy >= 0 && gy <= 5.0 else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.setPlayerPosition(gridX: gx, gridY: gy, headingDeg: nil, showFeedback: false)
                    }
            )

            Text("Chạm bất kỳ vị trí nào trên đảo\nChấm xanh: Bạn • Mũi tên vàng: Đích")
                .font(.system(size: 7.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.68))
                .multilineTextAlignment(.center)
                .padding(.top, 2)
        }
        .frame(width: 172)
        .padding(6)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private func gridToCanvasPoint(gx: Double, gy: Double) -> CGPoint {
        let gridMinX: CGFloat = 14.5
        let gridW: CGFloat = 155.0
        let gridH: CGFloat = 137.0
        return CGPoint(
            x: gridMinX + CGFloat(gx / 5.0) * gridW,
            y: CGFloat(gy / 5.0) * gridH
        )
    }

    @ViewBuilder
    private func sectorRouteVectorOverlay(primaryPoi: ScumMapPOI?) -> some View {
        let playerX = store.playerGridX
        let playerY = store.playerGridY
        let preferredNeed = store.settings.preferredLootNeed
        let headingCalibrated = store.headingCalibrated
        let headingDeg = store.estimatedHeadingDeg
        Canvas { context, _ in
            // 1. Plot all SCUM POIs as crisp micro-dots (bright for selected category, faint for others)
            for poi in ScumLootIntelligenceDB.pois {
                let pt = gridToCanvasPoint(gx: poi.gridX, gy: poi.gridY)
                let matchesNeed = poi.categories.contains(preferredNeed)
                let isBest = (poi.id == primaryPoi?.id)
                let r: CGFloat = isBest ? 3.5 : (matchesNeed ? 2.3 : 1.3)
                let color: Color = isBest ? .green : (matchesNeed ? .yellow.opacity(0.92) : .white.opacity(0.28))
                context.fill(
                    Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                    with: .color(color)
                )
            }

            // 2. Exact player position + heading cone
            let start = gridToCanvasPoint(gx: playerX, gy: playerY)
            if headingCalibrated {
                let headRad = (headingDeg - 90.0) * .pi / 180.0
                var cone = Path()
                cone.move(to: start)
                cone.addArc(
                    center: start,
                    radius: 13,
                    startAngle: .radians(headRad - 0.42),
                    endAngle: .radians(headRad + 0.42),
                    clockwise: false
                )
                cone.closeSubpath()
                context.fill(cone, with: .color(.cyan.opacity(0.32)))
            }

            // 3. Direct vector arrow from exact player position -> #1 nearest destination
            if let target = primaryPoi {
                let end = gridToCanvasPoint(gx: target.gridX, gy: target.gridY)
                let dx = end.x - start.x
                let dy = end.y - start.y
                let len = hypot(dx, dy)
                if len > 8 {
                    let ux = dx / len
                    let uy = dy / len
                    let tip = CGPoint(x: end.x - ux * 4.5, y: end.y - uy * 4.5)
                    let tail = CGPoint(x: start.x + ux * 4.5, y: start.y + uy * 4.5)

                    var line = Path()
                    line.move(to: tail)
                    line.addLine(to: tip)
                    context.stroke(line, with: .color(.yellow.opacity(0.95)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

                    let headLen: CGFloat = 6.5
                    let wing: CGFloat = 4.0
                    var head = Path()
                    head.move(to: tip)
                    head.addLine(to: CGPoint(x: tip.x - ux * headLen - uy * wing, y: tip.y - uy * headLen + ux * wing))
                    head.addLine(to: CGPoint(x: tip.x - ux * headLen + uy * wing, y: tip.y - uy * headLen - ux * wing))
                    head.closeSubpath()
                    context.fill(head, with: .color(.yellow))
                }
            }

            // 4. Glowing cyan player pin on top
            context.fill(
                Path(ellipseIn: CGRect(x: start.x - 3.6, y: start.y - 3.6, width: 7.2, height: 7.2)),
                with: .color(.cyan)
            )
            context.stroke(
                Path(ellipseIn: CGRect(x: start.x - 3.6, y: start.y - 3.6, width: 7.2, height: 7.2)),
                with: .color(.white),
                lineWidth: 1.0
            )
        }
        .allowsHitTesting(false)
    }

    private func sectorGridRow(row: String, primarySector: String?, secondarySectors: Set<String>) -> some View {
        HStack(spacing: 2.5) {
            Text(row)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 12)

            ForEach(ScumLootIntelligenceDB.colLabels, id: \.self) { col in
                let code = "\(row)\(col)"
                sectorCellButton(
                    row: row,
                    code: code,
                    isPlayer: code == store.settings.currentMapSector,
                    isBest: code == primarySector,
                    isRunnerUp: secondarySectors.contains(code)
                )
            }
        }
    }

    private func sectorCellButton(
        row: String,
        code: String,
        isPlayer: Bool,
        isBest: Bool,
        isRunnerUp: Bool
    ) -> some View {
        let strokeColor = sectorCellStroke(isPlayer: isPlayer, isBest: isBest, isRunnerUp: isRunnerUp)
        let lineWidth: CGFloat = (isBest || isPlayer) ? 1.5 : 0.8
        let marker = sectorCellMarker(isPlayer: isPlayer, isBest: isBest)

        return ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(sectorCellFill(row: row, isPlayer: isPlayer, isBest: isBest))
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(strokeColor, lineWidth: lineWidth)
            VStack(spacing: 0) {
                Text(code)
                    .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                if !marker.isEmpty {
                    Text(marker)
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .frame(width: 29, height: 25)
    }

    private func sectorCellStroke(isPlayer: Bool, isBest: Bool, isRunnerUp: Bool) -> Color {
        if isBest { return .green }
        if isPlayer { return .cyan }
        if isRunnerUp { return Color.yellow.opacity(0.65) }
        return Color.white.opacity(0.16)
    }

    private func sectorCellMarker(isPlayer: Bool, isBest: Bool) -> String {
        if isPlayer && isBest { return "ĐÂY" }
        if isPlayer { return "BẠN" }
        if isBest { return "ĐÍCH" }
        return ""
    }

    private func sectorCellFill(row: String, isPlayer: Bool, isBest: Bool) -> Color {
        if isPlayer && isBest { return Color.green.opacity(0.62) }
        if isBest { return Color.green.opacity(0.45) }
        if isPlayer { return Color.blue.opacity(0.62) }
        switch row {
        case "D": return Color.cyan.opacity(0.14)
        case "Z": return Color.teal.opacity(0.16)
        default:  return Color.white.opacity(0.08)
        }
    }

    private func rankedRoutesScrollList(routes: [ScumLootRouteResult]) -> some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(routes.indices, id: \.self) { index in
                    routeResultCard(route: routes[index], isFirst: index == 0, rankNumber: index + 1)
                }
            }
        }
    }

    private func routeResultCard(route: ScumLootRouteResult, isFirst: Bool, rankNumber: Int) -> some View {
        let isPinned = (store.pinnedLootWaypoint?.poi.id == route.poi.id)
        let rankLabel = isFirst ? "#1 GẦN NHẤT" : "#\(rankNumber)"
        let rankFg: Color = isFirst ? .black : .white
        let rankBg: Color = isFirst ? .green : Color.white.opacity(0.16)
        let cardBg: Color = isFirst ? Color.green.opacity(0.13) : Color.white.opacity(0.06)
        let cardStroke: Color = isFirst ? Color.green.opacity(0.55) : Color.white.opacity(0.12)
        let navLine = formattedRouteGuidance(route)
        let dangerColor = dangerHintColor(route.poi.dangerHint)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(rankLabel)
                    .font(.system(size: 8.5, weight: .heavy))
                    .foregroundStyle(rankFg)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(rankBg, in: Capsule())

                Text("[\(route.poi.sector)] \(route.poi.name)")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 4)

                pinRouteButton(route: route, isPinned: isPinned)
            }

            Text(navLine)
                .font(.system(size: 9.5, weight: .heavy).monospacedDigit())
                .foregroundStyle(.yellow)

            Text("Có gì: \(route.poi.lootSummary)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))

            Text(route.poi.dangerHint)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(dangerColor)
        }
        .padding(8)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(cardStroke, lineWidth: 0.9))
    }

    private func pinRouteButton(route: ScumLootRouteResult, isPinned: Bool) -> some View {
        let label = isPinned ? "Đã ghim" : "Ghim hướng"
        let fg: Color = isPinned ? .black : .white
        let bg: Color = isPinned ? .yellow : Color.green.opacity(0.45)

        return Button {
            if isPinned {
                store.clearPinnedLootRoute()
            } else {
                store.pinLootRoute(route)
            }
        } label: {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(fg)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(bg, in: Capsule())
                .overlay(Capsule().stroke(Color.green.opacity(0.85), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func formattedRouteGuidance(_ route: ScumLootRouteResult) -> String {
        let distText = ScumLootIntelligenceDB.formattedDistance(route.distanceKm)
        let etaText = ScumLootIntelligenceDB.formattedETA(distanceKm: route.distanceKm, speedMps: store.isDrivingMode ? 16.0 : 5.8)
        if route.distanceKm < 0.25 {
            return "RẤT GẦN TRONG Ô \(route.poi.sector) (\(distText) • \(etaText))"
        }
        if store.headingCalibrated {
            let turn = store.turnGuidance(toward: route.bearingDegrees)
            return "\(turn.text) • \(route.arrowSymbol) \(route.bearingDegrees)° • \(distText) (\(etaText))"
        }
        return "Chạy hướng \(route.compassLabel) (\(route.bearingDegrees)°) • \(distText) (\(etaText))"
    }

    private func dangerHintColor(_ hint: String) -> Color {
        if hint.contains("CÓ ROBOT MECH")
            || hint.contains("ĐÔNG ROBOT MECH")
            || hint.contains("Có Robot Mech")
            || hint.contains("Có Mech")
            || hint.contains("PHÓNG XẠ")
            || hint.contains("phóng xạ")
            || hint.contains("Razor") {
            return .orange
        }
        return .mint
    }

    // MARK: Tab 1 — Building Pre-Loot Scanner (Know What's Inside Before Entering!)

    private var buildingScannerBody: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                filterChip(title: "Tất cả (9)", tag: 0, tint: .white)
                filterChip(title: "Đáng vào ngay (5)", tag: 1, tint: .green)
                filterChip(title: "Nên bỏ qua (4)", tag: 2, tint: .red)

                Spacer(minLength: 4)

                Text("Sát tường bấm Tab quét đồ sát vách!")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(filteredBuildings) { item in
                        buildingGuideCard(item)
                    }
                }
            }
        }
    }

    private func buildingGuideCard(_ item: ScumBuildingLootGuide) -> some View {
        let badgeColor = buildingBadgeColor(stars: item.stars)
        let badgeFg: Color = item.stars >= 4 ? .black : .white
        let badgeBg: Color = item.stars >= 4 ? .green : badgeColor.opacity(0.75)
        let noteColor: Color = item.stars == 1 ? .orange : Color.yellow.opacity(0.92)
        let cardBg: Color = item.stars == 1 ? Color.red.opacity(0.10) : Color.white.opacity(0.06)

        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(item.verdictTag)
                    .font(.system(size: 8.5, weight: .heavy))
                    .foregroundStyle(badgeFg)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(badgeBg, in: Capsule())
            }

            Text("Nhìn từ ngoài: \(item.exteriorCue)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.cyan.opacity(0.95))

            Text("Đồ bên trong: \(item.lootItems)")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))

            buildingCardFooter(item: item, noteColor: noteColor)
        }
        .padding(8)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(badgeColor.opacity(0.42), lineWidth: 0.9))
    }

    private func buildingCardFooter(item: ScumBuildingLootGuide, noteColor: Color) -> some View {
        HStack(spacing: 6) {
            Text("\(item.dangerNote)")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(noteColor)

            Spacer(minLength: 4)

            if item.hasLockedContainers {
                Button {
                    store.showLootRadarSheet = false
                    store.toggleLockpickPanel()
                } label: {
                    Text("Auto Cậy")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.yellow, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if let cat = item.matchingNeedCategory {
                Button {
                    store.settings.preferredLootNeed = cat
                    store.saveSettings()
                    store.lootRadarTab = 0
                } label: {
                    Text("Tìm gần nhất")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.45), in: Capsule())
                        .overlay(Capsule().stroke(Color.green.opacity(0.85), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func buildingBadgeColor(stars: Int) -> Color {
        if stars >= 4 { return .green }
        if stars >= 2 { return .orange }
        return .red
    }

    private func filterChip(title: String, tag: Int, tint: Color) -> some View {
        let active = (buildingFilter == tag)
        return Button {
            buildingFilter = tag
        } label: {
            Text(title)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(active ? .black : .white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(active ? tint : Color.white.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Vietnamese -> English Quick Chat & Direct Typing Modal

private struct ScumQuickChatOverlay: View {
    @ObservedObject var store: ScumArkHudStore
    @State private var draft = ""
    @State private var directInputMode = false
    @State private var autoTranslate = true
    @State private var sending = false

    private let quickPhrases: [(String, String)] = [
        ("Thân thiện!", "Friendly! Don't shoot!"),
        ("Địch gần đây", "Enemy nearby!"),
        ("Cứu tôi!", "Help me!"),
        ("Đợi tôi", "Wait for me!"),
        ("Cần đồ ăn/nước", "Need food and water"),
        ("Đi loot thôi", "Let's loot here")
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { store.showChatSheet = false }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        chatModePill(title: "Chat (Việt→Anh)", selected: !directInputMode) {
                            directInputMode = false
                        }
                        chatModePill(title: "Gõ trực tiếp", selected: directInputMode) {
                            directInputMode = true
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.08), in: Capsule())

                    Button {
                        store.showChatSheet = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                }

                if !directInputMode {
                    HStack {
                        Toggle("Tự dịch tiếng Việt → tiếng Anh", isOn: $autoTranslate)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .tint(.green)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(quickPhrases, id: \.0) { item in
                                Button(item.0) {
                                    store.dispatcher.sendChatMessage(item.1)
                                    store.showToast("Đã gửi: \(item.1)")
                                    store.showChatSheet = false
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(.white)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        directKeyBtn("Xóa") { store.dispatcher.tapKey(.backspace) }
                        directKeyBtn("Xóa hết") { store.dispatcher.clearFocusedInput() }
                        directKeyBtn("↵ Enter") { store.dispatcher.tapKey(.enter) }
                        directKeyBtn("Tab") { store.dispatcher.tapKey(.tab) }
                        directKeyBtn("Esc") { store.dispatcher.tapKey(.escape) }
                    }
                }

                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $draft,
                        prompt: Text(
                            directInputMode
                                ? "Gõ tên server / tài khoản / mật khẩu..."
                                : "Nhập tiếng Việt để gửi vào chat game..."
                        )
                        .foregroundColor(.white.opacity(0.48))
                    )
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .tint(.green)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(0.22), lineWidth: 0.9)
                    )
                    .submitLabel(.send)
                    .onSubmit { sendDraft() }

                    Button {
                        sendDraft()
                    } label: {
                        if sending {
                            ProgressView().tint(.black)
                        } else {
                            Text(directInputMode ? "Điền" : "Gửi")
                                .font(.subheadline.weight(.bold))
                        }
                    }
                    .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.green, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(.black)
                }
            }
            .padding(14)
            .frame(maxWidth: 490)
            .background(
                Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.95),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.green.opacity(0.38), lineWidth: 1))
            .padding(.horizontal, 16)
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private func chatModePill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(selected ? Color.green : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func directKeyBtn(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(.white)
            .buttonStyle(.plain)
    }

    private func sendDraft() {
        let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !sending else { return }

        if directInputMode {
            store.dispatcher.sendDirectText(raw, pressEnter: false)
            store.showToast("Đã nhập: \(raw)")
            draft = ""
            store.showChatSheet = false
            return
        }

        sending = true
        Task {
            let finalMsg = autoTranslate ? await store.translateVietnameseToEnglish(raw) : raw
            await MainActor.run {
                store.dispatcher.sendChatMessage(finalMsg)
                store.showToast("Đã gửi: \(finalMsg)")
                sending = false
                draft = ""
                store.showChatSheet = false
            }
        }
    }
}

// MARK: - HUD Settings & Layout Config Sheet

private struct ScumHudSettingsOverlay: View {
    @ObservedObject var store: ScumArkHudStore
    var stretchToFill: Bool = false
    var isVpnActive: Bool = false
    var onToggleStretchToFill: ((Bool) -> Void)? = nil
    var onReconnectDirect: (() -> Void)? = nil
    var onApplyLowLatencyPreset: (() -> Void)? = nil

    private let tabItems: [(Int, String)] = [
        (0, "Camera ARK"),
        (1, "Điều khiển"),
        (2, "Túi đồ 1:1"),
        (3, "Giao diện"),
        (4, "Khóa & Mạng")
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.58)
                .ignoresSafeArea()
                .onTapGesture {
                    store.saveSettings()
                    store.showSettingsSheet = false
                }

            VStack(spacing: 9) {
                HStack(spacing: 8) {
                    Label("Cài đặt SCUM ARK HUD", systemImage: "gamecontroller.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        store.saveSettings()
                        store.showSettingsSheet = false
                    } label: {
                        Text("Xong")
                            .font(.caption.weight(.heavy))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .background(Color.green, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // 5-Category Quick Pill Bar (zero endless scrolling on landscape iPhone!)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tabItems, id: \.0) { item in
                            let active = store.settingsTab == item.0
                            Button {
                                store.settingsTab = item.0
                            } label: {
                                Text(item.1)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(active ? .black : .white.opacity(0.88))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(
                                        active ? Color.green : Color.white.opacity(0.10),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                ScrollView {
                    VStack(spacing: 9) {
                        switch store.settingsTab {
                        case 0:
                            cameraArkSection
                        case 1:
                            controlsSection
                        case 2:
                            inventoryTouchSection
                        case 3:
                            layoutDisplaySection
                        default:
                            lockpickNetworkSection
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .tint(.green)
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 248)
            }
            .padding(12)
            .frame(maxWidth: 590, maxHeight: 344)
            .background(
                Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.96),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.green.opacity(0.40), lineWidth: 1.0)
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .onChangeCompat(of: store.settings) { _ in
            store.saveSettings()
            store.refreshGyroState()
        }
    }

    // MARK: Tab 0 — ARK Mobile Camera Feel & Gyro

    private var cameraArkSection: some View {
        VStack(spacing: 8) {
            settingsCard {
                Text("Chọn nhanh kiểu xoay camera")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.cyan)
                HStack(spacing: 6) {
                    ForEach(ScumArkControlPreset.allCases) { preset in
                        let selected = isPresetActive(preset)
                        Button {
                            store.applyControlPreset(preset)
                        } label: {
                            VStack(spacing: 2) {
                                Text(preset.title)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(selected ? .black : .white)
                                Text(preset.subtitle)
                                    .font(.system(size: 8.5, weight: .medium))
                                    .foregroundStyle(selected ? .black.opacity(0.78) : .white.opacity(0.68))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                selected ? Color.green : Color.white.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            settingsCard {
                sliderRow("Tốc độ xoay ngang (X)", value: $store.settings.fpsSensitivity, range: 0.5...5.0, format: "%.2fx")
                sliderRow("Tỉ lệ xoay dọc (Y/X • chống chúi đất)", value: $store.settings.verticalLookRatio, range: 0.25...1.00, format: "%.0f%%", multiplier: 100)
                Toggle("Quán tính trượt mượt kiểu ARK Mobile", isOn: $store.settings.arkCameraInertia)
                if store.settings.arkCameraInertia {
                    sliderRow("Độ trượt quán tính ARK", value: $store.settings.arkInertiaStrength, range: 0.2...1.5, format: "%.2fx")
                }
                Toggle("Đảo trục dọc camera (Invert Y)", isOn: $store.settings.invertY)
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Cảm biến nghiêng điện thoại để ngắm (Gyroscope)")
                    HStack(spacing: 4) {
                        ForEach(ScumGyroMode.allCases) { mode in
                            let selected = store.settings.gyroMode == mode
                            Button {
                                store.settings.gyroMode = mode
                            } label: {
                                Text(mode.label)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.green : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                if store.settings.gyroMode != .off {
                    sliderRow("Độ nhạy Gyroscope", value: $store.settings.gyroSensitivity, range: 0.3...2.5, format: "%.2fx")
                }
            }
        }
    }

    // MARK: Tab 1 — Movement & Combat Controls

    private var controlsSection: some View {
        VStack(spacing: 8) {
            settingsCard {
                sliderRow("Vùng chạm Joystick bên trái", value: $store.settings.leftStickZoneWidth, range: 0.25...0.50, format: "%.0f%%", multiplier: 100)
                Toggle("Joystick nổi kiểu ARK (chạm đâu chạy đó bên trái)", isOn: $store.settings.floatingLeftStick)
                Toggle("Đẩy cần tự cuộn chạy nhanh tối đa (Chuẩn SCUM)", isOn: $store.settings.joystickAutoSprint)
            }

            settingsCard {
                sliderRow("Thời gian giữ nút (C→Nằm X / R→Xem đạn)", value: $store.settings.holdActionDelaySec, range: 0.22...0.50, format: "%.2fs")
                Toggle("Ngắm (ADS) dạng bật/tắt 1 chạm (thay vì giữ)", isOn: $store.settings.adsToggleMode)
                Toggle("Nghiêng Q/E dạng bật/tắt 1 chạm", isOn: $store.settings.leanToggleMode)
                Toggle("Chạm nhanh nửa phải để đánh / bắn (kiểu ARK)", isOn: $store.settings.rightTapAttack)
            }
        }
    }

    // MARK: Tab 2 — Inventory & 1:1 Direct Finger Loot

    private var inventoryTouchSection: some View {
        VStack(spacing: 8) {
            settingsCard {
                Toggle("Chạm & Kéo thả đồ trực tiếp bằng tay (1:1)", isOn: $store.settings.directFingerLoot)
                if store.settings.directFingerLoot {
                    sliderRow("Chuẩn tỉ lệ chạm trực tiếp (1:1 / 1.5x)", value: $store.settings.directTouchScale, range: 0.75...1.75, format: "%.2fx")
                }
                Toggle("Tự bật Chạm Tay 1:1 khi mở Túi đồ / Bản đồ", isOn: $store.settings.autoMouseOnTab)
                Toggle("Tự về FPS khi đóng Túi đồ trong game", isOn: $store.settings.autoExitInventoryVision)
            }

            settingsCard {
                sliderRow("Chống rung đầu ngón khi giữ xem súng / mở Menu", value: $store.settings.directHoldDeadzonePt, range: 5.0...16.0, format: "%.1fpt")
                sliderRow("Thời gian giữ mở Menu Chuột Phải", value: $store.settings.directRightClickHoldSec, range: 0.32...0.70, format: "%.2fs")
                sliderRow("Tốc độ chuột Rê (Trackpad dự phòng)", value: $store.settings.mouseSensitivity, range: 0.5...5.0, format: "%.2fx")
            }
        }
    }

    // MARK: Tab 3 — HUD Layout & Display

    private var layoutDisplaySection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    store.showSettingsSheet = false
                    store.overlayMode = .fps
                    store.showExtraDrawer = false
                    store.isEditingLayout = true
                } label: {
                    Label("Kéo sửa vị trí nút", systemImage: "hand.draw.fill")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.cyan.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    store.resetLayoutPositions()
                } label: {
                    Label("Đặt lại vị trí nút", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.orange.opacity(0.30), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            settingsCard {
                Toggle("Giao diện Chạm Tay Tối Giản ARK (6 nút phải + Túi/Map)", isOn: $store.settings.cleanMinimalHud)
                Toggle("Thanh La bàn trượt PUBG khi ghim điểm Loot", isOn: $store.settings.showLootCompassBar)
                Toggle("Full màn hình chừa Tai Thỏ (Chuẩn iPhone 12 Pro)", isOn: $store.settings.notchSafeFullScreen)
                if let onToggleStretchToFill {
                    Toggle("Phóng đầy khung hình video (bỏ viền đen trên/dưới)", isOn: Binding(
                        get: { stretchToFill },
                        set: { onToggleStretchToFill($0) }
                    ))
                }
            }

            settingsCard {
                sliderRow("Độ rõ nút (Mờ / Nổi)", value: $store.settings.hudOpacity, range: 0.15...0.90, format: "%.0f%%", multiplier: 100)
                sliderRow("Kích thước nút", value: $store.settings.buttonScale, range: 0.70...1.20, format: "%.0f%%", multiplier: 100)
                Toggle("Hiện đủ 10 ô Hotbar (1–0 thay vì 1–5)", isOn: $store.settings.fullTenSlotHotbar)
                Toggle("Hiện thêm nút phụ (Ctrl / Alt / H)", isOn: $store.settings.showSecondaryLeftButtons)
            }
        }
    }

    // MARK: Tab 4 — Lockpick, Network & Reset

    private var lockpickNetworkSection: some View {
        VStack(spacing: 8) {
            if onApplyLowLatencyPreset != nil || onReconnectDirect != nil {
                HStack(spacing: 8) {
                    if let onApplyLowLatencyPreset {
                        Button {
                            onApplyLowLatencyPreset()
                            store.showToast("Đã bật 20:9 + Nét + L4S cho iPhone 12 Pro")
                        } label: {
                            Label("Tối ưu iPhone (20:9 + L4S)", systemImage: "sparkles")
                                .font(.caption.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.green.opacity(0.36), in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }

                    if let onReconnectDirect {
                        Button {
                            store.saveSettings()
                            store.showSettingsSheet = false
                            onReconnectDirect()
                        } label: {
                            Label(isVpnActive ? "VPN bật • Nối lại" : "Nối mạng trực tiếp", systemImage: "bolt.horizontal.fill")
                                .font(.caption.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background((isVpnActive ? Color.yellow : Color.blue).opacity(0.36), in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Chế độ Cậy Khóa Vàng (Lockpick)")
                    HStack(spacing: 4) {
                        ForEach(ScumAutoLockpickMode.allCases) { mode in
                            let selected = store.settings.autoLockpickMode == mode
                            Button {
                                store.settings.autoLockpickMode = mode
                            } label: {
                                Text(mode == .aiGoldSolver ? "AI Khóa Vàng" : "Nhấp F + 0.2x")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.green : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }

                sliderRow(
                    "Chuẩn cung xoay 180° khóa",
                    value: Binding(
                        get: { Double(store.settings.lockpickArcMickeys) },
                        set: { store.settings.lockpickArcMickeys = Int(($0 / 20.0).rounded()) * 20 }
                    ),
                    range: 240...960,
                    format: "%.0fpx"
                )
                Toggle("Tự lặp lại nếu gãy kẹp tóc", isOn: $store.settings.autoLockpickRetryLoop)
            }

            Button {
                store.resetAllSettingsToDefaults()
            } label: {
                Label("Khôi phục toàn bộ Cài đặt ARK mặc định", systemImage: "arrow.uturn.backward.circle.fill")
                    .font(.caption.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(0.45), lineWidth: 0.8))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
    }

    private func isPresetActive(_ preset: ScumArkControlPreset) -> Bool {
        switch preset {
        case .arkBalanced:
            return abs(store.settings.fpsSensitivity - 1.65) < 0.05
                && abs(store.settings.verticalLookRatio - 0.56) < 0.03
                && store.settings.arkCameraInertia
        case .fastPvP:
            return abs(store.settings.fpsSensitivity - 2.35) < 0.05
                && abs(store.settings.verticalLookRatio - 0.50) < 0.03
                && store.settings.arkCameraInertia
        case .precisionAim:
            return abs(store.settings.fpsSensitivity - 1.15) < 0.05
                && !store.settings.arkCameraInertia
        }
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            content()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.white.opacity(0.11), lineWidth: 0.8)
        )
    }

    private func sliderRow(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String,
        multiplier: Double = 1.0
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue * multiplier))
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.green)
            }
            Slider(value: value, in: range)
                .tint(.green)
        }
    }
}

/// Pure UIKit press-and-hold surface that participates cleanly in simultaneous multi-touch
/// alongside the trackpad canvas and always releases on interruption or view teardown.
private struct ScumHoldTouchOverlay: UIViewRepresentable {
    let onStateChanged: (Bool) -> Void

    func makeUIView(context: Context) -> ScumHoldTouchView {
        let view = ScumHoldTouchView()
        view.onStateChanged = onStateChanged
        return view
    }

    func updateUIView(_ uiView: ScumHoldTouchView, context: Context) {
        uiView.onStateChanged = onStateChanged
    }

    static func dismantleUIView(_ uiView: ScumHoldTouchView, coordinator: ()) {
        uiView.releaseIfHeld(deferred: true)
    }
}

private final class ScumHoldTouchView: UIView {
    var onStateChanged: (Bool) -> Void = { _ in }
    private var activeTouch: UITouch?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func releaseIfHeld(deferred: Bool = false) {
        if activeTouch != nil {
            activeTouch = nil
            if deferred {
                let callback = onStateChanged
                DispatchQueue.main.async { callback(false) }
            } else {
                onStateChanged(false)
            }
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let touch = touches.first else { return }
        activeTouch = touch
        onStateChanged(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let activeTouch, touches.contains(activeTouch) {
            self.activeTouch = nil
            onStateChanged(false)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let activeTouch, touches.contains(activeTouch) {
            self.activeTouch = nil
            onStateChanged(false)
        }
    }
}

// MARK: - Live USB Loopback Playtest Server (127.0.0.1:48921 via usbmuxd)
// Allows real-time on-phone composite screenshot inspection & live touch playtesting over USB!

@MainActor
final class ScumLiveUsbPlaytestServer {
    private weak var store: ScumArkHudStore?
    private var listener: NWListener?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(store: ScumArkHudStore) {
        self.store = store
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Bind ONLY to the device loopback interface: usbmuxd delivers USB-cable connections to 127.0.0.1,
        // so other devices on the same Wi-Fi/LAN can never reach this playtest bridge.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 48921)
        params.requiredInterfaceType = .loopback
        guard let nw = try? NWListener(using: params) else { return }
        nw.newConnectionHandler = { [weak self] conn in
            Task { @MainActor [weak self] in
                self?.accept(conn)
            }
        }
        nw.start(queue: .main)
        listener = nw
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    static func isLoopbackPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let addr):
            return addr.isLoopback
        case .ipv6(let addr):
            if addr.isLoopback { return true }
            // IPv4-mapped loopback (::ffff:127.x.x.x)
            let raw = addr.rawValue
            if raw.count == 16 {
                let mappedPrefix: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
                return Array(raw.prefix(12)) == mappedPrefix && raw[raw.startIndex + 12] == 127
            }
            return false
        case .name(let name, _):
            return name == "localhost" || name == "127.0.0.1" || name == "::1"
        @unknown default:
            return false
        }
    }

    private func accept(_ conn: NWConnection) {
        // Defense in depth: drop any connection that does not originate from loopback (USB via usbmuxd).
        guard Self.isLoopbackPeer(conn.endpoint) else {
            conn.cancel()
            return
        }
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            Task { @MainActor [weak self] in
                guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                self.handleHTTP(req, on: conn)
            }
        }
    }

    private func handleHTTP(_ raw: String, on conn: NWConnection) {
        let lines = raw.components(separatedBy: "\r\n")
        let first = lines.first ?? ""
        let parts = first.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"
        let bodyStr = raw.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")

        if path.hasPrefix("/screenshot") {
            let png = renderLiveCompositeScreenshotPNG()
            sendResponse(conn, status: "200 OK", contentType: "image/png", body: png)
        } else if path.hasPrefix("/state") {
            let json = buildLiveStateJSON()
            sendResponse(conn, status: "200 OK", contentType: "application/json", body: json)
        } else if method == "POST" && path.hasPrefix("/action") {
            let result = executeLiveAction(jsonBody: bodyStr)
            sendResponse(conn, status: "200 OK", contentType: "application/json", body: result)
        } else {
            sendResponse(conn, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
        }
    }

    private func sendResponse(_ conn: NWConnection, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func buildLiveStateJSON() -> Data {
        guard let store else { return Data("{}".utf8) }
        let canvas = store.liveCanvas
        let hw = ScumHardwareSafeArea.windowInsets(for: canvas)
        let bounds = canvas?.bounds ?? UIScreen.main.bounds
        let leftCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.left : 0
        let rightCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.right : 0
        let activeVideoRect = CGRect(
            x: leftCut,
            y: 0,
            width: max(1, bounds.width - leftCut - rightCut),
            height: bounds.height
        )
        var btnDict: [String: [CGFloat]] = [:]
        if let frames = canvas?.renderedButtonFrames {
            for (k, r) in frames {
                btnDict[k.rawValue] = [r.minX.rounded(), r.minY.rounded(), r.width.rounded(), r.height.rounded()]
            }
        }
        var payload: [String: Any] = [
            "screenWidth": bounds.width,
            "screenHeight": bounds.height,
            "hardwareInsets": ["top": hw.top, "left": hw.left, "bottom": hw.bottom, "right": hw.right],
            "activeVideoRect": [activeVideoRect.minX, activeVideoRect.minY, activeVideoRect.width, activeVideoRect.height],
            "overlayMode": "\(store.overlayMode)",
            "cleanMinimalHud": store.settings.cleanMinimalHud,
            "notchSafeFullScreen": store.settings.notchSafeFullScreen,
            "touchProvisioned": store.sessionTouchProvisioned,
            "pingMs": store.livePingMsProvider(),
            "headingDeg": Int(store.estimatedHeadingDeg.rounded()),
            "headingCalibrated": store.headingCalibrated,
            "visibleButtonCount": btnDict.count,
            "visibleButtons": btnDict,
            "hasDecodedVideoFrame": store.liveFrameSampler.snapshot() != nil,
            "activeHeldKeys": store.dispatcher.activeHeldKeyNames,
            "activeHeldMouseButtons": store.dispatcher.activeHeldMouseButtons,
            "stickActive": canvas?.isStickActive ?? false,
            "directDragActive": canvas?.isDirectDragActive ?? false,
            "activeRoleCount": canvas?.activeTouchRoleCount ?? 0,
            "postInteractLootPromptVisible": store.postInteractLootPromptVisible,
            "isDrivingMode": store.isDrivingMode,
            "showExtraDrawer": store.showExtraDrawer,
            "showLootRadarSheet": store.showLootRadarSheet,
            "showSettingsSheet": store.showSettingsSheet,
            "showChatSheet": store.showChatSheet,
            "showLockpickPanel": store.showLockpickPanel,
            "autoLockpickRunning": store.autoLockpickRunning,
            "autoLockpickMode": "\(store.settings.autoLockpickMode)",
            "autoLockpickStatus": store.autoLockpickStatus,
            "autoLockpickAngleDeg": store.autoLockpickAngleDeg,
            "autoLockpickRotationPct": store.autoLockpickRotationPct,
            "lockpickHoldingF": store.lockpickHoldingF,
            "lockpickVisionSampleCount": store.lockpickVisionSensor.sampleCount,
            "lockpickIdleNoiseFloor": Double(store.lockpickVisionSensor.measureIdleNoiseFloor())
        ]
        for (k, v) in store.liveStreamInfoProvider() { payload[k] = v }
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func renderLiveCompositeScreenshotPNG() -> Data {
        guard let store else { return Data() }
        let canvas = store.liveCanvas
        let win = canvas?.window ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: { !$0.isHidden })
        let size = win?.bounds.size ?? CGSize(width: 844, height: 390)
        let hw = ScumHardwareSafeArea.windowInsets(for: canvas)
        let leftCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.left : 0
        let rightCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.right : 0
        let activeVideoRect = CGRect(
            x: leftCut,
            y: 0,
            width: max(1, size.width - leftCut - rightCut),
            height: size.height
        )

        var videoCG: CGImage?
        if let pb = store.liveFrameSampler.snapshot() {
            let ci = CIImage(cvPixelBuffer: pb)
            videoCG = ciContext.createCGImage(ci, from: ci.extent)
        }

        func findOpaqueRenderViews(in root: UIView?) -> [UIView] {
            guard let root else { return [] }
            var found: [UIView] = []
            let clsName = String(describing: type(of: root))
            if clsName.contains("NativeStreamRenderView") {
                found.append(root)
            }
            for sub in root.subviews {
                found.append(contentsOf: findOpaqueRenderViews(in: sub))
            }
            return found
        }

        let renderViews = findOpaqueRenderViews(in: win)
        let savedWinBg = win?.backgroundColor
        let rootVCView = win?.rootViewController?.view
        let presentedVCView = win?.rootViewController?.presentedViewController?.view
        let savedRootBg = rootVCView?.backgroundColor
        let savedPresBg = presentedVCView?.backgroundColor

        store.isCapturingUsbScreenshot = true
        for rv in renderViews { rv.isHidden = true }
        win?.backgroundColor = .clear
        rootVCView?.backgroundColor = .clear
        presentedVCView?.backgroundColor = .clear
        defer {
            for rv in renderViews { rv.isHidden = false }
            win?.backgroundColor = savedWinBg
            rootVCView?.backgroundColor = savedRootBg
            presentedVCView?.backgroundColor = savedPresBg
            store.isCapturingUsbScreenshot = false
        }

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 2.0
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            if let videoCG {
                UIImage(cgImage: videoCG).draw(in: activeVideoRect)
            }

            if let win {
                win.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }

            // Draw subtle 1pt cyan guide line on exact hardware Notch boundary for visual verification
            ctx.cgContext.setStrokeColor(UIColor.systemCyan.withAlphaComponent(0.85).cgColor)
            ctx.cgContext.setLineWidth(1.0)
            if leftCut > 0 {
                ctx.cgContext.move(to: CGPoint(x: leftCut, y: 0))
                ctx.cgContext.addLine(to: CGPoint(x: leftCut, y: size.height))
                ctx.cgContext.strokePath()
            }
            if rightCut > 0 {
                let rx = size.width - rightCut
                ctx.cgContext.move(to: CGPoint(x: rx, y: 0))
                ctx.cgContext.addLine(to: CGPoint(x: rx, y: size.height))
                ctx.cgContext.strokePath()
            }
        }
        return img.pngData() ?? Data()
    }

    private func screenPoint(forNormalized nx: Double, ny: Double) -> CGPoint {
        guard let store else { return .zero }
        let canvas = store.liveCanvas
        let size = canvas?.bounds.size ?? CGSize(width: 844, height: 390)
        let hw = ScumHardwareSafeArea.windowInsets(for: canvas)
        let leftCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.left : 0
        let rightCut = (store.isEnabled && store.settings.notchSafeFullScreen) ? hw.right : 0
        let activeW = max(1, size.width - leftCut - rightCut)
        return CGPoint(x: leftCut + CGFloat(nx) * activeW, y: CGFloat(ny) * size.height)
    }

    private func executeLiveAction(jsonBody: String) -> Data {
        guard let store,
              let obj = (try? JSONSerialization.jsonObject(with: Data(jsonBody.utf8))) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            return Data("{\"ok\":false,\"err\":\"bad_json\"}".utf8)
        }
        let canvas = store.liveCanvas
        let now = ProcessInfo.processInfo.systemUptime

        switch cmd {
        case "tap":
            let pt: CGPoint
            if let nx = obj["nx"] as? Double, let ny = obj["ny"] as? Double {
                pt = screenPoint(forNormalized: nx, ny: ny)
            } else {
                pt = CGPoint(x: (obj["x"] as? Double) ?? 420, y: (obj["y"] as? Double) ?? 195)
            }
            if store.isInventoryMouseMode {
                canvas?.simulateDirectFingerTap(at: pt, now: now)
            } else if let action = canvas?.hitScumNativeBottomHudZone(at: pt) {
                action()
            } else {
                store.dispatcher.tapMouse(1)
            }

        case "hold_inspect_info":
            let nx = (obj["nx"] as? Double) ?? 0.84
            let ny = (obj["ny"] as? Double) ?? 0.17
            let holdMs = max(250, min(4000, (obj["holdMs"] as? Int) ?? 1200))
            let pt = screenPoint(forNormalized: nx, ny: ny)
            let norm = canvas?.normalizedVideoPoint(for: pt) ?? CGPoint(x: nx, y: ny)
            let px = canvas?.streamPixel(for: pt) ?? .zero
            store.dispatcher.anchorAndTeleportCursor(to: px, normalizedPoint: norm)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak store] in
                store?.dispatcher.pressKey(.ctrl)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04 + Double(holdMs) / 1000.0) { [weak store] in
                store?.dispatcher.releaseKey(.ctrl)
            }

        case "inspect_ctrl_toggle":
            store.toggleInspectDetailsInfo()

        case "double_tap":
            let pt = screenPoint(forNormalized: (obj["nx"] as? Double) ?? 0.35, ny: (obj["ny"] as? Double) ?? 0.25)
            canvas?.simulateDirectFingerTap(at: pt, now: now)
            canvas?.simulateDirectFingerTap(at: pt, now: now + 0.10)

        case "hold_menu":
            let nx = (obj["nx"] as? Double) ?? 0.35
            let ny = (obj["ny"] as? Double) ?? 0.25
            let pt = screenPoint(forNormalized: nx, ny: ny)
            let norm = canvas?.normalizedVideoPoint(for: pt) ?? CGPoint(x: nx, y: ny)
            let px = canvas?.streamPixel(for: pt) ?? .zero
            store.dispatcher.anchorAndTeleportCursor(to: px, normalizedPoint: norm)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak store] in
                store?.dispatcher.tapMouse(3)
            }

        case "drag":
            let start = screenPoint(forNormalized: (obj["fromNx"] as? Double) ?? 0.35, ny: (obj["fromNy"] as? Double) ?? 0.25)
            let end = screenPoint(forNormalized: (obj["toNx"] as? Double) ?? 0.80, ny: (obj["toNy"] as? Double) ?? 0.22)
            let durationMs = (obj["durationMs"] as? Int) ?? 380
            let steps = (obj["steps"] as? Int) ?? (durationMs <= 110 ? 4 : 8)
            canvas?.simulateTimedDirectFingerDrag(from: start, to: end, durationMs: durationMs, steps: steps)

        case "two_finger_scroll":
            let pt = screenPoint(forNormalized: (obj["nx"] as? Double) ?? 0.30, ny: (obj["ny"] as? Double) ?? 0.45)
            let notches = (obj["notches"] as? Int) ?? -4
            canvas?.simulateTwoFingerScroll(at: pt, notches: notches)

        case "rapid_tap_pair":
            let pt1 = screenPoint(forNormalized: (obj["nx1"] as? Double) ?? 0.28, ny: (obj["ny1"] as? Double) ?? 0.28)
            let pt2 = screenPoint(forNormalized: (obj["nx2"] as? Double) ?? 0.56, ny: (obj["ny2"] as? Double) ?? 0.50)
            let gapMs = max(5, min(200, (obj["gapMs"] as? Int) ?? 12))
            canvas?.simulateDirectFingerTap(at: pt1, now: now)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(gapMs) / 1000.0) { [weak canvas] in
                canvas?.simulateDirectFingerTap(at: pt2, now: ProcessInfo.processInfo.systemUptime)
            }

        case "rapid_button_burst":
            // Stress-tests fast human spamming: rapid C -> Jump -> Fire -> R -> Crouch -> sprint+Tab transition
            let interval = Double(max(25, min(150, (obj["intervalMs"] as? Int) ?? 45))) / 1000.0
            let seq: [ScumHudButtonID] = [.crouch, .jump, .fireRight, .reload, .crouch, .jump]
            for (idx, btn) in seq.enumerated() {
                let tDown = Double(idx) * interval * 2.0
                let tUp = tDown + interval
                DispatchQueue.main.asyncAfter(deadline: .now() + tDown) { [weak canvas] in
                    canvas?.simulateButtonDown(btn)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + tUp) { [weak canvas] in
                    canvas?.simulateButtonUp(btn)
                }
            }

        case "sprint_to_tab_race":
            // Reproduces fast multi-touch race: holding sprint joystick + firing while instantly opening Inventory (Tab)!
            let origin = CGPoint(x: 170, y: 280)
            canvas?.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 210))
            canvas?.simulateButtonDown(.fireRight)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak store] in
                store?.triggerInventoryTab(ignoreDebounce: true)
            }

        case "multi_touch_combat":
            // Simultaneous 3-finger combat: Sprint Joystick + Smooth Right-Thumb Look + Fire Burst + Clean Release
            let durMs = max(250, min(1500, (obj["durationMs"] as? Int) ?? 650))
            let origin = CGPoint(x: 170, y: 280)
            canvas?.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 210))
            canvas?.simulateButtonDown(.fireRight)
            for i in 1...6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * (Double(durMs) / 7000.0)) { [weak store] in
                    store?.dispatcher.moveMouse(dx: 28, dy: 0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(durMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.fireRight)
                canvas?.simulateJoystickRelease()
            }

        case "crouch_hold_prone":
            let holdMs = max(320, min(900, (obj["holdMs"] as? Int) ?? 380))
            canvas?.simulateButtonDown(.crouch)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.crouch)
            }

        case "reload_tap":
            canvas?.simulateButtonDown(.reload)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak canvas] in
                canvas?.simulateButtonUp(.reload)
            }

        case "reload_hold_check":
            let holdMs = max(360, min(900, (obj["holdMs"] as? Int) ?? 420))
            canvas?.simulateButtonDown(.reload)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.reload)
            }

        case "ads_hold":
            let holdMs = max(120, min(1500, (obj["holdMs"] as? Int) ?? 450))
            canvas?.simulateButtonDown(.ads)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.ads)
            }

        case "fire_burst":
            let holdMs = max(60, min(1000, (obj["holdMs"] as? Int) ?? 220))
            canvas?.simulateButtonDown(.fireRight)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.fireRight)
            }

        case "interact_hold_radial":
            let holdMs = max(350, min(1200, (obj["holdMs"] as? Int) ?? 550))
            canvas?.simulateButtonDown(.interact)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdMs) / 1000.0) { [weak canvas] in
                canvas?.simulateButtonUp(.interact)
            }

        case "toggle_map":
            store.triggerMapToggle(ignoreDebounce: true)

        case "toggle_driving":
            store.toggleDrivingMode()

        case "toggle_extra_drawer":
            store.showExtraDrawer.toggle()
            if store.showExtraDrawer {
                store.showLockpickPanel = false
                store.showLootRadarSheet = false
            }

        case "open_settings":
            if store.showLockpickPanel || store.autoLockpickRunning {
                store.stopAutoLockpick()
                store.showLockpickPanel = false
            }
            store.showLootRadarSheet = false
            store.showExtraDrawer = false
            store.showChatSheet = false
            store.showSettingsSheet = true

        case "open_chat":
            if store.showLockpickPanel || store.autoLockpickRunning {
                store.stopAutoLockpick()
                store.showLockpickPanel = false
            }
            store.showLootRadarSheet = false
            store.showExtraDrawer = false
            store.showSettingsSheet = false
            store.showChatSheet = true

        case "clear_waypoint":
            store.clearPinnedLootRoute()

        case "lockpick_panel":
            let wantOpen = (obj["open"] as? Bool) ?? !store.showLockpickPanel
            if wantOpen != store.showLockpickPanel {
                store.toggleLockpickPanel()
            }

        case "lockpick_start":
            let modeStr = (obj["mode"] as? String) ?? "ai"
            store.settings.autoLockpickMode = (modeStr == "semi") ? .semiAutoFeatherSniper : .aiGoldSolver
            store.settings.autoLockpickRetryLoop = false
            store.startAutoLockpick()

        case "lockpick_stop":
            store.stopAutoLockpick()

        case "lockpick_manual_turn":
            let holdMs = max(80, min(800, (obj["holdMs"] as? Int) ?? 240))
            let turnDx = (obj["turnDx"] as? Int) ?? 64
            if !store.showLockpickPanel { store.toggleLockpickPanel() }
            canvas?.simulateLockpickSniperDrag(totalDx: turnDx, steps: 6)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak store] in
                store?.setLockpickHold(true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16 + Double(holdMs) / 1000.0) { [weak store] in
                store?.setLockpickHold(false)
            }

        case "joystick":
            let dx = CGFloat((obj["dx"] as? Double) ?? 0)
            let dy = CGFloat((obj["dy"] as? Double) ?? -42)
            let durMs = max(60, (obj["durationMs"] as? Int) ?? 900)
            let origin = CGPoint(x: 170, y: 280)
            canvas?.simulateJoystickDrag(origin: origin, to: CGPoint(x: origin.x + dx, y: origin.y + dy))
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(durMs) / 1000.0) { [weak canvas] in
                canvas?.simulateJoystickRelease()
            }

        case "look":
            let dx = CGFloat((obj["dx"] as? Double) ?? 120)
            let dy = CGFloat((obj["dy"] as? Double) ?? 0)
            store.dispatcher.moveMouse(dx: dx, dy: dy)

        case "ark_swipe_look":
            let dxPts = CGFloat((obj["dxPts"] as? Double) ?? 160)
            let dyPts = CGFloat((obj["dyPts"] as? Double) ?? 0)
            let steps = (obj["steps"] as? Int) ?? 10
            let inertia = (obj["inertia"] as? Bool) ?? true
            canvas?.simulateArkCameraSwipe(dxPts: dxPts, dyPts: dyPts, steps: steps, withInertia: inertia)

        case "interact_f":
            canvas?.simulateButtonDown(.interact)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) { [weak canvas] in
                canvas?.simulateButtonUp(.interact)
            }

        case "open_tab":
            store.triggerInventoryTab(ignoreDebounce: true)

        case "close_tab":
            if store.isInventoryMouseMode {
                store.closeOverlayWithKey(.tab)
            } else {
                store.closeContainerWhileStayingInFps()
            }

        case "return_fps":
            store.returnToFpsWithoutKey()

        case "crouch":
            store.dispatcher.tapKey(.c)

        case "prone":
            store.dispatcher.tapKey(.x)

        case "jump":
            canvas?.simulateButtonDown(.jump)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak canvas] in
                canvas?.simulateButtonUp(.jump)
            }

        case "open_loot_radar":
            let tab = (obj["tab"] as? Int) ?? 0
            store.openLootRadar(tab: tab)

        case "pin_nearest":
            if let first = ScumLootIntelligenceDB.nearestPOIs(
                fromSector: store.settings.currentMapSector,
                category: store.settings.preferredLootNeed
            ).first {
                store.pinLootRoute(first)
            }

        case "sync_heading":
            store.syncPlayerHeading((obj["deg"] as? Double) ?? 0)

        case "close_modals":
            store.showLootRadarSheet = false
            store.showExtraDrawer = false
            store.showChatSheet = false
            store.showSettingsSheet = false
            store.showLockpickPanel = false

        default:
            return Data("{\"ok\":false,\"err\":\"unknown_cmd\"}".utf8)
        }
        return Data("{\"ok\":true,\"cmd\":\"\(cmd)\"}".utf8)
    }
}

#endif
