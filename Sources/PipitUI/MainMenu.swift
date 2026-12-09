import AppKit

/// The menu bar menu Pipit shows while it has a Dock icon.
///
/// Pipit is driven from its status item and needs no menu bar of its own, but a
/// regular application that never set one shows nothing beside the Apple menu:
/// measured here, the accessibility API reports no menu bar at all for such a
/// process. The standard editing commands are dispatched through this menu too,
/// so without it Cmd-C and Cmd-V do nothing in the API key and speaker name
/// fields.
///
/// Installed whichever policy is in force. An accessory application does not
/// display a menu bar, and the key equivalents keep working either way.
@MainActor
enum MainMenu {
    /// Builds the menu and hands it to `NSApp`.
    ///
    /// `target` owns the items that open Pipit's own windows and the two
    /// searches of the meetings window.
    static func install(
        target: AnyObject, showAbout: Selector, showSettings: Selector, reportProblem: Selector,
        findInTranscript: Selector, searchMeetings: Selector
    ) {
        let bar = NSMenu()
        bar.addItem(
            submenu(
                NSMenu(title: "Pipit"),
                [
                    item("About Pipit", showAbout, target: target),
                    .separator(),
                    item("Settings…", showSettings, ",", target: target),
                    item("Report a Problem…", reportProblem, target: target),
                    .separator(),
                    item("Hide Pipit", #selector(NSApplication.hide(_:)), "h"),
                    hideOthers(),
                    .separator(),
                    item("Quit Pipit", #selector(NSApplication.terminate(_:)), "q"),
                ]
            )
        )
        bar.addItem(
            submenu(
                NSMenu(title: "Edit"),
                [
                    item("Undo", Selector(("undo:")), "z"),
                    redo(),
                    .separator(),
                    item("Cut", #selector(NSText.cut(_:)), "x"),
                    item("Copy", #selector(NSText.copy(_:)), "c"),
                    item("Paste", #selector(NSText.paste(_:)), "v"),
                    item("Select All", #selector(NSText.selectAll(_:)), "a"),
                    .separator(),
                    submenu(
                        NSMenu(title: "Find"),
                        [
                            item("Find in Transcript", findInTranscript, "f", target: target),
                            item("Search Meetings", searchMeetings, "f", [.command, .option], target: target),
                        ]
                    ),
                ]
            )
        )
        let windows = NSMenu(title: "Window")
        bar.addItem(
            submenu(
                windows,
                [
                    item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                    item("Zoom", #selector(NSWindow.performZoom(_:))),
                    .separator(),
                    item("Close", #selector(NSWindow.performClose(_:)), "w"),
                ]
            )
        )
        NSApp.mainMenu = bar
        // macOS keeps the list of open windows at the bottom of this one.
        NSApp.windowsMenu = windows
    }

    private static func submenu(_ menu: NSMenu, _ items: [NSMenuItem]) -> NSMenuItem {
        items.forEach(menu.addItem)
        let holder = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }

    /// An item sent to `target`, or down the responder chain when there is none.
    private static func item(
        _ title: String, _ action: Selector, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }

    private static func redo() -> NSMenuItem {
        item("Redo", Selector(("redo:")), "z", [.command, .shift])
    }

    private static func hideOthers() -> NSMenuItem {
        item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
    }
}
