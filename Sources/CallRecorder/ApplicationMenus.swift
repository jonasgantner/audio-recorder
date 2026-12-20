import AppKit

/// Accessory apps still need standard menus for AppKit's responder-chain shortcuts.
@MainActor enum ApplicationMenus {
    static func install(on application:NSApplication) {
        let main=NSMenu()
        func submenu(_ title:String)->NSMenu {
            let item=NSMenuItem(title:title,action:nil,keyEquivalent:"")
            let menu=NSMenu(title:title);item.submenu=menu;main.addItem(item)
            return menu
        }
        let app=submenu("Audio Recorder")
        app.addItem(withTitle:"Quit Audio Recorder",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let file=submenu("File")
        file.addItem(withTitle:"Close Window",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        let edit=submenu("Edit")
        edit.addItem(withTitle:"Undo",action:Selector(("undo:")),keyEquivalent:"z")
        let redo=edit.addItem(withTitle:"Redo",action:Selector(("redo:")),keyEquivalent:"z")
        redo.keyEquivalentModifierMask=[.command,.shift]
        edit.addItem(.separator())
        edit.addItem(withTitle:"Cut",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"Paste",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        application.mainMenu=main
    }
}
