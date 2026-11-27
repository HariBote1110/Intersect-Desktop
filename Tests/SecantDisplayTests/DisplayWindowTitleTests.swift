import Testing

@testable import SecantDisplay

@Suite("Display window title")
@MainActor
struct DisplayWindowTitleTests {
    @Test("The title names the product and the guest frame size")
    func titleCarriesSize() {
        #expect(DisplayWindowController.windowTitle(width: 1024, height: 768) == "Secant Engine — 1024×768")
    }

    @Test("A small frame gives its own size in the title")
    func smallFrame() {
        #expect(DisplayWindowController.windowTitle(width: 640, height: 480) == "Secant Engine — 640×480")
    }
}
