// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// Maps physical keys (macOS virtual key codes) to the buttons needed for PlayStation menus.
struct KeyboardInput {
    static let mapping: [UInt16: ControllerSnapshot.Buttons] = [
        126: .up, 125: .down, 123: .left, 124: .right,
        36: .cross, 76: .cross,  // Return, keypad Enter
        51: .circle,  // Delete (backspace)
        1: .square,  // S
        17: .triangle,  // T
        12: .l1, 14: .r1,  // Q, E
        31: .options,  // O
        8: .share,  // C
        35: .ps,  // P
    ]

    private var held: Set<UInt16> = []

    var buttons: ControllerSnapshot.Buttons {
        held.reduce(into: []) { $0.formUnion(Self.mapping[$1] ?? []) }
    }

    /// Returns false when the key isn't mapped. Repeats are consumed but never press a key again after `releaseAll`.
    mutating func press(_ keyCode: UInt16, isRepeat: Bool) -> Bool {
        guard Self.mapping[keyCode] != nil else { return false }
        if !isRepeat { held.insert(keyCode) }
        return true
    }

    /// Returns false when the key wasn't held.
    mutating func release(_ keyCode: UInt16) -> Bool { held.remove(keyCode) != nil }

    mutating func releaseAll() { held.removeAll() }
}
