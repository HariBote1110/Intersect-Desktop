import Foundation
import Testing
import IntersectUnattend

private func script(_ keyboard: WindowsKeyboardLayout) -> String {
    UnattendGenerator.firstLogonScript(
        WindowsInstallOptions(
            imageIndex: 6,
            uiLanguage: "ja-JP",
            inputLocale: keyboard == .japanese ? "0411:00000411" : "0409:00000409",
            keyboard: keyboard,
            timeZone: "Tokyo Standard Time",
            computerName: "INTERSECT-VM",
            userName: "yuki",
            password: "secret"
        )
    )
}

@Test func firstLogonUsesCRLFOnly() {
    let text = script(.us)
    var bareLF = 0
    var previous: UInt32 = 0
    for scalar in text.unicodeScalars {
        if scalar.value == 0x0A && previous != 0x0D { bareLF += 1 }
        previous = scalar.value
    }
    #expect(bareLF == 0)
    #expect(text.unicodeScalars.contains { $0.value == 0x0D })
}

@Test func firstLogonIsASCII() {
    #expect(script(.japanese).unicodeScalars.allSatisfy { $0.value < 128 })
}

@Test func firstLogonInstallsGuestToolsFromTheDriveArgument() {
    #expect(script(.us).contains("call %1\\GuestTools\\install.cmd"))
}

@Test func firstLogonRemovesPantherAnswerFiles() {
    let text = script(.us)
    #expect(text.contains("%WINDIR%\\Panther\\unattend.xml"))
    #expect(text.contains("%WINDIR%\\Panther\\unattend-original.xml"))
    #expect(text.contains("%WINDIR%\\Panther\\Unattend\\*.xml"))
}

@Test func firstLogonDisablesAutoLogon() {
    let text = script(.us)
    #expect(text.contains("DefaultPassword"))
    #expect(text.contains("AutoAdminLogon"))
}

@Test func firstLogonWritesTheDoneMarker() {
    #expect(script(.us).contains("%ProgramData%\\Intersect\\first-logon.done"))
}

@Test func japaneseKeyboardWritesI8042Overrides() {
    let text = script(.japanese)
    #expect(text.contains("Services\\i8042prt\\Parameters"))
    #expect(text.contains("LayerDriver JPN"))
    #expect(text.contains("kbd106.dll"))
    #expect(text.contains("OverrideKeyboardIdentifier"))
    #expect(text.contains("PCAT_106KEY"))
    #expect(text.contains("OverrideKeyboardSubtype /t REG_DWORD /d 2"))
    #expect(text.contains("OverrideKeyboardType /t REG_DWORD /d 7"))
}

@Test func usKeyboardSkipsI8042Overrides() {
    let text = script(.us)
    #expect(!text.contains("i8042prt"))
    #expect(!text.contains("kbd106.dll"))
}

@Test func eachStepIsRemCommented() {
    let lines = script(.japanese).components(separatedBy: "\r\n")
    #expect(lines.filter { $0.hasPrefix("REM") }.count >= 5)
}
