import Testing
import IntersectUnattend

private func options(
    imageIndex: Int = 6,
    computerName: String = "INTERSECT-VM",
    userName: String = "yuki"
) -> WindowsInstallOptions {
    WindowsInstallOptions(
        imageIndex: imageIndex,
        uiLanguage: "ja-JP",
        inputLocale: "0411:00000411",
        keyboard: .japanese,
        timeZone: "Tokyo Standard Time",
        computerName: computerName,
        userName: userName,
        password: ""
    )
}

@Test func validOptionsHaveNoIssues() {
    #expect(options().issues().isEmpty)
}

@Test func imageIndexMustBePositive() {
    #expect(options(imageIndex: 0).issues() == [.imageIndex])
}

@Test func computerNameAccepts15Characters() {
    #expect(options(computerName: "ABCDEFGHIJKLMNO").issues().isEmpty)
}

@Test func computerNameRejects16Characters() {
    #expect(options(computerName: "ABCDEFGHIJKLMNOP").issues() == [.computerName])
}

@Test func computerNameRejectsEmpty() {
    #expect(options(computerName: "").issues() == [.computerName])
}

@Test func computerNameRejectsAllDigits() {
    #expect(options(computerName: "123456").issues() == [.computerName])
}

@Test func computerNameAllowsHyphenAndMixedDigits() {
    #expect(options(computerName: "vm-01").issues().isEmpty)
}

@Test func computerNameRejectsSpacesAndUnderscores() {
    #expect(options(computerName: "my pc").issues() == [.computerName])
    #expect(options(computerName: "intersect_vm").issues() == [.computerName])
}

@Test func userNameAccepts20Characters() {
    #expect(options(userName: String(repeating: "a", count: 20)).issues().isEmpty)
}

@Test func userNameRejects21Characters() {
    #expect(options(userName: String(repeating: "a", count: 21)).issues() == [.userName])
}

@Test func userNameRejectsEmpty() {
    #expect(options(userName: "").issues() == [.userName])
}

@Test func userNameRejectsEachForbiddenCharacter() {
    for character in "\"/\\[]:;|=,+*?<>@" {
        #expect(options(userName: "a\(character)b").issues() == [.userName], "\(character)")
    }
}

@Test func userNameRejectsTrailingPeriodButAllowsInnerPeriod() {
    #expect(options(userName: "yuki.").issues() == [.userName])
    #expect(options(userName: "yu.ki").issues().isEmpty)
}

@Test func eachInvalidFieldIsReportedOnce() {
    let issues = options(computerName: "123456", userName: "a@b").issues()
    #expect(issues.count == 2)
    #expect(issues.contains(.computerName))
    #expect(issues.contains(.userName))
}
