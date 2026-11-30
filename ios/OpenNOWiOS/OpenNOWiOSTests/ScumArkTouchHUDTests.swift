import CoreMotion
import CoreVideo
import SwiftUI
import UIKit
import XCTest

#if canImport(OpenNOWiOS)
@testable import OpenNOWiOS
#endif

#if os(iOS) && canImport(WebRTC)

private final class RecordingStreamInputSink: NativeStreamInputSink {
    struct Packet {
        let reliable: Bool
        let data: Data
    }

    private let lock = NSLock()
    private var storage: [Packet] = []

    var packets: [Packet] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func reset() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    func sendReliableInput(_ data: Data) {
        lock.lock()
        storage.append(Packet(reliable: true, data: data))
        lock.unlock()
    }

    func sendPartiallyReliableInput(_ data: Data) {
        lock.lock()
        storage.append(Packet(reliable: false, data: data))
        lock.unlock()
    }

    func logInputEvent(_ message: String) {}
}

@MainActor
final class ScumArkTouchHUDTests: XCTestCase {

    private func makeScumCloudGame() -> CloudGame {
        CloudGame(
            id: "37b56bdc-829e-457c-8ec6-3d0accd3b9ec",
            title: "SCUM",
            genre: "Survival",
            platform: "PC",
            icon: "",
            imageUrl: nil,
            launchAppId: "513710",
            launchOptions: [
                GameLaunchOption(
                    storefront: "STEAM",
                    appId: "513710",
                    supportedControls: ["KEYBOARD_AND_MOUSE"]
                )
            ],
            uuid: "37b56bdc-829e-457c-8ec6-3d0accd3b9ec",
            summary: "Open-world survival game SCUM on GeForce NOW.",
            longDescription: nil,
            publisher: "Jagex",
            developer: "Gamepires",
            releaseDate: nil,
            featureLabels: ["KEYBOARD_AND_MOUSE"],
            tags: ["Survival", "Open World"],
            stores: ["STEAM"],
            playType: "MAIN",
            membershipTierLabel: nil,
            catalogSectionId: nil,
            catalogSectionTitle: nil,
            contentRatings: nil
        )
    }

    private func makeBridgeAndSink() -> (NativeStreamInputBridge, RecordingStreamInputSink) {
        let bridge = NativeStreamInputBridge()
        let sink = RecordingStreamInputSink()
        bridge.sink = sink
        bridge.configure(protocolVersion: 2, partiallyReliableGamepadMask: 0)
        return (bridge, sink)
    }

    private func decodePacketType(_ data: Data) -> UInt32? {
        var bytes = [UInt8](data)
        if bytes.first == 0x23, bytes.count >= 10 {
            bytes.removeFirst(9)
            if bytes.first == 0x26, bytes.count >= 5 { bytes.removeFirst(4) }
            if bytes.first == 0x21, bytes.count >= 3 { bytes.removeFirst(3) }
            else if bytes.first == 0x22 { bytes.removeFirst() }
        } else if bytes.first == 0x22 {
            bytes.removeFirst()
        }
        guard bytes.count >= 4 else { return nil }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
    }

    private func decodeKeyEvent(_ data: Data) -> (type: UInt32, vk: UInt16, modifiers: UInt16)? {
        var bytes = [UInt8](data)
        if bytes.first == 0x22 { bytes.removeFirst() }
        guard bytes.count == 18 else { return nil }
        let type = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
        guard type == 3 || type == 4 else { return nil }
        let vk = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let mods = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        return (type, vk, mods)
    }

    private func decodeMouseMoveEvent(_ data: Data) -> (dx: Int16, dy: Int16)? {
        var bytes = [UInt8](data)
        if bytes.first == 0x23, bytes.count >= 10 {
            bytes.removeFirst(9)
            if bytes.first == 0x26, bytes.count >= 5 { bytes.removeFirst(4) }
            if bytes.first == 0x21, bytes.count >= 3 { bytes.removeFirst(3) }
            else if bytes.first == 0x22 { bytes.removeFirst() }
        } else if bytes.first == 0x22 {
            bytes.removeFirst()
        }
        guard bytes.count == 22 else { return nil }
        let type = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
        guard type == 7 else { return nil }
        let dxWord = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let dyWord = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        return (Int16(bitPattern: dxWord), Int16(bitPattern: dyWord))
    }

    private func assertAllPacketsValidForNativeNVST(_ packets: [RecordingStreamInputSink.Packet]) throws {
        XCTAssertFalse(packets.isEmpty, "Expected input packets to be emitted")
        for (idx, packet) in packets.enumerated() {
            let translated = try NativeStreamNVSTInput.translate(
                packet.data,
                timestamp: UInt64(1_000_000 + idx * 16_000),
                sequence: UInt16(idx + 1)
            )
            XCTAssertFalse(translated.isEmpty, "Packet #\(idx) produced empty NVST output")
        }
    }

    // MARK: - 1. Real SCUM GeForce NOW Catalog & Auto-Activation

    func testScumGeForceNOWCatalogAndAutoActivation() {
        let scumGame = makeScumCloudGame()
        XCTAssertFalse(
            NativeTouchSupport.catalogClaimsTouchSupport(scumGame),
            "SCUM on GFN is keyboard+mouse only and must not claim native touchscreen support"
        )

        let (bridge, _) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.isEnabled = false

        // Non-SCUM game should not auto-enable SCUM HUD
        store.configureForSession(gameTitle: "Fortnite", inputBridge: bridge)
        XCTAssertFalse(store.isEnabled)

        // Real SCUM session on GeForce NOW auto-enables SCUM ARK HUD
        store.configureForSession(gameTitle: scumGame.title, inputBridge: bridge)
        XCTAssertTrue(store.isEnabled)
    }

    // MARK: - 2. Full SCUM Wire-Level NVST & WebRTC Gameplay Simulation

    func testScumMovementCombatInventoryChatAndZeroStuckKeys() async throws {
        let (bridge, sink) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.configureForSession(gameTitle: makeScumCloudGame().title, inputBridge: bridge)

        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        canvas.layoutIfNeeded()

        // A. Joystick forward -> W; push outer edge -> W + Shift (Auto-Sprint with hysteresis); drag into lock zone -> Auto-Run locked
        let origin = CGPoint(x: 170, y: 290)
        canvas.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 270)) // Walk forward (W, ~20pt < 66% radius)
        XCTAssertFalse(canvas.isJoystickSprintLatched, "Gentle forward walk must not prematurely latch Sprint")
        canvas.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 255)) // Push past 66% -> Sprint latches (W + Shift)
        XCTAssertTrue(canvas.isJoystickSprintLatched, "Pushing past 66% radius must latch Sprint")
        canvas.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 266)) // Slight thumb wobble (~54% radius > 46%) -> stays latched!
        XCTAssertTrue(canvas.isJoystickSprintLatched, "Slight thumb pullback above 46% must keep Sprint latched (no Shift flicker)")
        canvas.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 276)) // Pull back below 46% -> Sprint releases cleanly
        XCTAssertFalse(canvas.isJoystickSprintLatched, "Pulling below 46% must cleanly release Sprint")
        canvas.simulateJoystickDrag(origin: origin, to: CGPoint(x: 170, y: 185)) // Slide up to Auto-Run Lock pill
        canvas.simulateJoystickRelease()
        XCTAssertTrue(store.autoRunActive, "Sliding up into KHÓA CHẠY pill should lock Auto-Run")
        XCTAssertFalse(canvas.isJoystickSprintLatched)

        // B. Combat controls: Fire + ADS + Lean Q->E toggle + Interact F + Reload R + Speed Scroll + Check Ammo (Shift+R)
        canvas.simulateButtonDown(.fireRight)
        store.dispatcher.moveMouse(dx: 14, dy: -6) // Drag-to-aim while firing
        canvas.simulateButtonUp(.fireRight)

        canvas.simulateButtonDown(.ads)
        canvas.simulateButtonUp(.ads)

        // Lean toggle Q -> E should release Q before pressing E
        store.settings.leanToggleMode = true
        canvas.simulateButtonDown(.leanLeft)
        XCTAssertEqual(store.leanState, .left)
        canvas.simulateButtonDown(.leanRight)
        XCTAssertEqual(store.leanState, .right)

        canvas.simulateButtonDown(.interact)
        canvas.simulateButtonUp(.interact)
        canvas.simulateButtonDown(.speedUp)
        canvas.simulateButtonDown(.speedDown)

        // Combos: Check Ammo (Shift+R) & Clear Jam (Ctrl+R)
        store.dispatcher.tapCombo(modifier: .shift, key: .r)
        store.dispatcher.tapCombo(modifier: .ctrl, key: .r)

        // C. Open Inventory (Tab) -> auto-switches to .inventory Trackpad Mode & clears movement/lean states
        store.settings.autoMouseOnTab = true
        canvas.simulateButtonDown(.inventoryTab)
        canvas.simulateButtonUp(.inventoryTab)
        XCTAssertEqual(store.overlayMode, .inventory)
        XCTAssertTrue(store.isInventoryMouseMode)
        XCTAssertFalse(store.autoRunActive, "Opening inventory must clear Auto-Run so character stops running")
        XCTAssertEqual(store.leanState, .none, "Opening inventory must clear active lean state")

        // Rapid double-tap within debounce window must NOT desync or close immediately
        let packetsBeforeDoubleTap = sink.packets.count
        store.triggerInventoryTab()
        XCTAssertEqual(store.overlayMode, .inventory, "Rapid double-tap on Tab must be debounced")
        XCTAssertEqual(sink.packets.count, packetsBeforeDoubleTap, "Debounced tap must emit zero extra Tab packets")

        // Desync recovery: returnToFpsWithoutKey must exit mouse mode WITHOUT sending Tab
        let packetsBeforeRecovery = sink.packets.count
        store.returnToFpsWithoutKey()
        XCTAssertEqual(store.overlayMode, .fps)
        XCTAssertFalse(store.isInventoryMouseMode)
        XCTAssertEqual(sink.packets.count, packetsBeforeRecovery, "Chỉ về FPS recovery must emit zero Tab keys")

        // Re-open Tab, fast-loot double-click, rotate item (Ctrl+Wheel), drag-drop + right-click + close Tab
        store.triggerInventoryTab(ignoreDebounce: true)
        store.dispatcher.doubleTapMouse(1)
        store.dispatcher.rotateItemInInventory()
        store.setDragDropHold(true)
        store.dispatcher.moveMouse(dx: 28, dy: 12)
        store.setDragDropHold(false)
        store.dispatcher.tapMouse(3)
        store.dispatcher.scrollWheel(notches: -2)
        store.closeOverlayWithKey(.tab)
        XCTAssertEqual(store.overlayMode, .fps)
        XCTAssertFalse(store.isInventoryMouseMode)

        // Health / Medical shortcut (Shift+Q) -> .health mode -> instant return without key
        store.triggerHealthOverlay(ignoreDebounce: true)
        XCTAssertEqual(store.overlayMode, .health)
        XCTAssertTrue(store.isInventoryMouseMode)
        store.returnToFpsWithoutKey()
        XCTAssertEqual(store.overlayMode, .fps)

        // Trackpad acceleration curve: slow move = 1.0x precision, fast swipe = accelerated > 1.8x
        let slowMove = ScumArkTouchCanvasView.acceleratedTrackpadDelta(dx: 2.0, dy: 0, sensitivity: 2.0)
        let fastMove = ScumArkTouchCanvasView.acceleratedTrackpadDelta(dx: 20.0, dy: 0, sensitivity: 2.0)
        XCTAssertEqual(slowMove.x, 4.0, accuracy: 0.01)
        XCTAssertGreaterThan(fastMove.x, 70.0, "Fast flick must accelerate across SCUM inventory screen")

        // D. Direct typing (SCUM server browser) + Chat message (T -> Unicode -> Enter)
        store.dispatcher.sendDirectText("SCUM Official EU #12", pressEnter: true)
        store.dispatcher.sendChatMessage("Friendly! Don't shoot!")

        // Wait for async mouse coalesce & delayed tap releases to flush completely
        try await Task.sleep(nanoseconds: 550_000_000)

        canvas.simulateButtonDown(.mapToggle)
        XCTAssertEqual(store.overlayMode, .fps)
        canvas.simulateButtonUp(.mapToggle)
        XCTAssertEqual(store.overlayMode, .map)
        XCTAssertFalse(store.showLootRadarSheet)
        store.closeOverlayWithKey(.m)
        XCTAssertEqual(store.overlayMode, .fps)

        // Release all and verify balanced keyDown/keyUp counts (ZERO stuck keys!)
        store.releaseAllInputs()
        try await Task.sleep(nanoseconds: 100_000_000)

        let captured = sink.packets
        try assertAllPacketsValidForNativeNVST(captured)

        // Verify keyDown == keyUp balance per virtual key (zero leaked keys)
        var balanceByVK: [UInt16: Int] = [:]
        var mouseBalance: [UInt8: Int] = [:]
        var sawMouseMove = false
        var sawMouseWheel = false
        var sawUnicode = false

        for p in captured {
            if let k = decodeKeyEvent(p.data) {
                balanceByVK[k.vk, default: 0] += (k.type == 3 ? 1 : -1)
            }
            if let type = decodePacketType(p.data) {
                if type == 7 { sawMouseMove = true }
                if type == 10 { sawMouseWheel = true }
                if type == 23 { sawUnicode = true }
                if type == 8 || type == 9 {
                    var bytes = [UInt8](p.data)
                    if bytes.first == 0x22 { bytes.removeFirst() }
                    if bytes.count >= 5 {
                        mouseBalance[bytes[4], default: 0] += (type == 8 ? 1 : -1)
                    }
                }
            }
        }

        XCTAssertTrue(sawMouseMove, "Expected mouse relative move packets")
        XCTAssertTrue(sawMouseWheel, "Expected mouse wheel packets")
        XCTAssertTrue(sawUnicode, "Expected UTF-8 direct/chat text packets")
        XCTAssertNotNil(balanceByVK[0x57], "Expected W key packets")
        XCTAssertNotNil(balanceByVK[0xa0], "Expected Shift key packets")
        XCTAssertNotNil(balanceByVK[0x09], "Expected Tab key packets")
        XCTAssertNotNil(balanceByVK[0x4d], "Expected M key packets from the Map shortcut")
        XCTAssertNotNil(balanceByVK[0x52], "Expected R key packets")
        XCTAssertNotNil(balanceByVK[0x46], "Expected F key packets")

        for (vk, net) in balanceByVK {
            XCTAssertEqual(net, 0, "Stuck key detected for VK 0x\(String(vk, radix: 16)): net=\(net)")
        }
        for (btn, net) in mouseBalance {
            XCTAssertEqual(net, 0, "Stuck mouse button detected for button \(btn): net=\(net)")
        }
    }

    // MARK: - 3. Gyroscope Landscape Flip & Noise Deadzone

    func testGyroOrientationFlipAndDeadzone() {
        let noise = CMRotationRate(x: 0.01, y: -0.02, z: 0.01)
        XCTAssertEqual(
            ScumArkHudStore.gyroDelta(rate: noise, orientation: .landscapeRight, sensitivity: 1.0, invertY: false),
            .zero,
            "Idle sensor jitter below deadzone must produce zero cursor drift"
        )

        let turn = CMRotationRate(x: 0.5, y: 0.3, z: 0)
        let rightDelta = ScumArkHudStore.gyroDelta(rate: turn, orientation: .landscapeRight, sensitivity: 1.0, invertY: false)
        let leftDelta = ScumArkHudStore.gyroDelta(rate: turn, orientation: .landscapeLeft, sensitivity: 1.0, invertY: false)
        XCTAssertEqual(rightDelta.x, -leftDelta.x, accuracy: 0.001, "Flipping landscape 180° must invert gyro yaw")
        XCTAssertEqual(rightDelta.y, -leftDelta.y, accuracy: 0.001, "Flipping landscape 180° must invert gyro pitch")

        let invertedY = ScumArkHudStore.gyroDelta(rate: turn, orientation: .landscapeRight, sensitivity: 1.0, invertY: true)
        XCTAssertEqual(rightDelta.y, -invertedY.y, accuracy: 0.001, "Invert Y setting must flip vertical axis")
    }

    // MARK: - 4. Geometric Safe-Area & Zero-Overlap Audit Across Rotations & Screen Sizes

    func testSafeAreaClearanceAndButtonSpacingAcrossDevicesAndRotations() {
        let store = ScumArkHudStore()
        store.isEnabled = true
        store.settings = ScumArkSettings() // default factory layout
        store.settings.showSecondaryLeftButtons = true // audit ALL buttons including optional secondary cluster

        let profiles: [(name: String, size: CGSize, insets: UIEdgeInsets)] = [
            ("iPhone12Pro-LandscapeLeft", CGSize(width: 844, height: 390), UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 0)),
            ("iPhone12Pro-LandscapeRight", CGSize(width: 844, height: 390), UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 47)),
            ("iPhone16Pro-LandscapeLeft", CGSize(width: 874, height: 402), UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 0)),
            ("iPhone16Pro-LandscapeRight", CGSize(width: 874, height: 402), UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 62)),
            ("iPhoneSE-Landscape", CGSize(width: 667, height: 375), UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        ]

        var reportLines: [String] = []
        for profile in profiles {
            let canvas = ScumArkTouchCanvasView(store: store)
            canvas.frame = CGRect(origin: .zero, size: profile.size)
            canvas.testOverrideSafeAreaInsets = profile.insets
            canvas.layoutIfNeeded()

            let safe = canvas.renderedSafeLayoutRect
            let frames = canvas.renderedButtonFrames
            XCTAssertEqual(frames.count, ScumHudButtonID.allCases.count, "\(profile.name): all buttons should render")

            // Check no button clips outside physical screen bounds or into Dynamic Island
            for (id, frame) in frames {
                XCTAssertGreaterThanOrEqual(frame.minX, profile.insets.left - 2,
                    "\(profile.name): \(id.rawValue) overlaps left Dynamic Island/Notch (minX=\(frame.minX), inset=\(profile.insets.left))")
                XCTAssertLessThanOrEqual(frame.maxX, profile.size.width - profile.insets.right + 2,
                    "\(profile.name): \(id.rawValue) overlaps right Dynamic Island/Notch (maxX=\(frame.maxX))")
                XCTAssertGreaterThanOrEqual(frame.minY, 0, "\(profile.name): \(id.rawValue) clips top")
                XCTAssertLessThanOrEqual(frame.maxY, profile.size.height, "\(profile.name): \(id.rawValue) clips bottom")
            }

            // Check pairwise overlap between FPS buttons
            let ids = Array(frames.keys).sorted { $0.rawValue < $1.rawValue }
            var overlaps: [String] = []
            for i in 0..<ids.count {
                for j in (i + 1)..<ids.count {
                    let a = frames[ids[i]]!
                    let b = frames[ids[j]]!
                    let inter = a.intersection(b)
                    if !inter.isNull && inter.width > 4 && inter.height > 4 {
                        overlaps.append("\(ids[i].rawValue)<->\(ids[j].rawValue) (\(Int(inter.width))x\(Int(inter.height)))")
                    }
                }
            }
            reportLines.append("\(profile.name) safe=\(safe) overlaps=\(overlaps.isEmpty ? "NONE" : overlaps.joined(separator: ", "))")
            XCTAssertTrue(overlaps.isEmpty, "\(profile.name) button overlaps detected: \(overlaps.joined(separator: ", "))")

            let originalScale = store.settings.buttonScale
            for scale in [0.70, 0.88, 1.20] {
                store.settings.buttonScale = scale
                canvas.syncFromStore()
                let scaledFrames = canvas.renderedButtonFrames
                guard let inventory = scaledFrames[.inventoryTab], let map = scaledFrames[.mapToggle] else {
                    XCTFail("\(profile.name): both bottom-left shortcuts must be visible")
                    continue
                }
                XCTAssertLessThan(inventory.maxX, map.minX)
                XCTAssertLessThan(map.maxX, safe.midX)
                XCTAssertEqual(inventory.midY, map.midY, accuracy: 0.5)

                for frame in [inventory, map] {
                    XCTAssertTrue(safe.contains(frame))
                    XCTAssertLessThan(safe.maxY - frame.maxY, 10)
                    let stick = canvas.renderedStickFrame
                    let distance = hypot(frame.midX - stick.midX, frame.midY - stick.midY)
                    XCTAssertGreaterThanOrEqual(distance, (frame.width + stick.width) / 2)
                    XCTAssertFalse(canvas.renderedHotbarFrames.contains { $0.intersects(frame) })
                }
            }
            store.settings.buttonScale = originalScale

            // Also audit Vehicle Driving Mode buttons on the exact same screen & notch profile
            store.isDrivingMode = true
            canvas.syncFromStore()
            let drvFrames = canvas.renderedDrivingButtonFrames
            XCTAssertEqual(drvFrames.count, ScumDrivingButtonID.allCases.count, "\(profile.name): all driving buttons should render")
            for (id, frame) in drvFrames {
                XCTAssertGreaterThanOrEqual(frame.minX, profile.insets.left - 2, "\(profile.name): driving \(id.rawValue) overlaps left notch")
                XCTAssertLessThanOrEqual(frame.maxX, profile.size.width - profile.insets.right + 2, "\(profile.name): driving \(id.rawValue) overlaps right notch")
            }
            let drvIDs = Array(drvFrames.keys).sorted { $0.rawValue < $1.rawValue }
            var drvOverlaps: [String] = []
            for i in 0..<drvIDs.count {
                for j in (i + 1)..<drvIDs.count {
                    let inter = drvFrames[drvIDs[i]]!.intersection(drvFrames[drvIDs[j]]!)
                    if !inter.isNull && inter.width > 4 && inter.height > 4 {
                        drvOverlaps.append("\(drvIDs[i].rawValue)<->\(drvIDs[j].rawValue)")
                    }
                }
            }
            XCTAssertTrue(drvOverlaps.isEmpty, "\(profile.name) driving button overlaps detected: \(drvOverlaps.joined(separator: ", "))")
            store.isDrivingMode = false
            canvas.syncFromStore()
        }

        print("SCUM_LAYOUT_AUDIT:\n" + reportLines.joined(separator: "\n"))
    }

    // MARK: - 4B. Direct 1:1 Finger Drag-and-Drop, Lockpicking & Vehicle Driving End-to-End Test

    func testDirectFingerDragAndDropLockpickAndDrivingModeZeroStuckInputs() async throws {
        let (bridge, sink) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.settings = ScumArkSettings()
        XCTAssertTrue(store.settings.directFingerLoot, "Direct 1:1 finger loot must be enabled by default")
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)
        store.overlayMode = .inventory

        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.geometryProvider = {
            NativeStreamTouchGeometry(
                streamSize: CGSize(width: 1600, height: 720),
                stretchToFill: true
            )
        }
        canvas.layoutIfNeeded()

        // 1. Direct 1:1 Finger Drag from VICINITY (180, 195) -> BACKPACK (520, 260)
        sink.reset()
        canvas.simulateDirectFingerDrag(
            from: CGPoint(x: 180, y: 195),
            through: [CGPoint(x: 350, y: 220)],
            to: CGPoint(x: 520, y: 260)
        )

        let dragPackets = sink.packets
        try assertAllPacketsValidForNativeNVST(dragPackets)
        XCTAssertTrue(dragPackets.allSatisfy(\.reliable), "Direct 1:1 finger drag packets must all travel over the reliable channel")

        let moveDeltas = dragPackets.compactMap { decodeMouseMoveEvent($0.data) }
        XCTAssertFalse(moveDeltas.contains(where: { $0.dx == -4096 || $0.dy == -4096 }), "Normalized direct drag must NEVER emit (-4096, -4096) slams that throw 3D FPS cameras")
        let absPackets = dragPackets.filter { decodePacketType($0.data) == 5 }
        XCTAssertGreaterThanOrEqual(absPackets.count, 3, "Direct 1:1 finger drag must emit RI type 5 absolute cursor coordinates")

        let startStreamX = Int((180.0 / 844.0 * 1600.0).rounded()) // 341
        let startStreamY = Int((195.0 / 390.0 * 720.0).rounded())  // 360
        let totalDx = moveDeltas.reduce(0) { $0 + Int($1.dx) }
        let totalDy = moveDeltas.reduce(0) { $0 + Int($1.dy) }
        let expectedX = Int((520.0 / 844.0 * 1600.0).rounded()) // 986
        let expectedY = Int((260.0 / 390.0 * 720.0).rounded())  // 480
        XCTAssertEqual(startStreamX + totalDx, expectedX, "1:1 finger drag must land on exact target stream X pixel")
        XCTAssertEqual(startStreamY + totalDy, expectedY, "1:1 finger drag must land on exact target stream Y pixel")

        // 2. Direct Finger Double-Tap Fast-Loot: uses pure RI type 5 on 1st tap (zero -4096 slam!) and stays parked on 2nd tap
        sink.reset()
        canvas.simulateDirectFingerTap(at: CGPoint(x: 210, y: 180), now: 100.0)
        let afterFirstTapMoves = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        XCTAssertTrue(afterFirstTapMoves.isEmpty, "Pure RI type 5 direct tap must emit ZERO relative -4096 mouse slams")
        XCTAssertEqual(sink.packets.filter { decodePacketType($0.data) == 5 }.count, 1)

        let countBeforeSecondTap = sink.packets.count
        canvas.simulateDirectFingerTap(at: CGPoint(x: 212, y: 181), now: 100.16)
        let secondTapMoves = sink.packets.dropFirst(countBeforeSecondTap).compactMap { decodeMouseMoveEvent($0.data) }
        XCTAssertTrue(secondTapMoves.isEmpty, "Rapid 2nd tap must keep cursor parked inside Windows SM_CXDOUBLECLK box without corner bounce")

        // 3. SCUM Lockpicking hold F + 1-tap Drag-Lock toggle
        store.setLockpickHold(true)
        XCTAssertTrue(store.lockpickHoldingF)
        store.setLockpickHold(false)
        XCTAssertFalse(store.lockpickHoldingF)

        store.toggleDragLock()
        XCTAssertTrue(store.dragLockActive)
        store.toggleDragLock()
        XCTAssertFalse(store.dragLockActive)

        // 4. Vehicle Driving Mode (Gas W + Steer Left A + Handbrake Space + Horn LMB + Headlights L + Exit F)
        store.toggleDrivingMode()
        XCTAssertTrue(store.isDrivingMode)
        XCTAssertEqual(store.overlayMode, .fps)
        canvas.syncFromStore()

        canvas.simulateDrivingButtonDown(.gas)
        canvas.simulateDrivingButtonDown(.steerLeft)
        canvas.simulateDrivingButtonDown(.handbrake)
        canvas.simulateDrivingButtonDown(.horn)
        canvas.simulateDrivingButtonDown(.headlights)
        canvas.simulateDrivingButtonUp(.horn)
        canvas.simulateDrivingButtonUp(.handbrake)
        canvas.simulateDrivingButtonUp(.steerLeft)
        canvas.simulateDrivingButtonUp(.gas)
        canvas.simulateDrivingButtonDown(.exitVehicle)
        XCTAssertFalse(store.isDrivingMode, "Tapping Xuống (F) must automatically return HUD to Foot FPS mode")

        try await Task.sleep(nanoseconds: 250_000_000)
        store.releaseAllInputs()
        try await Task.sleep(nanoseconds: 60_000_000)

        let allPackets = sink.packets
        try assertAllPacketsValidForNativeNVST(allPackets)

        var keyBalance: [UInt16: Int] = [:]
        var mouseBalance: [UInt8: Int] = [:]
        for p in allPackets {
            if let k = decodeKeyEvent(p.data) {
                keyBalance[k.vk, default: 0] += (k.type == 3 ? 1 : -1)
            }
            if let type = decodePacketType(p.data), type == 8 || type == 9 {
                var bytes = [UInt8](p.data)
                if bytes.first == 0x22 { bytes.removeFirst() }
                if bytes.count >= 5 {
                    mouseBalance[bytes[4], default: 0] += (type == 8 ? 1 : -1)
                }
            }
        }
        for (vk, net) in keyBalance {
            XCTAssertEqual(net, 0, "Stuck key VK 0x\(String(vk, radix: 16)) net=\(net)")
        }
        for (btn, net) in mouseBalance {
            XCTAssertEqual(net, 0, "Stuck mouse button \(btn) net=\(net)")
        }
    }

    // MARK: - 4C. Autonomous Full SCUM Survival Gameplay Playtest (UE4 Slate + 1080p-over-720p + Fast Flick)

    func testAutonomousFullScumSurvivalGameplaySessionPlaytest() async throws {
        // Stateful Unreal Engine 4 (SCUM) server simulator that consumes real wire packets
        // and enforces strict Win32 SM_CXDOUBLECLK (4px) and UE4 Slate NativeOnDragDetected rules.
        final class ScumVirtualUE4Server {
            struct GridItem {
                let id: String
                var rect: CGRect
                var isThreeByOne: Bool = false
                var rotatedVertical: Bool = false
            }

            let desktopSize = CGSize(width: 1920, height: 1080)
            var cursor = CGPoint(x: 960, y: 540)
            var heldKeys: Set<UInt16> = []
            var lmbDown = false
            var rmbDown = false
            var mouseDownOrigin: CGPoint = .zero
            var pressedItemId: String?
            var activeDraggedItem: GridItem?
            var lastClickPoint: CGPoint = CGPoint(x: -999, y: -999)
            var clickStreak = 0

            var vicinityItems: [String: GridItem] = [
                // Tiny 38x38px 1x1 Bobby Pin in VICINITY (catches fast-swipe hover-skip bugs!)
                "bobby_pin": GridItem(id: "bobby_pin", rect: CGRect(x: 260, y: 300, width: 38, height: 38)),
                // 3x1 Horizontal AK-47 Rifle that MUST be rotated 90° (Ctrl+Wheel) to fit narrow 1x3 Backpack slot
                "ak47": GridItem(id: "ak47", rect: CGRect(x: 240, y: 420, width: 126, height: 42), isThreeByOne: true),
                // 1x1 Painkillers for Double-Tap Fast-Loot test
                "painkillers": GridItem(id: "painkillers", rect: CGRect(x: 260, y: 520, width: 40, height: 40))
            ]
            let backpackSlotForPin = CGRect(x: 920, y: 320, width: 80, height: 80)
            let narrowVerticalRifleSlot = CGRect(x: 1060, y: 360, width: 56, height: 150)
            let bleedingWoundRect = CGRect(x: 520, y: 380, width: 52, height: 52)

            var lootedIntoBackpack: Set<String> = []
            var medicalPanelOpen = false
            var woundContextMenuOpened = false
            var takeIntoHandsPopupRect: CGRect?
            var itemTakenIntoHands: String?
            var absolutePacketsReceived: Int = 0
            var simulateHostEPPDistortion = false
            var screwdriverAngle: Double = 0
            var lockOpened = false
            var carDistanceDriven: Int = 0

            private func checkUE4DragThreshold() {
                if lmbDown, activeDraggedItem == nil, let pid = pressedItemId, let item = vicinityItems[pid] {
                    let dist = hypot(cursor.x - mouseDownOrigin.x, cursor.y - mouseDownOrigin.y)
                    if dist >= 5.0 {
                        if item.rect.insetBy(dx: -6, dy: -6).contains(cursor) {
                            activeDraggedItem = item
                        } else {
                            // Fast-flick bug: jumped straight off the tiny 1x1 slot without priming drag!
                            pressedItemId = nil
                        }
                    }
                }
            }

            func consume(_ data: Data) {
                var bytes = [UInt8](data)
                if bytes.first == 0x22 { bytes.removeFirst() }
                guard bytes.count >= 4 else { return }
                let type = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }

                switch type {
                case 3, 4: // KeyDown / KeyUp
                    guard bytes.count == 18 else { return }
                    let vk = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                    if type == 3 {
                        heldKeys.insert(vk)
                        // Shift (0xA0) + Q (0x51) -> Medical screen
                        if heldKeys.contains(0xa0) && vk == 0x51 {
                            medicalPanelOpen = true
                        }
                        if heldKeys.contains(0x57) { // W gas
                            carDistanceDriven += 10
                        }
                    } else {
                        heldKeys.remove(vk)
                    }

                case 5: // MouseAbsolute (26-byte Geronimo 0x0800 MOUSEEVENTF_ABSOLUTE — immune to Windows EPP & 720p/1080p mismatch!)
                    guard bytes.count == 26 || bytes.count == 22 else { return }
                    let cx = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                    let cy = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
                    let flags = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
                    let vw = max(UInt16(1), UInt16(bytes[10]) << 8 | UInt16(bytes[11]))
                    let vh = max(UInt16(1), UInt16(bytes[12]) << 8 | UInt16(bytes[13]))
                    if (flags & 0x0800) != 0 {
                        absolutePacketsReceived += 1
                        cursor.x = min(max((CGFloat(cx) / CGFloat(vw)) * desktopSize.width, 0), desktopSize.width)
                        cursor.y = min(max((CGFloat(cy) / CGFloat(vh)) * desktopSize.height, 0), desktopSize.height)
                        checkUE4DragThreshold()
                    }

                case 7: // MouseRelative
                    guard bytes.count == 22 else { return }
                    let rawDx = CGFloat(Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5])))
                    let rawDy = CGFloat(Int16(bitPattern: UInt16(bytes[6]) << 8 | UInt16(bytes[7])))
                    let eppGain: CGFloat = (simulateHostEPPDistortion && hypot(rawDx, rawDy) > 25) ? 1.75 : 1.0
                    let dx = rawDx * eppGain
                    let dy = rawDy * eppGain
                    cursor.x = min(max(cursor.x + dx, 0), desktopSize.width)
                    cursor.y = min(max(cursor.y + dy, 0), desktopSize.height)

                    if heldKeys.contains(0x46) { // Holding F during lockpicking
                        screwdriverAngle += Double(rawDx) * 0.25
                        if screwdriverAngle >= 20 { lockOpened = true }
                    }

                    checkUE4DragThreshold()

                case 8: // MouseButtonDown
                    guard bytes.count >= 5 else { return }
                    let btn = bytes[4]
                    if btn == 1 {
                        lmbDown = true
                        mouseDownOrigin = cursor
                        if let popup = takeIntoHandsPopupRect, popup.contains(cursor) {
                            itemTakenIntoHands = "take_into_hands_ok"
                            takeIntoHandsPopupRect = nil
                        }
                        pressedItemId = vicinityItems.values.first(where: { $0.rect.contains(cursor) })?.id
                    } else if btn == 3 {
                        rmbDown = true
                        if medicalPanelOpen && bleedingWoundRect.contains(cursor) {
                            woundContextMenuOpened = true
                        }
                        if let item = vicinityItems.values.first(where: { $0.rect.contains(cursor) }) {
                            // SCUM spawns "Take into hands" context row right below/beside right-clicked item
                            takeIntoHandsPopupRect = CGRect(x: item.rect.minX + 12, y: item.rect.maxY + 8, width: 130, height: 26)
                        }
                    }

                case 9: // MouseButtonUp
                    guard bytes.count >= 5 else { return }
                    let btn = bytes[4]
                    if btn == 1 {
                        lmbDown = false
                        if let dragged = activeDraggedItem {
                            if dragged.id == "bobby_pin" && backpackSlotForPin.contains(cursor) {
                                vicinityItems.removeValue(forKey: dragged.id)
                                lootedIntoBackpack.insert(dragged.id)
                            } else if dragged.id == "ak47" && narrowVerticalRifleSlot.contains(cursor) && dragged.rotatedVertical {
                                vicinityItems.removeValue(forKey: dragged.id)
                                lootedIntoBackpack.insert(dragged.id)
                            }
                        } else if hypot(cursor.x - mouseDownOrigin.x, cursor.y - mouseDownOrigin.y) <= 4.0 {
                            // Click / Double-Click check (Win32 SM_CXDOUBLECLK = 4px)
                            if hypot(cursor.x - lastClickPoint.x, cursor.y - lastClickPoint.y) <= 4.0 {
                                clickStreak += 1
                            } else {
                                clickStreak = 1
                            }
                            lastClickPoint = cursor
                            if clickStreak >= 2,
                               let item = vicinityItems.values.first(where: { $0.rect.contains(cursor) }) {
                                vicinityItems.removeValue(forKey: item.id)
                                lootedIntoBackpack.insert(item.id)
                                clickStreak = 0
                            }
                        }
                        pressedItemId = nil
                        activeDraggedItem = nil
                    } else if btn == 3 {
                        rmbDown = false
                    }

                case 10: // MouseWheel
                    guard bytes.count == 22 else { return }
                    let wheel = Int16(bitPattern: UInt16(bytes[6]) << 8 | UInt16(bytes[7]))
                    if wheel != 0, activeDraggedItem != nil, heldKeys.contains(0xa2) { // Ctrl + Wheel rotates item 90°!
                        activeDraggedItem?.rotatedVertical.toggle()
                    }

                default:
                    break
                }
            }
        }

        let server = ScumVirtualUE4Server()
        let (bridge, sink) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.settings = ScumArkSettings()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)

        // Simulate real iPhone 12 Pro (844x390) displaying a 16:9 1280x720 WebRTC stream (693.3x390 pillarboxed,
        // matching the user's real live iPhone log!) while SCUM on Steam renders at 1920x1080 (1.5x desktop ratio)!
        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.geometryProvider = {
            NativeStreamTouchGeometry(
                streamSize: CGSize(width: 1280, height: 720),
                stretchToFill: false // Pillarboxed 693.3x390 inside 844x390!
            )
        }
        canvas.layoutIfNeeded()

        // Helper converting 1920x1080 SCUM game coordinates -> physical finger touch point on 844x390 iPhone 12 Pro
        let videoWidth: CGFloat = 390.0 * (1280.0 / 720.0) // 693.333pt
        let pillarboxX: CGFloat = (844.0 - videoWidth) / 2.0 // 75.333pt
        func fingerPoint(forDesktop pt: CGPoint) -> CGPoint {
            CGPoint(
                x: pillarboxX + (pt.x / 1920.0) * videoWidth,
                y: (pt.y / 1080.0) * 390.0
            )
        }

        // User taps 1-tap scale button once: 1.0x -> 1.50x (1080p game over 720p stream!)
        store.cycleDirectTouchScale()
        XCTAssertEqual(store.settings.directTouchScale, 1.50, accuracy: 0.001)
        store.overlayMode = .inventory
        canvas.syncFromStore()

        // MISSION 1: Lightning-fast 1-step finger flick of tiny 38x38px Bobby Pin -> Backpack!
        // Without the 8px UE4 drag-priming nudge, jumping straight from (279,319) to (960,360) fails UE4 pickup!
        sink.reset()
        canvas.simulateDirectFingerDrag(
            from: fingerPoint(forDesktop: CGPoint(x: 279, y: 319)),
            through: [], // ZERO intermediate waypoints — single brutal flick!
            to: fingerPoint(forDesktop: CGPoint(x: 960, y: 360))
        )
        for p in sink.packets { server.consume(p.data) }
        XCTAssertTrue(
            server.lootedIntoBackpack.contains("bobby_pin"),
            "Fast 1-frame finger flick must reliably pick up tiny 1x1 Bobby Pin and drop into Backpack"
        )

        // MISSION 2: Drag horizontal 3x1 AK-47, tap Rotate 90° (Ctrl+Wheel) mid-drag, drop into vertical 1x3 slot!
        sink.reset()
        let akStart = fingerPoint(forDesktop: CGPoint(x: 300, y: 440))
        let akSlot = fingerPoint(forDesktop: CGPoint(x: 1088, y: 430))
        let startPx = canvas.streamPixel(for: akStart)
        store.dispatcher.anchorAndTeleportCursor(to: startPx)
        store.dispatcher.pressMouse(1)
        store.dispatcher.sendRawMouseDelta(dx: 8, dy: 0) // UE4 drag detect
        store.dispatcher.rotateItemInInventory()         // Left thumb taps ↻ Xoay 90° while right finger holds AK-47!
        try await Task.sleep(nanoseconds: 100_000_000)
        let endPx = canvas.streamPixel(for: akSlot)
        store.dispatcher.sendRawMouseDelta(
            dx: Int(endPx.x.rounded()) - (Int(startPx.x.rounded()) + 8),
            dy: Int(endPx.y.rounded()) - Int(startPx.y.rounded())
        )
        store.dispatcher.releaseMouse(1)
        for p in sink.packets { server.consume(p.data) }
        XCTAssertTrue(
            server.lootedIntoBackpack.contains("ak47"),
            "Mid-drag 90° rotation (Ctrl+Wheel) must rotate 3x1 AK-47 into vertical 1x3 Backpack slot"
        )

        // MISSION 3: Direct Double-Tap on Painkillers -> Instant Fast-Loot within 4px SM_CXDOUBLECLK!
        sink.reset()
        let painPt = fingerPoint(forDesktop: CGPoint(x: 280, y: 540))
        canvas.simulateDirectFingerTap(at: painPt, now: 200.0)
        canvas.simulateDirectFingerTap(at: CGPoint(x: painPt.x + 2, y: painPt.y + 1), now: 200.15)
        try await Task.sleep(nanoseconds: 220_000_000)
        for p in sink.packets { server.consume(p.data) }
        XCTAssertTrue(
            server.lootedIntoBackpack.contains("painkillers"),
            "Double-tap on item must stay inside Win32 4px SM_CXDOUBLECLK box and fast-loot Painkillers"
        )

        // MISSION 4: Open Medical (Shift+Q) & Right-Click Bleeding Wound to Patch/Treat!
        sink.reset()
        store.triggerHealthOverlay(ignoreDebounce: true)
        try await Task.sleep(nanoseconds: 130_000_000)
        let woundPt = fingerPoint(forDesktop: CGPoint(x: 546, y: 406))
        store.dispatcher.anchorAndTeleportCursor(to: canvas.streamPixel(for: woundPt))
        store.dispatcher.tapMouse(3) // 0.42s hold / 2-finger tap / Phải-Sửa button
        try await Task.sleep(nanoseconds: 90_000_000)
        for p in sink.packets { server.consume(p.data) }
        XCTAssertTrue(server.medicalPanelOpen, "Máu button must open SCUM Medical tab via Shift+Q")
        XCTAssertTrue(server.woundContextMenuOpened, "Right-click on bleeding wound must open SCUM Patch/Treat menu")

        // MISSION 5: SCUM Lockpicking (Hold F with left thumb + turn screwdriver with right hand)
        sink.reset()
        store.setLockpickHold(true)
        store.dispatcher.sendRawMouseDelta(dx: 95, dy: 0)
        store.setLockpickHold(false)
        for p in sink.packets { server.consume(p.data) }
        XCTAssertTrue(server.lockOpened, "Holding Giữ F while turning screwdriver must unlock SCUM lock")

        // MISSION 6: Drive getaway vehicle & exit cleanly into FPS mode with ZERO stuck keys!
        sink.reset()
        store.toggleDrivingMode()
        canvas.syncFromStore()
        canvas.simulateDrivingButtonDown(.gas)
        canvas.simulateDrivingButtonDown(.steerRight)
        canvas.simulateDrivingButtonUp(.steerRight)
        canvas.simulateDrivingButtonUp(.gas)
        canvas.simulateDrivingButtonDown(.exitVehicle)
        try await Task.sleep(nanoseconds: 100_000_000)
        store.releaseAllInputs()
        for p in sink.packets { server.consume(p.data) }
        XCTAssertGreaterThan(server.carDistanceDriven, 0)
        XCTAssertFalse(store.isDrivingMode)
        XCTAssertTrue(server.heldKeys.isEmpty, "Zero keys may remain held on SCUM server after session")
        XCTAssertFalse(server.lmbDown, "LMB must not remain held")
        XCTAssertFalse(server.rmbDown, "RMB must not remain held")
    }

    // MARK: - 4D. Grandmaster V4 AI Gold Lockpick Torture Test (Daylight, Pitch-Black Bunker, Noisy NVG & Uncalibrated Sens)

    func testGoldLockpickVisionAutoSolverCracksThreeRandomizedGoldLocks() async throws {
        final class SimulatedScumGoldPadlock {
            let sweetSpotDeg: Double
            let arcMickeys: Double
            let bgLuma: UInt8
            let wrenchLuma: UInt8
            let noiseAmp: Int
            var pickMickeys: Double
            var fHeld = false
            var unlocked = false
            var pickBroken = false
            var sweetDrivePulses = 0
            var wrongBindStress = 0
            private var rng: UInt64 = 0x1234_5678_9ABC_DEF0
            private var pixelBuffer: CVPixelBuffer!

            init(sweetSpotDeg: Double, arcMickeys: Double = 480.0, bgLuma: UInt8 = 44, wrenchLuma: UInt8 = 236, noiseAmp: Int = 1) throws {
                self.sweetSpotDeg = sweetSpotDeg
                self.arcMickeys = arcMickeys
                self.bgLuma = bgLuma
                self.wrenchLuma = wrenchLuma
                self.noiseAmp = noiseAmp
                self.pickMickeys = arcMickeys / 2.0
                var pb: CVPixelBuffer?
                let status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    320,
                    180,
                    kCVPixelFormatType_32BGRA,
                    nil,
                    &pb
                )
                XCTAssertEqual(status, kCVReturnSuccess)
                self.pixelBuffer = try XCTUnwrap(pb)
            }

            var currentPickDeg: Double {
                -90.0 + (pickMickeys / arcMickeys) * 180.0
            }

            private func jitter() -> Int {
                guard noiseAmp > 0 else { return 0 }
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                return Int((rng >> 33) % UInt64(noiseAmp * 2 + 1)) - noiseAmp
            }

            func consume(_ data: Data) {
                var bytes = [UInt8](data)
                if bytes.first == 0x22 { bytes.removeFirst() }
                guard bytes.count >= 4 else { return }
                let type = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }

                if type == 7, bytes.count == 22 {
                    let dx = Double(Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5])))
                    pickMickeys = min(max(pickMickeys + dx, 0), arcMickeys)
                } else if (type == 3 || type == 4), bytes.count == 18 {
                    let vk = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                    if vk == 0x46 {
                        let nowPressed = (type == 3)
                        if nowPressed && !fHeld && !unlocked {
                            let err = abs(currentPickDeg - sweetSpotDeg)
                            if err <= 1.15 {
                                sweetDrivePulses += 1
                                if sweetDrivePulses >= 3 {
                                    unlocked = true
                                }
                            } else if err > 14.0 {
                                wrongBindStress += 1
                                if wrongBindStress > 32 {
                                    pickBroken = true
                                }
                            }
                        }
                        fHeld = nowPressed
                    }
                }
            }

            func renderFrame() -> CVPixelBuffer {
                CVPixelBufferLockBaseAddress(pixelBuffer, [])
                defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = CVPixelBufferGetBaseAddress(pixelBuffer)!.assumingMemoryBound(to: UInt8.self)

                if unlocked {
                    for y in 0..<h {
                        for x in 0..<w {
                            let o = y * bpr + x * 4
                            let c = UInt8(min(255, Int(bgLuma) + 95))
                            ptr[o] = c; ptr[o + 1] = c; ptr[o + 2] = c; ptr[o + 3] = 255
                        }
                    }
                    return pixelBuffer
                }

                // Padlock body covering x: 0.24..0.68, y: 0.24..0.74 (includes stationary left rim x: 0.26..0.36)
                for y in 0..<h {
                    for x in 0..<w {
                        let o = y * bpr + x * 4
                        let inPadlock = (x >= Int(Double(w) * 0.24) && x <= Int(Double(w) * 0.68)
                            && y >= Int(Double(h) * 0.24) && y <= Int(Double(h) * 0.74))
                        let base = inPadlock ? Int(bgLuma) : max(0, Int(bgLuma) - 12)
                        let c = UInt8(min(max(base + jitter(), 0), 255))
                        ptr[o] = c; ptr[o + 1] = c; ptr[o + 2] = c; ptr[o + 3] = 255
                    }
                }

                // Moving bobby pin strictly in UPPER arc (x: 0.38..0.62, y: 0.26..0.46)
                let pinCenterX = Int(Double(w) * (0.38 + 0.24 * (pickMickeys / arcMickeys)))
                for y in Int(Double(h) * 0.26)..<Int(Double(h) * 0.46) {
                    for x in max(0, pinCenterX - 2)...min(w - 1, pinCenterX + 2) {
                        let o = y * bpr + x * 4
                        ptr[o + 1] = min(255, wrenchLuma)
                    }
                }

                // Lower Keyhole Cylinder & Tension Wrench (x: 0.43..0.64, y: 0.53..0.70)
                var sweptPixels = 3
                if fHeld {
                    let err = abs(currentPickDeg - sweetSpotDeg)
                    if err <= 11.5 {
                        let normalizedCloseness = 1.0 - (err / 11.5)
                        sweptPixels = Int((3.0 + normalizedCloseness * 44.0).rounded())
                    }
                }

                let startKeyX = Int(Double(w) * 0.43)
                let endKeyX = min(w, startKeyX + sweptPixels)
                for y in Int(Double(h) * 0.53)..<Int(Double(h) * 0.70) {
                    for x in startKeyX..<endKeyX {
                        let o = y * bpr + x * 4
                        let c = UInt8(min(max(Int(wrenchLuma) + jitter(), 0), 255))
                        ptr[o] = c; ptr[o + 1] = c; ptr[o + 2] = c
                    }
                }

                return pixelBuffer
            }
        }

        let scenarios: [(name: String, deg: Double, arc: Double, bg: UInt8, wrench: UInt8, noise: Int)] = [
            ("Daylight-Left",        -58.0, 480, 44, 236, 1),
            ("PitchBlack-Bunker",      9.5, 480,  8,  24, 1),
            ("Noisy-NVG-Storm",       64.0, 480, 32, 165, 7),
            ("Uncalibrated-Fast380", -22.0, 380, 44, 230, 2),
            ("Uncalibrated-Slow600",  44.0, 600, 44, 230, 2)
        ]

        for sc in scenarios {
            let padlock = try SimulatedScumGoldPadlock(
                sweetSpotDeg: sc.deg,
                arcMickeys: sc.arc,
                bgLuma: sc.bg,
                wrenchLuma: sc.wrench,
                noiseAmp: sc.noise
            )
            let (bridge, sink) = makeBridgeAndSink()
            let store = ScumArkHudStore()
            store.settings = ScumArkSettings()
            store.livePingMsProvider = { 95 }
            store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)

            var processedCount = 0
            let pumpServerAndVision: () -> Void = {
                let currentPackets = sink.packets
                while processedCount < currentPackets.count {
                    padlock.consume(currentPackets[processedCount].data)
                    processedCount += 1
                }
                let frame = padlock.renderFrame()
                store.lockpickVisionSensor.ingestPixelBuffer(frame, force: true)
            }

            store.lockpickVisionSensor.setEnabled(true, minSampleInterval: 0.0005)
            store.lockpickVisionSensor.ingestPixelBuffer(padlock.renderFrame(), force: true)
            store.startAutoLockpick(timingScale: 0.05, frameHook: pumpServerAndVision)

            for _ in 0..<180 {
                if !store.autoLockpickRunning { break }
                pumpServerAndVision()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            pumpServerAndVision()

            XCTAssertTrue(padlock.unlocked, "[\(sc.name)] AI Gold Solver must crack Gold Lock at \(sc.deg)° (stopped at \(padlock.currentPickDeg)°)")
            XCTAssertFalse(padlock.pickBroken, "[\(sc.name)] Must never snap screwdriver")
            XCTAssertFalse(store.autoLockpickRunning, "[\(sc.name)] Solver must auto-stop cleanly upon unlock")

            var fNet = 0
            for p in sink.packets {
                if let k = decodeKeyEvent(p.data), k.vk == 0x46 {
                    fNet += (k.type == 3 ? 1 : -1)
                }
            }
            XCTAssertEqual(fNet, 0, "[\(sc.name)] Zero stuck F keys")
        }
    }

    // MARK: - 5. Live Simulator Visual Screenshot Verification

    func testRenderScumHudVisualScreenshots() async throws {
        let outDir = URL(fileURLWithPath: "/tmp/scum-hud-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // Reuse ONE UIWindow across all scenarios (same pattern as OpenNOWiOSParityTests)
        // so CoreAnimation never deadlocks on rapid window teardown in iOS 26 Simulator.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }

        func renderScenario(
            filename: String,
            size: CGSize,
            safeInsets: UIEdgeInsets,
            vpnReconnectPromptReady: Bool = false,
            configure: (ScumArkHudStore) -> Void
        ) async throws {
            let (bridge, _) = makeBridgeAndSink()
            let store = ScumArkHudStore()
            store.settings = ScumArkSettings()
            store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)
            configure(store)

            let sceneView = ZStack {
                // Simulated SCUM forest daylight/dusk backdrop with crosshair so button contrast is easy to inspect
                LinearGradient(
                    colors: [
                        Color(red: 0.14, green: 0.22, blue: 0.17),
                        Color(red: 0.23, green: 0.27, blue: 0.19),
                        Color(red: 0.10, green: 0.12, blue: 0.11)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                // Simulated SCUM HUD center crosshair
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(.white.opacity(0.65))

                // Simulated Dynamic Island indicator pill on the inset edge
                if safeInsets.left > 0 {
                    Capsule()
                        .fill(Color.black)
                        .frame(width: 28, height: 110)
                        .position(x: 24, y: size.height / 2)
                } else if safeInsets.right > 0 {
                    Capsule()
                        .fill(Color.black)
                        .frame(width: 28, height: 110)
                        .position(x: size.width - 24, y: size.height / 2)
                }

                // Simulated OpenNOW top-left 3 overlay buttons + compact top-right Stats Pill (auto-hidden in Clean Touch & Inventory modes!)
                if (!store.isInventoryMouseMode && (!store.settings.cleanMinimalHud || store.showStreamSystemChrome)) || store.isEditingLayout {
                    HStack(alignment: .top, spacing: 10) {
                        HStack(spacing: 10) {
                            Circle().fill(Color.black.opacity(0.55)).frame(width: 36, height: 36)
                                .overlay(Image(systemName: "gamecontroller.fill").foregroundStyle(.white))
                            Circle().fill(Color.black.opacity(0.55)).frame(width: 36, height: 36)
                                .overlay(Image(systemName: "pip.enter").foregroundStyle(.white))
                            Circle().fill(Color.black.opacity(0.55)).frame(width: 36, height: 36)
                                .overlay(Image(systemName: "slider.horizontal.3").foregroundStyle(.white))
                        }
                        Spacer()
                        Text("54:20 left  60 fps  90ms  Wi-Fi  70%")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.58), in: Capsule())
                            .scaleEffect(0.84, anchor: .topTrailing)
                            .opacity(0.78)
                    }
                    .padding(.top, 22)
                    .padding(.leading, max(12, safeInsets.left + 10))
                    .padding(.trailing, max(12, safeInsets.right + 10))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }

                // REAL ScumArkTouchHUDLayer
                ScumArkTouchHUDLayer(
                    store: store,
                    streamControlsVisible: true,
                    statsOverlayVisible: true,
                    statsPosition: .right,
                    stretchToFill: true,
                    isVpnActive: false,
                    vpnReconnectPromptReady: vpnReconnectPromptReady,
                    onToggleStretchToFill: { _ in },
                    onReconnectDirect: {},
                    onApplyLowLatencyPreset: {}
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            let host = UIHostingController(rootView: sceneView)
            host.view.insetsLayoutMarginsFromSafeArea = false
            host.additionalSafeAreaInsets = safeInsets
            host.view.backgroundColor = .black

            let wrapper = UIViewController()
            wrapper.view.backgroundColor = .black
            wrapper.addChild(host)
            host.view.frame = CGRect(origin: .zero, size: size)
            wrapper.view.addSubview(host.view)
            host.didMove(toParent: wrapper)

            window.rootViewController = wrapper
            window.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 180_000_000)
            host.view.layoutIfNeeded()

            let format = UIGraphicsImageRendererFormat()
            format.scale = 2.0
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }

            let pngData = try XCTUnwrap(image.pngData())
            let fileURL = outDir.appendingPathComponent(filename)
            try pngData.write(to: fileURL)

            let attachment = XCTAttachment(image: image)
            attachment.name = filename
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let iPhone12Pro = CGSize(width: 844, height: 390)
        let leftNotch = UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 0)
        let rightNotch = UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 47)

        try await renderScenario(filename: "01-fps-landscape-left.png", size: iPhone12Pro, safeInsets: leftNotch) { _ in }
        try await renderScenario(filename: "02-fps-landscape-right.png", size: iPhone12Pro, safeInsets: rightNotch) { _ in }
        try await renderScenario(filename: "03-extra-drawer.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.showExtraDrawer = true
            s.toastText = "Toast không được đè dưới menu"
        }
        try await renderScenario(filename: "04-inventory-trackpad.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.overlayMode = .inventory
        }
        try await renderScenario(filename: "05-chat-direct-typing.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.showChatSheet = true
        }
        try await renderScenario(filename: "06-settings-gyro.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settingsTab = 0
            s.settings.gyroMode = .adsOnly
            s.showSettingsSheet = true
        }
        try await renderScenario(filename: "07-iphone-se-compact.png", size: CGSize(width: 667, height: 375), safeInsets: .zero) { _ in }
        try await renderScenario(
            filename: "08-driving-mode.png",
            size: iPhone12Pro,
            safeInsets: leftNotch,
            vpnReconnectPromptReady: true
        ) { s in
            s.isDrivingMode = true
            s.toastText = nil
        }
        try await renderScenario(filename: "09-inventory-trackpad-dock.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.overlayMode = .inventory
            s.settings.directFingerLoot = false
            s.toastText = nil
        }
        try await renderScenario(filename: "10-gold-auto-lockpick.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.showLockpickPanel = true
            s.autoLockpickRunning = true
            s.autoLockpickAngleDeg = 14
            s.autoLockpickRotationPct = 86
            s.autoLockpickStatus = "Pha 3: Đẩy bung chốt Vàng tại 14°!"
            s.toastText = nil
        }
        try await renderScenario(filename: "11-loot-radar-map.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.setPlayerPosition(gridX: 1.68, gridY: 2.62, headingDeg: 25, showFeedback: false)
            s.settings.preferredLootNeed = .lockpickTools
            s.openLootRadar(tab: 0)
            s.toastText = nil
        }
        try await renderScenario(filename: "12-building-loot-scanner.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.openLootRadar(tab: 1)
            s.toastText = nil
        }
        try await renderScenario(filename: "13-fps-pinned-waypoint.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.setPlayerPosition(gridX: 1.65, gridY: 2.38, headingDeg: 350, showFeedback: false)
            if let route = ScumLootIntelligenceDB.nearestPOIs(fromGridX: 1.65, gridY: 2.38, category: .policeEarlyGuns).first {
                s.pinLootRoute(route)
            }
            s.toastText = nil
        }
        try await renderScenario(filename: "14-fps-post-f-container-bar.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.postInteractLootPromptVisible = true
            s.toastText = nil
        }
        try await renderScenario(filename: "15-fps-live-turn-compass.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.setPlayerPosition(gridX: 1.50, gridY: 2.50, headingDeg: 95, showFeedback: false)
            if let route = ScumLootIntelligenceDB.nearestPOIs(fromGridX: 1.50, gridY: 2.50, category: .policeEarlyGuns).first {
                s.pinLootRoute(route)
            }
            s.showHeadingSyncBar = true
            s.toastText = nil
        }
        try await renderScenario(filename: "16-settings-controls-tab.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settingsTab = 1
            s.showSettingsSheet = true
            s.toastText = nil
        }
        try await renderScenario(filename: "17-settings-inventory-tab.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settingsTab = 2
            s.showSettingsSheet = true
            s.toastText = nil
        }
        try await renderScenario(filename: "18-settings-layout-tab.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settingsTab = 3
            s.showSettingsSheet = true
            s.toastText = nil
        }
        try await renderScenario(filename: "19-settings-lockpick-net-tab.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settingsTab = 4
            s.showSettingsSheet = true
            s.toastText = nil
        }
        try await renderScenario(filename: "20-layout-edit-clean.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.settings.cleanMinimalHud = true
            s.isEditingLayout = true
            s.toastText = nil
        }
        try await renderScenario(filename: "21-map-live-poi-all.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.overlayMode = .map
            s.mapPoiFilter = .all
            s.toastText = nil
        }
        try await renderScenario(filename: "22-fps-loot-arrived-banner.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.setPlayerPosition(gridX: 1.45, gridY: 1.58, headingDeg: 0, showFeedback: false)
            if let policeC3 = ScumLootIntelligenceDB.pois.first(where: { $0.id == "police_c3" }) {
                s.pinLootRoute(ScumLootIntelligenceDB.route(fromGridX: 1.45, gridY: 1.58, to: policeC3))
            }
            s.toastText = nil
        }
        try await renderScenario(filename: "23-map-live-poi-guns.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.overlayMode = .map
            s.mapPoiFilter = .policeGuns
            s.toastText = nil
        }
        try await renderScenario(filename: "24-vip-hack-menu-aimbot.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.applyFullPvpHackCombo()
            s.openVipHackSheet(tab: 0)
            s.toastText = nil
        }
        try await renderScenario(filename: "25-vip-hack-esp-aimbot-scope-live.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.applyFullPvpHackCombo()
            s.settings.hackDigitalScopeMode = .always4x
            s.detectedTargets = [
                ScumDetectedTarget(
                    id: 1,
                    kind: .enemy,
                    boundingBoxNorm: CGRect(x: 0.525, y: 0.39, width: 0.048, height: 0.16),
                    headPointNorm: CGPoint(x: 0.549, y: 0.422),
                    chestPointNorm: CGPoint(x: 0.549, y: 0.457),
                    confidence: 0.96,
                    estimatedDistanceMeters: 38
                ),
                ScumDetectedTarget(
                    id: 100,
                    kind: .lootItem,
                    boundingBoxNorm: CGRect(x: 0.34, y: 0.68, width: 0.032, height: 0.042),
                    headPointNorm: CGPoint(x: 0.356, y: 0.701),
                    chestPointNorm: CGPoint(x: 0.356, y: 0.701),
                    confidence: 0.91,
                    estimatedDistanceMeters: 4
                )
            ]
            s.toastText = nil
        }
        try await renderScenario(filename: "26-vip-hack-spawn-items-tab.png", size: iPhone12Pro, safeInsets: leftNotch) { s in
            s.applyFullPvpHackCombo()
            s.openVipHackSheet(tab: 4)
            s.toastText = nil
        }
    }

    // MARK: - 5B. Comprehensive Loot Radar, Compass Math & Cross-Feature State-Machine Stress Test

    func testComprehensiveAllFeaturesStateMachineAndLootRadarEndToEnd() async throws {
        // 1. Verify exact SCUM 5x5 grid orientation: Rows D..Z (North->South), Cols 4..0 (West->East)
        let nw = try XCTUnwrap(ScumLootIntelligenceDB.sectorCenter(for: "D4"))
        let se = try XCTUnwrap(ScumLootIntelligenceDB.sectorCenter(for: "Z0"))
        let center = try XCTUnwrap(ScumLootIntelligenceDB.sectorCenter(for: "B2"))
        XCTAssertEqual(nw.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(nw.y, 0.5, accuracy: 0.001)
        XCTAssertEqual(se.x, 4.5, accuracy: 0.001)
        XCTAssertEqual(se.y, 4.5, accuracy: 0.001)
        XCTAssertEqual(center.x, 2.5, accuracy: 0.001)
        XCTAssertEqual(center.y, 2.5, accuracy: 0.001)
        XCTAssertNil(ScumLootIntelligenceDB.sectorCenter(for: "X9"), "Invalid sector code must return nil")

        // 2. Verify compass bearing math matches SCUM's in-game 0..360° top compass
        let northPOI = ScumMapPOI(id: "t_n", name: "North", sector: "D2", gridX: 2.5, gridY: 0.5, categories: [.policeEarlyGuns], lootSummary: "A", dangerHint: "B")
        let eastPOI  = ScumMapPOI(id: "t_e", name: "East",  sector: "B0", gridX: 4.5, gridY: 2.5, categories: [.policeEarlyGuns], lootSummary: "A", dangerHint: "B")
        let southPOI = ScumMapPOI(id: "t_s", name: "South", sector: "Z2", gridX: 2.5, gridY: 4.5, categories: [.policeEarlyGuns], lootSummary: "A", dangerHint: "B")
        let westPOI  = ScumMapPOI(id: "t_w", name: "West",  sector: "B4", gridX: 0.5, gridY: 2.5, categories: [.policeEarlyGuns], lootSummary: "A", dangerHint: "B")

        let rN = ScumLootIntelligenceDB.route(fromSector: "B2", to: northPOI)
        let rE = ScumLootIntelligenceDB.route(fromSector: "B2", to: eastPOI)
        let rS = ScumLootIntelligenceDB.route(fromSector: "B2", to: southPOI)
        let rW = ScumLootIntelligenceDB.route(fromSector: "B2", to: westPOI)
        XCTAssertEqual(rN.bearingDegrees, 0)
        XCTAssertEqual(rN.compassLabel, "Bắc")
        XCTAssertEqual(rE.bearingDegrees, 90)
        XCTAssertEqual(rE.compassLabel, "Đông")
        XCTAssertEqual(rS.bearingDegrees, 180)
        XCTAssertEqual(rS.compassLabel, "Nam")
        XCTAssertEqual(rW.bearingDegrees, 270)
        XCTAssertEqual(rW.compassLabel, "Tây")
        XCTAssertEqual(rE.distanceKm, 2.0 * 3.04, accuracy: 0.02)

        // 3. Verify all 8 Need Categories & Building Pre-Loot Scanner entries
        for cat in ScumLootNeedCategory.allCases {
            let results = ScumLootIntelligenceDB.nearestPOIs(fromSector: "B2", category: cat, limit: 5)
            XCTAssertFalse(results.isEmpty, "Category \(cat.rawValue) must have verified SCUM POIs")
            for idx in 1..<results.count {
                XCTAssertLessThanOrEqual(results[idx - 1].distanceKm, results[idx].distanceKm, "Results must be sorted nearest-first")
            }
        }
        XCTAssertEqual(ScumLootIntelligenceDB.nearestPOIs(fromSector: "B0", category: .lockpickTools).first?.poi.id, "scrapyard_b0")
        XCTAssertEqual(ScumLootIntelligenceDB.nearestPOIs(fromSector: "B4", category: .policeEarlyGuns).first?.poi.id, "police_preko_b4")
        XCTAssertEqual(ScumLootIntelligenceDB.nearestPOIs(fromSector: "C0", category: .highTierSpecial).first?.poi.id, "nuclear_c0")
        XCTAssertGreaterThanOrEqual(ScumLootIntelligenceDB.buildingGuides.filter { $0.stars == 5 }.count, 4)
        XCTAssertGreaterThanOrEqual(ScumLootIntelligenceDB.buildingGuides.filter { $0.stars == 1 }.count, 2)

        // 4. Cross-Feature State-Machine & Mutual-Exclusion Stress Test (Lockpick + Semi-Auto + Radar + Driving + Tab/Health/Map)
        let (bridge, sink) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.settings = ScumArkSettings()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)

        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.layoutIfNeeded()

        // Pin Scrapyard B0 from B3 -> switch preferredLootNeed to Medical -> move player to B1 -> pin MUST still recompute!
        store.selectCurrentSector("B3")
        let scrapRouteFromB3 = try XCTUnwrap(
            ScumLootIntelligenceDB.nearestPOIs(fromSector: "B3", category: .lockpickTools, limit: 20)
                .first(where: { $0.poi.id == "scrapyard_b0" })
        )
        store.pinLootRoute(scrapRouteFromB3)
        XCTAssertFalse(store.showLootRadarSheet, "Pinning a route must close the radar modal and return to gameplay")
        let initialDist = try XCTUnwrap(store.pinnedLootWaypoint?.distanceKm)

        store.settings.preferredLootNeed = .medicalMeds // Unrelated category!
        store.selectCurrentSector("B1")                 // Move 2 sectors closer East toward B0!
        let updatedDist = try XCTUnwrap(store.pinnedLootWaypoint?.distanceKm)
        XCTAssertLessThan(updatedDist, initialDist - 4.5, "Moving from B3 -> B1 must shrink pinned B0 waypoint distance even when browsing another category")

        // Start Semi-Auto 13Hz Feather Lockpick + Auto-Run + Lean -> then open Loot Radar -> all active inputs & lockpick must stop cleanly!
        store.setAutoRun(true)
        store.toggleLean(.left)
        store.settings.autoLockpickMode = .semiAutoFeatherSniper
        store.startAutoLockpick(timingScale: 0.25)
        XCTAssertTrue(store.showLockpickPanel)
        XCTAssertTrue(store.autoLockpickRunning)
        try await Task.sleep(nanoseconds: 60_000_000)

        store.openLootRadar(tab: 1)
        XCTAssertTrue(store.showLootRadarSheet)
        XCTAssertEqual(store.lootRadarTab, 1)
        XCTAssertFalse(store.showLockpickPanel, "Opening Loot Radar must dismiss Lockpick Panel")
        XCTAssertFalse(store.autoLockpickRunning, "Opening Loot Radar must cancel running Auto-Lockpick task")
        XCTAssertFalse(store.autoRunActive)
        XCTAssertEqual(store.leanState, .none)

        // Open Lockpick Panel again, then switch directly into Inventory, Health, Map, and Driving modes:
        // Lockpick Panel MUST auto-dismiss on mode switches so FPS/Inventory touches never get trapped in .lockpickSniper!
        store.toggleLockpickPanel()
        XCTAssertTrue(store.showLockpickPanel)
        store.triggerInventoryTab(ignoreDebounce: true)
        XCTAssertEqual(store.overlayMode, .inventory)
        XCTAssertFalse(store.showLockpickPanel, "Entering Inventory mode must auto-dismiss Lockpick Panel")

        store.toggleLockpickPanel()
        XCTAssertTrue(store.showLockpickPanel)
        store.triggerHealthOverlay(ignoreDebounce: true)
        XCTAssertEqual(store.overlayMode, .health)
        XCTAssertFalse(store.showLockpickPanel, "Entering Health mode must auto-dismiss Lockpick Panel")

        store.toggleLockpickPanel()
        XCTAssertTrue(store.showLockpickPanel)
        store.triggerMapToggle(ignoreDebounce: true)
        XCTAssertEqual(store.overlayMode, .map)
        XCTAssertFalse(store.showLockpickPanel, "Entering Map mode must auto-dismiss Lockpick Panel")

        store.toggleLockpickPanel()
        XCTAssertTrue(store.showLockpickPanel)
        store.toggleDrivingMode()
        XCTAssertTrue(store.isDrivingMode)
        XCTAssertFalse(store.showLockpickPanel, "Entering Driving mode must auto-dismiss Lockpick Panel")
        store.toggleDrivingMode()

        store.clearPinnedLootRoute()
        XCTAssertNil(store.pinnedLootWaypoint)

        try await Task.sleep(nanoseconds: 120_000_000)
        store.releaseAllInputs()
        try await Task.sleep(nanoseconds: 60_000_000)

        // Verify every single emitted packet is valid NVST and ZERO keys or mouse buttons leaked!
        let packets = sink.packets
        try assertAllPacketsValidForNativeNVST(packets)
        var keyNet: [UInt16: Int] = [:]
        var mouseNet: [UInt8: Int] = [:]
        for p in packets {
            if let k = decodeKeyEvent(p.data) {
                keyNet[k.vk, default: 0] += (k.type == 3 ? 1 : -1)
            }
            if let t = decodePacketType(p.data), t == 8 || t == 9 {
                var bytes = [UInt8](p.data)
                if bytes.first == 0x22 { bytes.removeFirst() }
                if bytes.count >= 5 {
                    mouseNet[bytes[4], default: 0] += (t == 8 ? 1 : -1)
                }
            }
        }
        for (vk, net) in keyNet {
            XCTAssertEqual(net, 0, "Stuck key VK 0x\(String(vk, radix: 16)) net=\(net)")
        }
        for (btn, net) in mouseNet {
            XCTAssertEqual(net, 0, "Stuck mouse button \(btn) net=\(net)")
        }
    }

    // MARK: - 6. Smart Low-Ping ("Nhanh nhất") & Least-Crowded Server Ranking + #2 Automatic Failover

    func testFastestLowPingRankingPrefersJapanAndLowPingFallback() {
        let sampleZones: [PrintedWasteZone] = [
            PrintedWasteZone(id: "NP-TYO-01", title: "Japan", region: "JP", regionLabel: "Japan",
                queuePosition: 35, etaMs: 700_000, zoneUrl: "https://ap-japan.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 90, isMeasuring: false, regionSuffix: "01"),
            PrintedWasteZone(id: "NP-SJC6-06", title: "US California North", region: "US", regionLabel: "North America",
                queuePosition: 12, etaMs: 220_000, zoneUrl: "https://us-california-north.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 189, isMeasuring: false, regionSuffix: "06"),
            PrintedWasteZone(id: "NP-CHI-02", title: "US Illinois", region: "US", regionLabel: "North America",
                queuePosition: 4, etaMs: 80_000, zoneUrl: "https://us-illinois.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 248, isMeasuring: false, regionSuffix: "02"),
            PrintedWasteZone(id: "NP-FRK-05", title: "Germany", region: "EU", regionLabel: "Europe",
                queuePosition: 6, etaMs: 110_000, zoneUrl: "https://eu-germany.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 266, isMeasuring: false, regionSuffix: "05")
        ]

        let fastest = rankedFastestPrintedWasteZones(in: sampleZones)
        XCTAssertEqual(fastest.first?.id, "NP-TYO-01", "Nhanh nhất must pick Japan (90ms) over 248ms Illinois")
        XCTAssertEqual(fastest[1].id, "NP-SJC6-06", "#2 low-ping fallback must pick California North (189ms), not 266ms Germany")

        let lowPingFallbacks = fallbackPrintedWasteZoneURLs(
            excluding: fastest[0].zoneUrl,
            in: sampleZones,
            enabled: true,
            preferLowPing: true,
            limit: 2
        )
        XCTAssertEqual(lowPingFallbacks, [
            "https://us-california-north.cloudmatchbeta.nvidiagrid.net/",
            "https://us-illinois.cloudmatchbeta.nvidiagrid.net/"
        ])

        // When Japan is heavily congested (queue 180), Nhanh nhất should avoid trapping the user in Japan
        // and pick California North (189ms, queue 12) over both Japan (180) and high-ping Illinois (248ms)
        let congestedJapanZones: [PrintedWasteZone] = [
            PrintedWasteZone(id: "NP-TYO-01", title: "Japan", region: "JP", regionLabel: "Japan",
                queuePosition: 180, etaMs: 3_600_000, zoneUrl: "https://ap-japan.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 95, isMeasuring: false, regionSuffix: "01"),
            PrintedWasteZone(id: "NP-SJC6-06", title: "US California North", region: "US", regionLabel: "North America",
                queuePosition: 12, etaMs: 220_000, zoneUrl: "https://us-california-north.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 189, isMeasuring: false, regionSuffix: "06"),
            PrintedWasteZone(id: "NP-CHI-02", title: "US Illinois", region: "US", regionLabel: "North America",
                queuePosition: 4, etaMs: 80_000, zoneUrl: "https://us-illinois.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 248, isMeasuring: false, regionSuffix: "02")
        ]
        let smartPick = rankedFastestPrintedWasteZones(in: congestedJapanZones)
        XCTAssertEqual(smartPick.first?.id, "NP-SJC6-06", "When Japan has 180 queue, smart routing must pick sub-225ms California North (q=12)")
    }

    func testLeastCrowdedServerRankingAndDistinctFallbackSelection() {
        let sampleZones: [PrintedWasteZone] = [
            PrintedWasteZone(id: "NP-TYO-01", title: "Japan", region: "JP", regionLabel: "Japan",
                queuePosition: 45, etaMs: 900_000, zoneUrl: "https://ap-japan.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 78, isMeasuring: false, regionSuffix: "01"),
            PrintedWasteZone(id: "NP-SJC6-04", title: "US California North", region: "US", regionLabel: "North America",
                queuePosition: 6, etaMs: 120_000, zoneUrl: "https://us-california-north.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 185, isMeasuring: false, regionSuffix: "04"),
            PrintedWasteZone(id: "NP-SJC6-06", title: "US California North", region: "US", regionLabel: "North America",
                queuePosition: 3, etaMs: 60_000, zoneUrl: "https://us-california-north.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 185, isMeasuring: false, regionSuffix: "06"),
            PrintedWasteZone(id: "NP-LON-05", title: "London", region: "EU", regionLabel: "Europe",
                queuePosition: 9, etaMs: 180_000, zoneUrl: "https://eu-united-kingdom-1.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 195, isMeasuring: false, regionSuffix: "05"),
            PrintedWasteZone(id: "NP-YYZ-01", title: "Ontario", region: "CA", regionLabel: "Canada",
                queuePosition: 14, etaMs: 260_000, zoneUrl: "https://ca-ontario.cloudmatchbeta.nvidiagrid.net/",
                pingMs: 228, isMeasuring: false, regionSuffix: "01")
        ]

        let ranked = rankedLeastCrowdedPrintedWasteZones(in: sampleZones)
        XCTAssertEqual(ranked.count, 4, "Should collapse duplicate zones sharing the same regional route URL")
        XCTAssertEqual(ranked[0].id, "NP-SJC6-06", "#1 least-crowded must be California North (queue 3)")
        XCTAssertEqual(ranked[1].id, "NP-LON-05", "#2 least-crowded fallback must be distinct London route (queue 9)")
        XCTAssertEqual(ranked[2].id, "NP-YYZ-01", "#3 fallback must be Ontario (queue 14)")

        let fallbacks = fallbackPrintedWasteZoneURLs(
            excluding: ranked[0].zoneUrl,
            in: sampleZones,
            enabled: true,
            limit: 2
        )
        XCTAssertEqual(fallbacks, [
            "https://eu-united-kingdom-1.cloudmatchbeta.nvidiagrid.net/",
            "https://ca-ontario.cloudmatchbeta.nvidiagrid.net/"
        ])

        // Disabled fallback must return empty array (strict manual-only behavior)
        XCTAssertTrue(
            fallbackPrintedWasteZoneURLs(excluding: ranked[0].zoneUrl, in: sampleZones, enabled: false).isEmpty
        )
    }

    func testRetryableZoneFallbackErrorClassification() {
        let timeoutErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(OpenNOWStore.isRetryableZoneLaunchError(timeoutErr), "Server timeout must trigger #2 server fallback")

        let serverCapacityErr = NSError(domain: "OpenNOW.API", code: 503, userInfo: [NSLocalizedDescriptionKey: "All rigs in this region are busy"])
        XCTAssertTrue(OpenNOWStore.isRetryableZoneLaunchError(serverCapacityErr), "Zone capacity/503 error must trigger #2 server fallback")

        let offlineErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertFalse(OpenNOWStore.isRetryableZoneLaunchError(offlineErr), "No-internet error must NOT blindly loop servers")

        XCTAssertFalse(OpenNOWStore.isRetryableZoneLaunchError(CancellationError()), "User cancellation must NOT retry fallback")
        XCTAssertFalse(
            OpenNOWStore.isRetryableZoneLaunchError(CloudMatchSessionLimitError(sessions: [], code: "LIMIT")),
            "Active session limit must NOT spin up another zone session"
        )
    }

    // MARK: - 7. Notch-Safe Fullscreen, "Take into hands" Absolute Touch, F-Container Sync, Scroll Sprint & Live Turn Compass

    func testNotchSafeFullScreenTakeIntoHandsScrollSprintContainerFAndLiveTurnGuidance() async throws {
        let (bridge, sink) = makeBridgeAndSink()
        let store = ScumArkHudStore()
        store.settings = ScumArkSettings()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge)

        // 1. iPhone 12 Pro Notch-Safe Full-Screen (844x390 total, 47pt left notch -> 797x390 active 100% video area)
        XCTAssertTrue(store.settings.notchSafeFullScreen, "Notch-Safe Full-Screen must be enabled by default for SCUM")
        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.testOverrideSafeAreaInsets = UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 0)
        canvas.geometryProvider = {
            NativeStreamTouchGeometry(
                streamSize: CGSize(width: 1280, height: 720),
                stretchToFill: true
            )
        }
        canvas.layoutIfNeeded()

        let leftEdgeNorm = canvas.normalizedVideoPoint(for: CGPoint(x: 47, y: 0))
        let centerNorm = canvas.normalizedVideoPoint(for: CGPoint(x: 47 + 797.0 * 0.5, y: 195))
        let rightEdgeNorm = canvas.normalizedVideoPoint(for: CGPoint(x: 844, y: 390))
        XCTAssertEqual(leftEdgeNorm.x, 0.0, accuracy: 0.001, "x=47 right after the Notch must map to video X=0.0")
        XCTAssertEqual(leftEdgeNorm.y, 0.0, accuracy: 0.001)
        XCTAssertEqual(centerNorm.x, 0.5, accuracy: 0.002)
        XCTAssertEqual(centerNorm.y, 0.5, accuracy: 0.002)
        XCTAssertEqual(rightEdgeNorm.x, 1.0, accuracy: 0.001, "x=844 opposite edge must fill 100% to video X=1.0")
        XCTAssertEqual(rightEdgeNorm.y, 1.0, accuracy: 0.001, "y=390 bottom edge must fill 100% to video Y=1.0")

        // 2. "Take into hands" Right-Click + Context Menu Click under brutal 1.75x Windows EPP distortion & 1080p/720p mismatch
        let server = {
            // Verify via RI type-5 (0x0800) + RI type-7 packet stream
            var cursor = CGPoint(x: 960, y: 540)
            let itemRect = CGRect(x: 260, y: 520, width: 40, height: 40)
            var popupRect: CGRect?
            var tookIntoHands = false
            var sawType5 = 0
            return (
                consumeAll: { (packets: [RecordingStreamInputSink.Packet]) in
                    for p in packets {
                        var bytes = [UInt8](p.data)
                        if bytes.first == 0x22 { bytes.removeFirst() }
                        guard bytes.count >= 4 else { continue }
                        let t = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
                        switch t {
                        case 5:
                            guard bytes.count == 26 || bytes.count == 22 else { continue }
                            let cx = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                            let cy = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
                            let flags = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
                            let vw = max(UInt16(1), UInt16(bytes[10]) << 8 | UInt16(bytes[11]))
                            let vh = max(UInt16(1), UInt16(bytes[12]) << 8 | UInt16(bytes[13]))
                            if (flags & 0x0800) != 0 {
                                sawType5 += 1
                                cursor = CGPoint(
                                    x: (CGFloat(cx) / CGFloat(vw)) * 1920.0,
                                    y: (CGFloat(cy) / CGFloat(vh)) * 1080.0
                                )
                            }
                        case 7:
                            guard bytes.count == 22 else { continue }
                            let dx = CGFloat(Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5]))) * 1.75 // Distorted by Windows EPP!
                            let dy = CGFloat(Int16(bitPattern: UInt16(bytes[6]) << 8 | UInt16(bytes[7]))) * 1.75
                            cursor = CGPoint(x: min(max(cursor.x + dx, 0), 1920), y: min(max(cursor.y + dy, 0), 1080))
                        case 8:
                            guard bytes.count >= 5 else { continue }
                            if bytes[4] == 3, itemRect.contains(cursor) {
                                popupRect = CGRect(x: itemRect.minX + 12, y: itemRect.maxY + 8, width: 130, height: 26)
                            } else if bytes[4] == 1, let pop = popupRect, pop.contains(cursor) {
                                tookIntoHands = true
                            }
                        default:
                            break
                        }
                    }
                },
                result: { (tookIntoHands, sawType5) }
            )
        }()

        store.overlayMode = .inventory
        canvas.syncFromStore()
        sink.reset()

        func notchFinger(forDesktop pt: CGPoint) -> CGPoint {
            CGPoint(x: 47.0 + (pt.x / 1920.0) * 797.0, y: (pt.y / 1080.0) * 390.0)
        }
        let itemTouch = notchFinger(forDesktop: CGPoint(x: 280, y: 540))
        store.dispatcher.anchorAndTeleportCursor(
            to: canvas.streamPixel(for: itemTouch),
            normalizedPoint: canvas.normalizedVideoPoint(for: itemTouch)
        )
        store.dispatcher.tapMouse(3) // Right-click opens SCUM context menu ("Take into hands")
        try await Task.sleep(nanoseconds: 70_000_000)

        let takeInHandsTouch = notchFinger(forDesktop: CGPoint(x: 320, y: 580))
        canvas.simulateDirectFingerTap(at: takeInHandsTouch, now: 500.0)
        try await Task.sleep(nanoseconds: 70_000_000)
        server.consumeAll(sink.packets)
        let (tookIntoHands, sawType5) = server.result()
        XCTAssertGreaterThan(sawType5, 0, "Must emit RI opcode 5 (0x0800) absolute pointer packets")
        XCTAssertTrue(tookIntoHands, "Tapping 'Take into hands' must hit exact pixel even when Windows EPP distorts relative deltas")

        // 3. Pressing F on a crate/corpse -> Post-F Helper + Auto-Vision switch to .inventory WITHOUT Tab desync!
        store.returnToFpsWithoutKey()
        canvas.syncFromStore()
        sink.reset()
        canvas.simulateButtonDown(.interact)
        canvas.simulateButtonUp(.interact)
        XCTAssertTrue(store.postInteractLootPromptVisible, "Pressing F in FPS must surface 1-tap Container Helper bar")

        func makeTestBGRAFrame(sideLuma: UInt8, centerLuma: UInt8) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 160, 90, kCVPixelFormatType_32BGRA, nil, &pb)
            XCTAssertEqual(status, kCVReturnSuccess)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            defer { CVPixelBufferUnlockBaseAddress(buf, []) }
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<90 {
                for x in 0..<160 {
                    let nx = Double(x) / 160.0
                    let v = (nx <= 0.24 || nx >= 0.74) ? sideLuma : centerLuma
                    let o = y * bpr + x * 4
                    ptr[o] = v
                    ptr[o + 1] = v
                    ptr[o + 2] = v
                    ptr[o + 3] = 255
                }
            }
            return buf
        }

        let brightWorldFrame = try makeTestBGRAFrame(sideLuma: 128, centerLuma: 135)
        let scumContainerOpenFrame = try makeTestBGRAFrame(sideLuma: 22, centerLuma: 120)
        let t0 = ProcessInfo.processInfo.systemUptime
        store.inventoryWatcher.ingestPixelBuffer(brightWorldFrame, now: t0 + 0.05)       // Baseline during "Searching..."
        store.inventoryWatcher.ingestPixelBuffer(scumContainerOpenFrame, now: t0 + 0.45) // Container panels appear!
        try await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(store.overlayMode, .inventory, "Vision watcher must auto-switch HUD to .inventory when SCUM opens container")
        XCTAssertTrue(store.settings.directFingerLoot, "Auto-switched container mode must enable 1:1 Direct Finger Loot")
        XCTAssertFalse(store.postInteractLootPromptVisible)
        let tabPacketsDuringAutoSwitch = sink.packets.compactMap { decodeKeyEvent($0.data) }.filter { $0.vk == 0x09 }
        XCTAssertTrue(tabPacketsDuringAutoSwitch.isEmpty, "Auto-switching on F-opened container must emit ZERO Tab keys (no inversion!)")

        // Closing via closeContainerWhileStayingInFps must send Tab while staying in .fps
        store.returnToFpsWithoutKey()
        store.armPostInteractContainerHelper()
        sink.reset()
        store.closeContainerWhileStayingInFps()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(store.overlayMode, .fps)
        XCTAssertFalse(store.postInteractLootPromptVisible)
        XCTAssertEqual(sink.packets.compactMap { decodeKeyEvent($0.data) }.filter { $0.vk == 0x09 && $0.type == 3 }.count, 1)

        // 4. Real SCUM Fast Sprint via Scroll Wheel Up (+6 notches) & NO Shift+W Auto-Walk trap!
        sink.reset()
        let stickOrigin = CGPoint(x: 170, y: 290)
        canvas.simulateJoystickDrag(origin: stickOrigin, to: CGPoint(x: 170, y: 250)) // Push >56% radius forward
        XCTAssertTrue(canvas.isJoystickSprintLatched, "Outer joystick push must latch SCUM Sprint")
        canvas.simulateJoystickRelease()

        var wheelUpDeltaSum = 0
        var shiftKeyEvents = 0
        for p in sink.packets {
            if let k = decodeKeyEvent(p.data), k.vk == 0xa0 { shiftKeyEvents += 1 }
            if let t = decodePacketType(p.data), t == 10 {
                var bytes = [UInt8](p.data)
                if bytes.first == 0x22 { bytes.removeFirst() }
                if bytes.count == 22 {
                    let wheel = Int(Int16(bitPattern: UInt16(bytes[6]) << 8 | UInt16(bytes[7])))
                    if wheel > 0 { wheelUpDeltaSum += wheel }
                }
            }
        }
        XCTAssertGreaterThan(wheelUpDeltaSum, 0, "Pushing joystick forward must scroll mouse wheel UP to engage SCUM Sprint")
        XCTAssertEqual(shiftKeyEvents, 0, "Joystick must NOT hold Shift (Shift+W in SCUM toggles slow Auto-Walk!)")

        // 5. Live Turn-by-Turn GPS Compass (Quay Phải -> Đúng Hướng Chạy Thẳng -> Quay Trái)
        store.syncPlayerHeading(0) // Facing North (0°)
        XCTAssertTrue(store.headingCalibrated)
        let turnRight = store.turnGuidance(toward: 90) // Target East (90°)
        XCTAssertFalse(turnRight.onTrack)
        XCTAssertTrue(turnRight.text.contains("QUAY PHẢI 90°"), "Got: \(turnRight.text)")

        // Player swipes right-thumb camera right (+90° / 0.30 deg-per-mickey = 300 mickeys, calibrated on live iPhone!)
        store.dispatcher.moveMouse(dx: 300, dy: 0)
        let onTarget = store.turnGuidance(toward: 90)
        XCTAssertTrue(onTarget.onTrack, "Heading ~90° toward 90° target must report onTrack! Got: \(onTarget.text)")
        XCTAssertTrue(onTarget.text.contains("ĐÚNG HƯỚNG"), "Got: \(onTarget.text)")

        // Player turns further right to ~135° (+45° / 0.30 = 150 mickeys) -> HUD tells them to turn back LEFT ~45°!
        store.dispatcher.moveMouse(dx: 150, dy: 0)
        let turnLeft = store.turnGuidance(toward: 90)
        XCTAssertFalse(turnLeft.onTrack)
        XCTAssertTrue(turnLeft.text.contains("QUAY TRÁI"), "Got: \(turnLeft.text)")

        store.releaseAllInputs()
        try await Task.sleep(nanoseconds: 80_000_000)
        try assertAllPacketsValidForNativeNVST(sink.packets)
    }

    func testRealScumHeaderWatcherAndFastTouchSafety() async throws {
        let store = ScumArkHudStore()
        let (bridge, sink) = makeBridgeAndSink()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge, touchProvisioned: true)
        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.testOverrideSafeAreaInsets = UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47)
        canvas.layoutIfNeeded()

        func makeSyntheticScumFrame(whiteHeader: Bool, brightItems: Bool, darkSides: Bool, brightSky: Bool = false) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pb), kCVReturnSuccess)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            defer { CVPixelBufferUnlockBaseAddress(buf, []) }
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<180 {
                let ny = Double(y) / 180.0
                for x in 0..<320 {
                    let nx = Double(x) / 320.0
                    var v: UInt8 = 18 // dark barracks interior
                    if brightSky && ny < 0.35 { v = 220 }
                    if darkSides && ((nx <= 0.22 && ny >= 0.44) || (nx >= 0.78 && ny >= 0.48)) { v = 8 }
                    // Realistic bright gear icons in top-left y: 0.16..0.42 (high variance that broke old watcher!)
                    if brightItems && nx >= 0.03 && nx <= 0.20 && ny >= 0.16 && ny <= 0.42 {
                        v = ((x + y) % 2 == 0) ? 165 : 22
                    }
                    // Real SCUM white INVENTORY tab header strip
                    if whiteHeader && nx >= 0.015 && nx <= 0.115 && ny >= 0.012 && ny <= 0.036 {
                        v = 215
                    }
                    let o = y * bpr + x * 4
                    ptr[o] = v; ptr[o + 1] = v; ptr[o + 2] = v; ptr[o + 3] = 255
                }
            }
            return buf
        }

        // 1. Dark room FPS frame & bright sky FPS frame must NEVER false-trigger container watcher
        store.armPostInteractContainerHelper()
        let t0 = ProcessInfo.processInfo.systemUptime
        let darkRoom = try makeSyntheticScumFrame(whiteHeader: false, brightItems: false, darkSides: true)
        let brightSky = try makeSyntheticScumFrame(whiteHeader: false, brightItems: false, darkSides: false, brightSky: true)
        store.inventoryWatcher.ingestPixelBuffer(darkRoom, now: t0 + 0.05)
        store.inventoryWatcher.ingestPixelBuffer(darkRoom, now: t0 + 0.30)
        store.inventoryWatcher.ingestPixelBuffer(brightSky, now: t0 + 0.55)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.overlayMode, .fps, "FPS dark/bright frames must not false-trigger inventory mode")

        // 2. Real SCUM Inventory screen appearing in a DARK room (low diffL + high icon variance!) MUST trigger!
        let realScumInvInDarkRoom = try makeSyntheticScumFrame(whiteHeader: true, brightItems: true, darkSides: true)
        store.inventoryWatcher.ingestPixelBuffer(realScumInvInDarkRoom, now: t0 + 0.85)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(store.overlayMode, .inventory, "Real SCUM white INVENTORY header + dark lower columns must auto-switch even in a dark room")

        // 3. Fast flick timed drag (85ms) + rapid tap must leave zero stuck mouse buttons
        sink.reset()
        canvas.simulateTimedDirectFingerDrag(
            from: CGPoint(x: 310, y: 120),
            to: CGPoint(x: 610, y: 120),
            durationMs: 85,
            steps: 4
        )
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertTrue(store.dispatcher.activeHeldMouseButtons.isEmpty, "Fast 85ms timed drag must release LMB cleanly")
        XCTAssertFalse(canvas.isDirectDragActive)

        // 4. Fast multi-touch race: sprint joystick + fire -> instant Tab open must NOT leak W/LMB OR drop Tab!
        store.returnToFpsWithoutKey()
        canvas.syncFromStore()
        sink.reset()
        canvas.simulateJoystickDrag(origin: CGPoint(x: 170, y: 280), to: CGPoint(x: 170, y: 210))
        canvas.simulateButtonDown(.fireRight)
        XCTAssertTrue(canvas.isStickActive)
        store.triggerInventoryTab(ignoreDebounce: true)
        canvas.syncFromStore()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(store.overlayMode, .inventory)
        XCTAssertFalse(canvas.isStickActive, "Mode transition must reset stickActive cleanly")
        XCTAssertTrue(store.dispatcher.activeHeldKeyNames.isEmpty, "Zero stuck keys after sprint->Tab race: \(store.dispatcher.activeHeldKeyNames)")
        XCTAssertTrue(store.dispatcher.activeHeldMouseButtons.isEmpty, "Zero stuck mouse buttons after fire->Tab race")
        let decodedKeyEvents = sink.packets.compactMap { decodeKeyEvent($0.data) }
        let tabDownCount = decodedKeyEvents.filter { $0.vk == 0x09 && $0.type == 3 }.count
        XCTAssertEqual(tabDownCount, 1, "Tab down must be delivered cleanly during sprint->Tab race")

        // 5. Rapid 15ms 2-slot tapping must emit 2 distinct MouseDown events (Tap #2 must NEVER be swallowed!)
        sink.reset()
        store.dispatcher.tapMouse(1)
        try await Task.sleep(nanoseconds: 15_000_000)
        store.dispatcher.tapMouse(1)
        try await Task.sleep(nanoseconds: 120_000_000)
        let mouseDownCount = sink.packets.filter { decodePacketType($0.data) == 8 }.count
        XCTAssertEqual(mouseDownCount, 2, "Rapid 15ms two-slot tapping must emit 2 distinct MouseDown packets")
        XCTAssertTrue(store.dispatcher.activeHeldMouseButtons.isEmpty)

        // 6. Aggressive 70pt forward sprint must NOT falsely trigger Auto-Run Lock (requires deliberate >91pt upward slide)
        store.returnToFpsWithoutKey()
        canvas.syncFromStore()
        canvas.simulateJoystickDrag(origin: CGPoint(x: 170, y: 280), to: CGPoint(x: 170, y: 210))
        canvas.simulateJoystickRelease()
        XCTAssertFalse(store.autoRunActive, "Normal 70pt sprint push must NOT accidentally trigger KHÓA CHẠY Auto-Run")

        // 7. Holding C button in Clean Minimal HUD must emit SCUM's real Prone key X (0x58), NOT Z (0x5A)!
        sink.reset()
        canvas.simulateButtonDown(.crouch)
        try await Task.sleep(nanoseconds: 360_000_000)
        canvas.simulateButtonUp(.crouch)
        try await Task.sleep(nanoseconds: 90_000_000)
        let proneKeyEvents = sink.packets.compactMap { decodeKeyEvent($0.data) }
        XCTAssertTrue(proneKeyEvents.contains(where: { $0.vk == 0x58 && $0.type == 3 }), "Hold C must emit SCUM Prone key X (0x58)")
        XCTAssertFalse(proneKeyEvents.contains(where: { $0.vk == 0x5a }), "Hold C must NOT emit Z (0x5A)")

        // 8. 1-tap Detailed Gun/Item Info toggle (ℹ️Xem) holds Ctrl cleanly and releases cleanly
        store.toggleInspectDetailsInfo()
        XCTAssertTrue(store.invCtrlActive)
        XCTAssertTrue(store.dispatcher.activeHeldKeyNames.contains("ctrl"))
        store.toggleInspectDetailsInfo()
        XCTAssertFalse(store.invCtrlActive)
        XCTAssertTrue(store.dispatcher.activeHeldKeyNames.isEmpty)

        try assertAllPacketsValidForNativeNVST(sink.packets)
    }

    func testArkMobileCameraFeelAndZeroSlamRecovery() async throws {
        let store = ScumArkHudStore()
        let (bridge, sink) = makeBridgeAndSink()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge, touchProvisioned: true)
        store.settings.cleanMinimalHud = true
        store.settings.arkCameraInertia = true
        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.testOverrideSafeAreaInsets = UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47)
        canvas.layoutIfNeeded()

        // 1. Wide-open ARK center-right camera swipe canvas (x: 325..635pt) must have ZERO overlapping action buttons!
        let frames = canvas.renderedButtonFrames
        XCTAssertEqual(Set(frames.keys), [.fireRight, .interact, .ads, .jump, .crouch, .reload, .inventoryTab, .mapToggle])
        let cameraCanvasRect = CGRect(x: 325, y: 60, width: 305, height: 280)
        for (id, frame) in frames {
            XCTAssertFalse(
                frame.intersects(cameraCanvasRect),
                "Clean ARK button \(id.rawValue) (\(frame)) must stay tucked on outer-right edge outside camera swipe canvas!"
            )
        }

        // 2. Single 160pt ARK horizontal thumb swipe -> ~150..240° smooth turn over RELIABLE channel, ZERO attack clicks, ZERO vertical pitch drift!
        store.syncPlayerHeading(0)
        sink.reset()
        canvas.simulateArkCameraSwipe(dxPts: 160, dyPts: 0, steps: 10, withInertia: true)
        try await Task.sleep(nanoseconds: 420_000_000)

        let arkMoveEvents = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        let totalRawDx = arkMoveEvents.reduce(0) { $0 + Int($1.dx) }
        let totalRawDy = arkMoveEvents.reduce(0) { $0 + Int($1.dy) }
        let approxDegrees = Double(totalRawDx) * 0.171
        XCTAssertGreaterThan(approxDegrees, 150.0, "One 160pt ARK swipe must turn effortlessly >=150° (got \(approxDegrees)°)")
        XCTAssertLessThan(approxDegrees, 270.0, "One 160pt ARK swipe must stay controlled <270° (got \(approxDegrees)°)")
        XCTAssertEqual(totalRawDy, 0, "Horizontal ARK swipe must have ZERO vertical top-to-bottom pitch drift")
        XCTAssertTrue(sink.packets.allSatisfy(\.reliable), "ARK camera rotation must travel over reliable ordered channel (zero UDP stutter!)")
        let strayMouseDown = sink.packets.filter { decodePacketType($0.data) == 8 }.count
        XCTAssertEqual(strayMouseDown, 0, "Rotating camera must emit ZERO attack/LMB clicks")

        // 3. Diagonal swipe must apply 0.56x horizon-stabilized vertical damping (no wild top-to-bottom pitch!)
        sink.reset()
        canvas.simulateArkCameraSwipe(dxPts: 100, dyPts: 100, steps: 8, withInertia: false)
        try await Task.sleep(nanoseconds: 220_000_000)
        let diagEvents = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        let diagDx = abs(diagEvents.reduce(0) { $0 + Int($1.dx) })
        let diagDy = abs(diagEvents.reduce(0) { $0 + Int($1.dy) })
        XCTAssertGreaterThan(diagDx, 500)
        XCTAssertLessThan(Double(diagDy), Double(diagDx) * 0.65, "Vertical pitch must stay damped (~0.56x) relative to horizontal yaw")

        // 4. Automatic Inventory -> FPS exit recovery: if SCUM closes Inventory externally (Esc / hit / walk away),
        //    watcher sees menu disappear for 3 frames and automatically returns HUD to .fps!
        func makeFrame(inventoryOpen: Bool) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pb), kCVReturnSuccess)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            defer { CVPixelBufferUnlockBaseAddress(buf, []) }
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<180 {
                let ny = Double(y) / 180.0
                for x in 0..<320 {
                    let nx = Double(x) / 320.0
                    var v: UInt8 = 75
                    if inventoryOpen {
                        if (nx <= 0.22 && ny >= 0.44) || (nx >= 0.78 && ny >= 0.48) { v = 8 }
                        if nx >= 0.015 && nx <= 0.115 && ny >= 0.012 && ny <= 0.036 { v = 215 }
                        if nx >= 0.015 && nx <= 0.115 && ny >= 0.050 && ny <= 0.095 { v = 30 }
                    }
                    let o = y * bpr + x * 4
                    ptr[o] = v; ptr[o + 1] = v; ptr[o + 2] = v; ptr[o + 3] = 255
                }
            }
            return buf
        }

        store.enterInventoryTouchWithoutKey(autoDetected: true)
        XCTAssertEqual(store.overlayMode, .inventory)
        let invFrame = try makeFrame(inventoryOpen: true)
        let fpsFrame = try makeFrame(inventoryOpen: false)
        let baseT = ProcessInfo.processInfo.systemUptime
        store.inventoryWatcher.ingestPixelBuffer(invFrame, now: baseT + 0.35) // Confirm SCUM menu appeared
        store.inventoryWatcher.ingestPixelBuffer(fpsFrame, now: baseT + 0.75) // Absent #1
        store.inventoryWatcher.ingestPixelBuffer(fpsFrame, now: baseT + 1.15) // Absent #2
        store.inventoryWatcher.ingestPixelBuffer(fpsFrame, now: baseT + 1.55) // Absent #3 -> auto-exit!
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(store.overlayMode, .fps, "HUD must automatically return to .fps when SCUM Inventory UI closes externally!")

        try assertAllPacketsValidForNativeNVST(sink.packets)
    }

    func testArkSettingsPresetsCustomTuningAndCleanLayoutEdit() async throws {
        // 1. Backwards-compatible decoding of legacy empty JSON + full Codable round-trip of all new ARK settings
        let legacyDecoded = try JSONDecoder().decode(ScumArkSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacyDecoded.verticalLookRatio, 0.56, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.arkInertiaStrength, 1.0, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.leftStickZoneWidth, 0.38, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.holdActionDelaySec, 0.30, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.directHoldDeadzonePt, 9.5, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.directRightClickHoldSec, 0.48, accuracy: 0.001)
        XCTAssertTrue(legacyDecoded.autoExitInventoryVision)

        var custom = ScumArkSettings()
        custom.verticalLookRatio = 0.34
        custom.arkInertiaStrength = 1.35
        custom.leftStickZoneWidth = 0.44
        custom.holdActionDelaySec = 0.24
        custom.directHoldDeadzonePt = 13.0
        custom.directRightClickHoldSec = 0.62
        custom.autoExitInventoryVision = false
        let encoded = try JSONEncoder().encode(custom)
        let roundTrip = try JSONDecoder().decode(ScumArkSettings.self, from: encoded)
        XCTAssertEqual(roundTrip, custom, "All custom ARK HUD settings must survive JSON persistence identically")

        // 2. One-tap ARK Control Presets & Reset-All behavior (preserving user's Map sector!)
        let store = ScumArkHudStore()
        let (bridge, sink) = makeBridgeAndSink()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge, touchProvisioned: true)
        store.settings = ScumArkSettings()
        store.settings.currentMapSector = "C3"

        store.applyControlPreset(.fastPvP)
        XCTAssertEqual(store.settings.fpsSensitivity, 2.35, accuracy: 0.001)
        XCTAssertEqual(store.settings.verticalLookRatio, 0.50, accuracy: 0.001)
        XCTAssertTrue(store.settings.arkCameraInertia)

        store.applyControlPreset(.precisionAim)
        XCTAssertEqual(store.settings.fpsSensitivity, 1.15, accuracy: 0.001)
        XCTAssertFalse(store.settings.arkCameraInertia)

        store.applyControlPreset(.arkBalanced)
        XCTAssertEqual(store.settings.fpsSensitivity, 1.65, accuracy: 0.001)
        XCTAssertEqual(store.settings.verticalLookRatio, 0.56, accuracy: 0.001)
        XCTAssertTrue(store.settings.arkCameraInertia)

        store.resetAllSettingsToDefaults()
        XCTAssertEqual(store.settings.currentMapSector, "C3", "Resetting HUD defaults must preserve user's selected SCUM sector")
        XCTAssertEqual(store.settings.fpsSensitivity, 1.65, accuracy: 0.001)

        // 3. Custom verticalLookRatio slider genuinely governs Y/X camera turn ratio
        let canvas = ScumArkTouchCanvasView(store: store)
        canvas.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        canvas.testOverrideSafeAreaInsets = UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47)
        canvas.layoutIfNeeded()

        store.settings.verticalLookRatio = 0.30
        sink.reset()
        canvas.simulateArkCameraSwipe(dxPts: 100, dyPts: 100, steps: 6, withInertia: false)
        try await Task.sleep(nanoseconds: 180_000_000)
        let lowYEvents = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        let lowDy = abs(lowYEvents.reduce(0) { $0 + Int($1.dy) })

        store.settings.verticalLookRatio = 0.85
        sink.reset()
        canvas.simulateArkCameraSwipe(dxPts: 100, dyPts: 100, steps: 6, withInertia: false)
        try await Task.sleep(nanoseconds: 180_000_000)
        let highYEvents = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        let highDy = abs(highYEvents.reduce(0) { $0 + Int($1.dy) })
        XCTAssertGreaterThan(Double(highDy), Double(lowDy) * 2.2, "verticalLookRatio slider (0.30 vs 0.85) must proportionally scale vertical pitch")

        // 4. Layout editing keeps the same visible controls as the clean FPS HUD.
        store.settings.cleanMinimalHud = true
        store.settings.showSecondaryLeftButtons = false
        store.isEditingLayout = true
        canvas.syncFromStore()
        XCTAssertEqual(Set(canvas.renderedButtonFrames.keys), [.fireRight, .interact, .ads, .jump, .crouch, .reload, .inventoryTab, .mapToggle])
        store.isEditingLayout = false
        canvas.syncFromStore()

        // 5. Disabling autoExitInventoryVision prevents automatic .inventory -> .fps exit
        store.settings.autoExitInventoryVision = false
        store.enterInventoryTouchWithoutKey(autoDetected: false)
        XCTAssertEqual(store.overlayMode, .inventory)
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pb), kCVReturnSuccess)
        let blankFps = try XCTUnwrap(pb)
        let now = ProcessInfo.processInfo.systemUptime
        store.inventoryWatcher.ingestPixelBuffer(blankFps, now: now + 0.4)
        store.inventoryWatcher.ingestPixelBuffer(blankFps, now: now + 0.8)
        store.inventoryWatcher.ingestPixelBuffer(blankFps, now: now + 1.2)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(store.overlayMode, .inventory, "With autoExitInventoryVision=false, HUD must stay in .inventory")

        try assertAllPacketsValidForNativeNVST(sink.packets)
    }

    func testLootGpsProCompassDeadReckoningAndMapCalibration() async throws {
        // 1. Sub-sector grid -> sector code mapping & formatting helpers
        XCTAssertEqual(ScumLootIntelligenceDB.sectorCode(forGridX: 0.2, gridY: 0.2), "D4")
        XCTAssertEqual(ScumLootIntelligenceDB.sectorCode(forGridX: 4.8, gridY: 0.2), "D0")
        XCTAssertEqual(ScumLootIntelligenceDB.sectorCode(forGridX: 0.2, gridY: 4.8), "Z4")
        XCTAssertEqual(ScumLootIntelligenceDB.sectorCode(forGridX: 4.8, gridY: 4.8), "Z0")
        XCTAssertEqual(ScumLootIntelligenceDB.sectorCode(forGridX: 2.5, gridY: 2.5), "B2")
        XCTAssertEqual(ScumLootIntelligenceDB.formattedDistance(0.42), "420 m")
        XCTAssertEqual(ScumLootIntelligenceDB.formattedDistance(1.456), "1.46 km")
        XCTAssertEqual(ScumLootIntelligenceDB.formattedETA(distanceKm: 0.58, speedMps: 5.8), "~1p 40s")

        let policeC3 = try XCTUnwrap(ScumLootIntelligenceDB.pois.first(where: { $0.id == "police_c3" }))
        let guide = try XCTUnwrap(ScumLootIntelligenceDB.matchingBuildingGuide(for: policeC3))
        XCTAssertEqual(guide.id, "police")

        // 2. Settings persistence for new Loot GPS compass toggle (backwards-compatible with legacy JSON `{}`)
        let legacy = try JSONDecoder().decode(ScumArkSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(legacy.showLootCompassBar)

        // 3. Sub-sector calibration (`setPlayerPosition`) + live Dead-Reckoning GPS countdown across sector border!
        let store = ScumArkHudStore()
        let (bridge, sink) = makeBridgeAndSink()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge, touchProvisioned: true)
        store.settings = ScumArkSettings()
        store.settings.preferredLootNeed = .policeEarlyGuns

        // Place player just South of C3/B3 border (gridY = 2.08 -> sector B3) facing straight North (0°) toward police_c3 (1.45, 1.55)
        store.setPlayerPosition(gridX: 1.45, gridY: 2.08, headingDeg: 0, showFeedback: false)
        XCTAssertEqual(store.settings.currentMapSector, "B3")
        XCTAssertTrue(store.hasPrecisePlayerPosition)
        XCTAssertTrue(store.headingCalibrated)

        store.pinLootRoute(ScumLootIntelligenceDB.route(fromGridX: 1.45, gridY: 2.08, to: policeC3))
        let initialDist = try XCTUnwrap(store.pinnedLootWaypoint?.distanceKm)
        XCTAssertEqual(initialDist, 0.53 * ScumLootIntelligenceDB.kmPerSector, accuracy: 0.02)

        // Sprint straight North via Auto-Run for 60 simulated seconds (6.2 m/s * 60s = 372 m -> crosses B3 -> C3!)
        store.setAutoRun(true)
        store.advanceDeadReckoning(dt: 60.0)
        let afterDist = try XCTUnwrap(store.pinnedLootWaypoint?.distanceKm)
        XCTAssertLessThan(afterDist, initialDist - 0.34, "Running straight toward POI must count down live distance (~372 m)")
        XCTAssertGreaterThan(afterDist, initialDist - 0.40)
        XCTAssertEqual(store.settings.currentMapSector, "C3", "Crossing gridY < 2.0 while sprinting North must auto-update sector B3 -> C3")

        // 4. Multi-stop next-POI chaining skips already-visited POI cleanly
        let firstPoiId = store.pinnedLootWaypoint?.poi.id
        store.pinNextNearestLootStop()
        let nextPoiId = store.pinnedLootWaypoint?.poi.id
        XCTAssertNotNil(nextPoiId)
        XCTAssertNotEqual(nextPoiId, firstPoiId, "pinNextNearestLootStop must advance to the next distinct nearest POI")

        // 5. Direct Map (M) POI overlay filters & concise short labels (zero overlap, zero emojis)
        XCTAssertTrue(ScumLootIntelligenceDB.pois.allSatisfy { !$0.shortLabel.isEmpty && $0.shortLabel.count <= 14 })
        XCTAssertEqual(ScumLootIntelligenceDB.pois.filter { ScumMapOverlayFilter.traders.matches($0) }.count, 4)
        XCTAssertGreaterThanOrEqual(ScumLootIntelligenceDB.pois.filter { ScumMapOverlayFilter.policeGuns.matches($0) }.count, 8)
        XCTAssertTrue(ScumLootIntelligenceDB.pois.filter { ScumMapOverlayFilter.hidden.matches($0) }.isEmpty)

        store.releaseAllInputs()
        try assertAllPacketsValidForNativeNVST(sink.packets)
    }

    func testVipHackEngineAimbotEspNoRecoilRapidFireAndDigitalScope() async throws {
        let store = ScumArkHudStore()
        let (bridge, sink) = makeBridgeAndSink()
        store.configureForSession(gameTitle: "SCUM", inputBridge: bridge, touchProvisioned: true)
        store.settings = ScumArkSettings()

        // 1. Enable Full PvP Hack Combo + 4x Digital Scope
        store.applyFullPvpHackCombo()
        store.settings.hackDigitalScopeMode = .always4x
        store.selectRecoilWeaponPreset(.ak47)
        store.syncHackEngineState()
        XCTAssertGreaterThanOrEqual(store.activeHackCount, 7)
        XCTAssertTrue(store.aimbotVisionSensor.isEnabled)

        // 2. Feed a real 320x180 CVPixelBuffer with an enemy silhouette slightly right of crosshair (nx: 0.53..0.57, ny: 0.42..0.58)
        var pbOpt: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pbOpt),
            kCVReturnSuccess
        )
        let pb = try XCTUnwrap(pbOpt)
        CVPixelBufferLockBaseAddress(pb, [])
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let ptr = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                let nx = Double(x) / Double(w)
                let ny = Double(y) / Double(h)
                let isTarget = (nx >= 0.53 && nx <= 0.57 && ny >= 0.42 && ny <= 0.58)
                let c: UInt8 = isTarget ? 225 : 42
                let o = y * bpr + x * 4
                ptr[o] = c; ptr[o + 1] = c; ptr[o + 2] = c; ptr[o + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        store.aimbotVisionSensor.ingestPixelBuffer(pb, timestamp: 100.0, force: true)
        let targets = store.aimbotVisionSensor.currentTargets()
        XCTAssertFalse(targets.isEmpty, "Vision Aimbot sensor must detect enemy silhouette inside center FOV")
        let primary = try XCTUnwrap(targets.first)
        XCTAssertGreaterThan(primary.headPointNorm.x, 0.51, "Detected target head X must lie right of center crosshair (0.50)")
        XCTAssertLessThan(primary.headPointNorm.y, 0.50, "Detected target head Y must lie above center crosshair (0.50)")
        let scopeImage = store.aimbotVisionSensor.currentScopeImage()
        XCTAssertNotNil(scopeImage, "4x Digital Sniper Scope must extract an 88x88 magnified CGImage from CVPixelBuffer center")
        XCTAssertEqual(scopeImage?.width, 88)
        XCTAssertEqual(scopeImage?.height, 88)

        store.detectedTargets = targets

        // 3. Test 60Hz Aimbot + AK-47 No-Recoil while holding Fire button
        sink.reset()
        store.setCombatFireHeld(true)
        store.stepCombatHackTick(now: 100.02)
        store.stepCombatHackTick(now: 100.04)
        let moveEvents = sink.packets.compactMap { decodeMouseMoveEvent($0.data) }
        XCTAssertFalse(moveEvents.isEmpty, "Aimbot + No-Recoil tick must dispatch relative mouse deltas")
        let totalDx = moveEvents.reduce(0) { $0 + Int($1.dx) }
        let totalDy = moveEvents.reduce(0) { $0 + Int($1.dy) }
        XCTAssertGreaterThan(totalDx, 0, "Aimbot must pull crosshair right (+dx) toward target at x~0.55")
        XCTAssertNotEqual(totalDy, 0, "No-Recoil + Aimbot must apply vertical mouse compensation")

        // 4. Test Rapid-Fire (~18 CPS pulse) while holding Fire
        store.settings.hackRapidFireEnabled = true
        sink.reset()
        store.stepCombatHackTick(now: 101.00)
        store.stepCombatHackTick(now: 101.04)
        store.setCombatFireHeld(false)

        // 5. Test Auto-Spam F (25Hz fast-loot macro)
        sink.reset()
        store.setInteractButtonHeld(true)
        store.stepCombatHackTick(now: 102.10)
        store.setInteractButtonHeld(false)
        let fKeyEvents = sink.packets.compactMap { decodeKeyboardEvent($0.data) }.filter { $0.vk == 0x46 }
        XCTAssertGreaterThanOrEqual(fKeyEvents.count, 3, "Auto-Spam F must pulse multiple F key events while held")

        // 6. Disable All Hacks resets count cleanly to 0
        store.disableAllHacks()
        XCTAssertEqual(store.activeHackCount, 0)
        XCTAssertFalse(store.aimbotVisionSensor.isEnabled)

        store.releaseAllInputs()
        try assertAllPacketsValidForNativeNVST(sink.packets)
    }
}

#endif
