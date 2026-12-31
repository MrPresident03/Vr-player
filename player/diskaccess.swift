// macOS asks before an app may read some folders, and shows that question where
// the mouse and the active window are. With the headset on both can be on its
// display, where nobody can answer. Foundation only — also built by `make test`
import Foundation

enum DiskAccess: Equatable {
    case none
    // A folder that macOS may ask about is just about to be read
    case mayAsk
    // Reading takes so long that it has certainly asked
    case asking

    // The folder that macOS asks about before this one can be read; nil — it does
    // not ask. Desktop, Documents, Downloads, iCloud, and every other drive
    static func guarded(_ path: String, home: String) -> String? {
        func within(_ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }
        for name in ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"] {
            let root = home + "/" + name
            if within(root) { return root }
        }
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" { return "/Volumes/" + parts[1] }
        return nil
    }

    // Does the mouse belong to the headset? While the question is coming up it has
    // to be on the monitor. After that whoever wears the headset can go on using
    // the menu, and gets the mouse back on the monitor by taking it off
    static func mouseInHeadset(worn: Bool, hasHeadset: Bool, dialog: Bool, cameras: Bool, access: DiskAccess) -> Bool {
        worn && hasHeadset && !dialog && !cameras && access != .mayAsk
    }
}
