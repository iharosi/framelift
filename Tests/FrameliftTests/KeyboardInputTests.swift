// SPDX-License-Identifier: AGPL-3.0-only
import Testing
@testable import Framelift

struct KeyboardInputTests {
    @Test func combinesHeldKeysAndReleasesThem() {
        var keyboard = KeyboardInput()
        let up = keyboard.press(126, isRepeat: false), enter = keyboard.press(36, isRepeat: false)
        #expect(up && enter)
        #expect(keyboard.buttons == [.up, .cross])
        let released = keyboard.release(126)
        #expect(released)
        #expect(keyboard.buttons == [.cross])
    }
    @Test func sharedButtonStaysPressedUntilBothKeysAreReleased() {
        var keyboard = KeyboardInput()
        _ = keyboard.press(36, isRepeat: false)
        _ = keyboard.press(76, isRepeat: false)
        _ = keyboard.release(36)
        #expect(keyboard.buttons == [.cross])
        _ = keyboard.release(76)
        #expect(keyboard.buttons.isEmpty)
    }
    @Test func repeatsDoNotPressAgainAfterReleaseAll() {
        var keyboard = KeyboardInput()
        _ = keyboard.press(125, isRepeat: false)
        keyboard.releaseAll()
        let consumed = keyboard.press(125, isRepeat: true)
        #expect(consumed)
        #expect(keyboard.buttons.isEmpty)
    }
    @Test func leavesEscapeAndUnmappedKeysAlone() {
        var keyboard = KeyboardInput()
        let escape = keyboard.press(53, isRepeat: false), released = keyboard.release(53)
        #expect(!escape && !released)
        #expect(keyboard.buttons.isEmpty)
    }
}
