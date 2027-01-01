import AppKit
import SwiftUI

// 不挂在按钮上的快捷键。退格键（⌫）：⌘⌫ 加入或移出移走篮、⌘⇧⌫ 打开「移到废纸篓…」、表单里 ⌘⌫ 确认。
//
// 不能用 `.keyboardShortcut(.delete, modifiers:)`：键盘上的 ⌫ 发来的字符是 U+007F，SwiftUI 视图里的 `.delete` 只认 U+0008，
// 真按键永远对不上（菜单项不受影响，AppKit 会换算）。换成 KeyEquivalent("\u{7F}") 又会忽略 Shift，⌘⌫ 会触发 ⌘⇧⌫。
// 这里垫一个空 NSView，在 performKeyEquivalent 里按键码和修饰键精确匹配。

extension View {
    /// 按下 ⌫ 加上正好这几个修饰键时执行。正在编辑文字时不拦（⌘⌫ 是「删到行首」）。
    func onDeleteKey(_ modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true,
                     perform action: @escaping @MainActor () -> Void) -> some View {
        background(DeleteKeyCatcher(modifiers: modifiers, enabled: enabled, action: action).accessibilityHidden(true))
    }
}

private struct DeleteKeyCatcher: NSViewRepresentable {
    var modifiers: NSEvent.ModifierFlags
    var enabled: Bool
    var action: @MainActor () -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.modifiers = modifiers
        view.enabled = enabled
        view.action = action
    }

    final class Catcher: NSView {
        var modifiers: NSEvent.ModifierFlags = .command
        var enabled = true
        var action: (@MainActor () -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let pressed = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard enabled, event.keyCode == 51, pressed == modifiers, !(window?.firstResponder is NSText), let action else {
                return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat { action() }
            return true
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// 按下 ⌘ 加这个字母时执行。不用 `.keyboardShortcut`：它要挂在按钮上；也不等列表拿到焦点。正在编辑文字时不拦。
    /// afterTyping：输入框里没有可撤销的字了，也归这里（⌘Z：搜索完应用、卸载了它，焦点还在搜索框里）。
    func onCommandKey(_ letter: String, enabled: Bool = true, afterTyping: Bool = false,
                      perform action: @escaping @MainActor () -> Void) -> some View {
        background(CommandKeyCatcher(letter: letter, enabled: enabled, afterTyping: afterTyping, action: action).accessibilityHidden(true))
    }
}

private struct CommandKeyCatcher: NSViewRepresentable {
    var letter: String
    var enabled: Bool
    var afterTyping: Bool
    var action: @MainActor () -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.letter = letter
        view.enabled = enabled
        view.afterTyping = afterTyping
        view.action = action
    }

    final class Catcher: NSView {
        var letter = ""
        var enabled = true
        var afterTyping = false
        var action: (@MainActor () -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let pressed = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard enabled, pressed == .command, event.charactersIgnoringModifiers?.lowercased() == letter,
                  let action, !typing else { return super.performKeyEquivalent(with: event) }
            if !event.isARepeat { action() }
            return true
        }

        private var typing: Bool {
            guard let t = window?.firstResponder as? NSText else { return false }
            return afterTyping ? t.undoManager?.canUndo == true : true
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
