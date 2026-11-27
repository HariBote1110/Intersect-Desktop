import Testing

@testable import SecantCore

@Suite("Control FIFO names for the Japanese keyboard keys")
struct ControlCommandKeyNameTests {
    @Test("lang1 and lang2 map to the Keyboard/Keypad LANG usages 0x90 and 0x91")
    func languageKeyNames() {
        #expect(KeyTable.keyUsage(for: "lang1") == 0x90)
        #expect(KeyTable.keyUsage(for: "lang2") == 0x91)
    }

    @Test("kana is an alias of lang1 and eisu is an alias of lang2")
    func languageKeyAliases() {
        #expect(KeyTable.keyUsage(for: "kana") == KeyTable.keyUsage(for: "lang1"))
        #expect(KeyTable.keyUsage(for: "eisu") == KeyTable.keyUsage(for: "lang2"))
    }

    @Test("intl1 through intl5 map to the International usages 0x87 through 0x8B")
    func internationalKeyNames() {
        #expect(KeyTable.keyUsage(for: "intl1") == 0x87)
        #expect(KeyTable.keyUsage(for: "intl2") == 0x88)
        #expect(KeyTable.keyUsage(for: "intl3") == 0x89)
        #expect(KeyTable.keyUsage(for: "intl4") == 0x8A)
        #expect(KeyTable.keyUsage(for: "intl5") == 0x8B)
    }

    @Test("The names parse as key commands with no modifiers")
    func parsedAsKeyCommands() {
        #expect(ControlCommand.parse("key kana") == .key(modifiers: [], usage: 0x90))
        #expect(ControlCommand.parse("key eisu") == .key(modifiers: [], usage: 0x91))
    }
}
