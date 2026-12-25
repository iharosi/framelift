// SPDX-License-Identifier: AGPL-3.0-only
import Darwin
import Foundation

/// One controller state from the local feed of Finally the Controller Works (switch2mac).
struct Switch2State: Equatable {
    var buttons: UInt32 = 0
    var left = SIMD2<Float>.zero, right = SIMD2<Float>.zero  // -1...1, +y = up
    var l2: UInt8 = 0, r2: UInt8 = 0
    var gyro = SIMD3<Int16>.zero, accel = SIMD3<Int16>.zero

    // By position, not by label: B is the bottom button like Cross. ZL and ZR arrive as triggers.
    private static let mapping: [(UInt32, ControllerSnapshot.Buttons)] = [
        (0x4, .cross), (0x8, .circle), (0x1, .square), (0x2, .triangle),
        (0x2_0000, .up), (0x1_0000, .down), (0x8_0000, .left), (0x4_0000, .right),
        (0x40_0000, .l1), (0x40, .r1), (0x800, .l3), (0x400, .r3),
        (0x200, .options), (0x100, .share), (0x1000, .ps),  // Plus, Minus, Home
        (0x2000, .touchpad),  // Capture
    ]

    init() {}

    /// "S2B1", sequence, buttons, four stick floats, two triggers, battery, gyro, accelerometer. Little-endian.
    init?(packet: [UInt8]) {
        guard packet.count == 44, packet.starts(with: Array("S2B1".utf8)) else { return nil }
        func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(packet[at + $1]) << (8 * UInt32($1)) } }
        func i16(_ at: Int) -> Int16 { Int16(bitPattern: UInt16(packet[at]) | UInt16(packet[at + 1]) << 8) }
        let sticks = [12, 16, 20, 24].map { Float(bitPattern: u32($0)) }
        guard sticks.allSatisfy(\.isFinite) else { return nil }
        buttons = u32(8)
        left = SIMD2(sticks[0], sticks[1])
        right = SIMD2(sticks[2], sticks[3])
        l2 = packet[28]
        r2 = packet[29]
        gyro = SIMD3(i16(32), i16(34), i16(36))
        accel = SIMD3(i16(38), i16(40), i16(42))
    }

    var snapshot: ControllerSnapshot {
        func axis(_ value: Float) -> Int16 { Int16(min(max(value, -1), 1) * 32767) }
        var s = ControllerSnapshot()
        for (bit, button) in Self.mapping where buttons & bit != 0 { s.buttons.insert(button) }
        s.leftX = axis(left.x)
        s.leftY = axis(-left.y)
        s.rightX = axis(right.x)
        s.rightY = axis(-right.y)
        s.l2 = l2
        s.r2 = r2
        return s
    }

    /// Radians per second and g in the SDL frame. Scales and axes match SDL's Switch 2 driver.
    var motion: (gyro: SIMD3<Float>, accel: SIMD3<Float>) {
        func frame(_ v: SIMD3<Int16>, _ range: Float) -> SIMD3<Float> {
            SIMD3(Float(v.x), Float(v.z), -Float(v.y)) * (range / 32767)
        }
        return (frame(gyro, 34.8), frame(accel, 8))
    }
}

/// Reads Switch 2 controllers from Finally the Controller Works over loopback UDP. macOS exposes that app's virtual
/// gamepad as HID only, not through GameController, and the feed also carries motion and rumble.
/// Not thread-safe: call from the queue passed to `init` only.
final class Switch2Bridge {
    static let players = 4
    static let helloInterval: TimeInterval = 2  // The app forgets listeners after 30 s
    static let lostAfter: TimeInterval = 1
    static let rumbleSpacing: TimeInterval = 0.02
    static let rumbleRefresh: TimeInterval = 0.2  // The app stops rumble after 0.5 s of silence

    struct Player {
        var name = "Switch 2 controller"
        var state = Switch2State()
        var received: TimeInterval
    }

    private(set) var connected: [Int: Player] = [:]
    /// Player and whether a button went down in this update.
    var onState: ((Int, Bool) -> Void)?
    var onRename: ((Int) -> Void)?
    var onLost: ((Int) -> Void)?

    private let basePort: UInt16
    private let fd: Int32
    private let source: DispatchSourceRead
    private var names: [Int: String] = [:]
    private var lastHello = -TimeInterval.infinity
    private var rumble: (strong: UInt8, weak: UInt8) = (0, 0)
    private var lastRumble = -TimeInterval.infinity

    init?(queue: DispatchQueue, basePort: UInt16 = 24800) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var address = Self.loopback(port: 0)
        let bound = Self.withSockaddr(&address) { bind(fd, $0, $1) }
        guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            return nil
        }
        self.fd = fd
        self.basePort = basePort
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in self?.receive() }
        source.resume()
    }

    deinit { source.cancel() }

    /// Call regularly: keeps the subscription alive and notices controllers that went away.
    func poll(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if now - lastHello >= Self.helloInterval {
            lastHello = now
            for player in 0..<Self.players { send(Array("S2H1".utf8), to: player) }
        }
        for (player, value) in connected where now - value.received > Self.lostAfter {
            connected[player] = nil
            onLost?(player)
        }
    }

    func setRumble(player: Int, left: Float, right: Float, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        func level(_ value: Float) -> UInt8 { UInt8(min(max(value, 0), 1) * 255) }
        let next = (strong: level(left), weak: level(right))
        let silent = next == (0, 0)
        if next == rumble {
            guard !silent, now - lastRumble >= Self.rumbleRefresh else { return }
        } else {
            guard silent || now - lastRumble >= Self.rumbleSpacing else { return }
        }
        rumble = next
        lastRumble = now
        send(Array("S2R1".utf8) + [next.strong, next.weak], to: player)
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
            }
            guard count >= 0 else { return }
            let player = Int(UInt16(bigEndian: from.sin_port)) - Int(basePort)
            guard from.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian, (0..<Self.players).contains(player) else { continue }
            handle(Array(buffer[..<count]), player: player)
        }
    }

    private func handle(_ packet: [UInt8], player: Int) {
        if packet.starts(with: Array("S2N1".utf8)) {
            let name = String(decoding: packet.dropFirst(4), as: UTF8.self)
            guard !name.isEmpty, names[player] != name else { return }
            names[player] = name
            guard connected[player] != nil else { return }
            connected[player]?.name = name
            onRename?(player)
        } else if let state = Switch2State(packet: packet) {
            let before = connected[player]?.state.buttons ?? 0
            var value = connected[player] ?? Player(received: 0)
            if let name = names[player] { value.name = name }
            value.state = state
            value.received = ProcessInfo.processInfo.systemUptime
            connected[player] = value
            onState?(player, state.buttons & ~before != 0)
        }
    }

    private func send(_ bytes: [UInt8], to player: Int) {
        var address = Self.loopback(port: basePort + UInt16(player))
        _ = Self.withSockaddr(&address) { sendto(fd, bytes, bytes.count, 0, $0, $1) }
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return address
    }

    private static func withSockaddr<Result>(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}
