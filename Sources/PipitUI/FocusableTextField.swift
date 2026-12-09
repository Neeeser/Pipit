import AppKit
import SwiftUI

/// A plain text field that takes the keys itself when asked.
///
/// The meetings window's two search fields use it. `@FocusState` dropped a
/// request made before its field was in the window, and it does not see an
/// AppKit view, such as a transcript paragraph, take the keys, so asking again
/// for a field it already counted as focused moved nothing. This field makes
/// itself the window's first responder whenever `wantsFocus` turns true, and
/// sets it back to false once it has.
struct FocusableTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    /// Set by whoever wants the keys in this field; the field clears it. A
    /// field drawn while it is already true takes the keys when it reaches
    /// the window, and one rebuilt for another reason leaves them alone.
    @Binding var wantsFocus: Bool
    var font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)
    /// Return, with whether Shift was held.
    var onSubmit: (_ shift: Bool) -> Void = { _ in }
    /// Delete in an empty field. Returns whether it used the key.
    var onDeleteWhenEmpty: () -> Bool = { false }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        if field.font != font { field.font = font }
        guard wantsFocus, !context.coordinator.focusPending else { return }
        context.coordinator.focusPending = true
        // After this update: SwiftUI should not be mid-change when the first
        // responder moves, and the request is cleared outside it.
        DispatchQueue.main.async { [weak field, coordinator = context.coordinator] in
            coordinator.focusPending = false
            coordinator.parent.wantsFocus = false
            field?.takeFocus()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// The text field itself.
    final class Field: NSTextField {
        private var waitingForWindow = false

        /// Makes this field the window's first responder with its text
        /// selected, so typing replaces the last search. Asked before it is
        /// in a window, as when the find strip first opens, it waits for one.
        func takeFocus() {
            waitingForWindow = true
            takeFocusIfInWindow()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeFocusIfInWindow()
        }

        private func takeFocusIfInWindow() {
            guard waitingForWindow, let window else { return }
            waitingForWindow = false
            window.makeFirstResponder(self)
            currentEditor()?.selectAll(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusableTextField
        var focusPending = false

        init(parent: FocusableTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit(NSEvent.modifierFlags.contains(.shift))
                return true
            case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty:
                return parent.onDeleteWhenEmpty()
            default:
                return false
            }
        }
    }
}
