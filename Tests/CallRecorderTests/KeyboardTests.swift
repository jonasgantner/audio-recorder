import AppKit
import XCTest
@testable import CallRecorder

@MainActor private final class KeyboardTestWindow:NSWindow {
    var closeRequested=false
    override var canBecomeKey:Bool { true }
    override func performClose(_ sender:Any?) { closeRequested=true }
}

final class KeyboardTests:XCTestCase {
    /// AppKit dispatch only, in an invisible test window; no OS key injection.
    @MainActor func testSelectAllAndCloseDispatchWhileEditing()throws {
        let application=NSApplication.shared,previousMenu=NSApplication.shared.mainMenu
        ApplicationMenus.install(on:application)
        let window=KeyboardTestWindow(contentRect:NSRect(x:-20_000,y:-20_000,width:300,height:100),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        defer { window.close();application.mainMenu=previousMenu }
        let field=NSTextField(string:"A recording title")
        window.contentView=field;window.makeKey();window.makeFirstResponder(field)
        let editor=try XCTUnwrap(field.currentEditor())
        editor.selectedRange=NSRange(location:3,length:0)
        func command(_ key:String,_ code:UInt16)throws->NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:window.windowNumber,context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:code))
        }
        let menu=try XCTUnwrap(application.mainMenu)
        // Hidden test windows are absent from NSApplication.keyWindow. Bind the
        // field editor/window targets normally resolved by the live responder chain.
        let selectAll=try XCTUnwrap(menu.items.first(where:{$0.title=="Edit"})?.submenu?.items.first(where:{$0.keyEquivalent=="a"}))
        let close=try XCTUnwrap(menu.items.first(where:{$0.title=="File"})?.submenu?.items.first(where:{$0.keyEquivalent=="w"}))
        XCTAssertNil(selectAll.target);XCTAssertNil(close.target)
        selectAll.target=editor;close.target=window
        XCTAssertTrue(menu.performKeyEquivalent(with:try command("a",0)))
        XCTAssertEqual(editor.selectedRange,NSRange(location:0,length:field.stringValue.utf16.count))
        XCTAssertTrue(menu.performKeyEquivalent(with:try command("w",13)))
        XCTAssertTrue(window.closeRequested)
        XCTAssertFalse(window.isVisible)
    }
}
