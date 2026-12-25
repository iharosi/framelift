// SPDX-License-Identifier: AGPL-3.0-only
import Darwin
import Foundation
import Testing
@testable import Framelift

struct Switch2BridgeTests {
    static func packet(
        buttons: UInt32 = 0, sticks: [Float] = [0, 0, 0, 0], l2: UInt8 = 0, r2: UInt8 = 0, gyro: [Int16] = [0, 0, 0], accel: [Int16] = [0, 0, 0]
    ) -> [UInt8] {
        func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
        return Array("S2B1".utf8) + bytes(UInt32(1)) + bytes(buttons) + sticks.flatMap { bytes($0.bitPattern) }
            + [l2, r2] + bytes(UInt16(3300)) + (gyro + accel).flatMap { bytes($0) }
    }

    @Test func mapsButtonsByPositionAndFlipsSticks() throws {
        let b: UInt32 = 0x4, home: UInt32 = 0x1000, dpadUp: UInt32 = 0x2_0000, l: UInt32 = 0x40_0000
        let state = try #require(Switch2State(packet: Self.packet(buttons: b | home | dpadUp | l, sticks: [1, 1, -0.5, -2], l2: 255, r2: 7)))
        let s = state.snapshot
        #expect(s.buttons == [.cross, .ps, .up, .l1])
        #expect(s.leftX == 32767 && s.leftY == -32767)
        #expect(s.rightX == -16383 && s.rightY == 32767)
        #expect(s.l2 == 255 && s.r2 == 7)
    }

    @Test func motionUsesTheSDLFrame() throws {
        let flat = try #require(Switch2State(packet: Self.packet(gyro: [0, 0, 32767], accel: [0, 0, 4096]))).motion
        #expect(abs(flat.accel.y - 1) < 0.001 && flat.accel.x == 0)
        #expect(abs(flat.gyro.y - 34.8) < 0.001)
    }

    @Test func rejectsMalformedPackets() {
        #expect(Switch2State(packet: []) == nil)
        #expect(Switch2State(packet: Array(Self.packet().dropLast())) == nil)
        #expect(Switch2State(packet: Self.packet(sticks: [.nan, 0, 0, 0])) == nil)
        #expect(Switch2State(packet: Array("XXXX".utf8) + Self.packet().dropFirst(4)) == nil)
    }

    @Test func subscribesReceivesRumblesAndNoticesLoss() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var limit = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        try #require(bound)
        var peer = sockaddr_in()
        func read() -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, 64, 0, $0, &size) }
            }
            return Array(buffer.prefix(max(count, 0)))
        }
        func write(_ bytes: [UInt8]) {
            _ = withUnsafePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes, bytes.count, 0, $0, size) }
            }
        }

        let queue = DispatchQueue(label: "switch2.test")
        let bridge = try #require(Switch2Bridge(queue: queue, basePort: UInt16(bigEndian: address.sin_port)))
        let arrived = DispatchSemaphore(value: 0)
        var presses: [Bool] = [], lost: [Int] = []
        queue.sync {
            bridge.onState = { _, pressed in presses.append(pressed); arrived.signal() }
            bridge.onLost = { lost.append($0) }
            bridge.poll()
        }
        #expect(read() == Array("S2H1".utf8))
        write(Array("S2N1Joy-Con 2 Pair".utf8))
        write(Self.packet(buttons: 4))
        write(Self.packet(buttons: 4))
        for _ in 0..<2 { try #require(arrived.wait(timeout: .now() + 2) == .success) }
        let now = ProcessInfo.processInfo.systemUptime
        queue.sync {
            #expect(presses == [true, false])
            #expect(bridge.connected[0]?.name == "Joy-Con 2 Pair")
            bridge.setRumble(player: 0, left: 1, right: 0, now: now)
            bridge.setRumble(player: 0, left: 1, right: 0, now: now + 0.1)
            bridge.setRumble(player: 0, left: 1, right: 0, now: now + 0.25)
            bridge.setRumble(player: 0, left: 0, right: 0, now: now + 0.251)
        }
        let on = Array("S2R1".utf8) + [255, 0], off = Array("S2R1".utf8) + [0, 0]
        #expect([read(), read(), read()] == [on, on, off])
        queue.sync { bridge.poll(now: now + 5) }
        #expect(lost == [0] && queue.sync { bridge.connected.isEmpty })
    }
}
