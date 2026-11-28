import Foundation
import Testing
import IntersectUnattend

// MARK: - Helpers

private func options(
    keyboard: WindowsKeyboardLayout = .us,
    userName: String = "yuki",
    password: String = "secret-pass"
) -> WindowsInstallOptions {
    WindowsInstallOptions(
        imageIndex: 6,
        uiLanguage: "ja-JP",
        inputLocale: keyboard == .japanese ? "0411:00000411" : "0409:00000409",
        keyboard: keyboard,
        timeZone: "Tokyo Standard Time",
        computerName: "INTERSECT-VM",
        userName: userName,
        password: password
    )
}

private func document(_ xml: String) throws -> XMLDocument {
    try XMLDocument(xmlString: xml, options: [])
}

/// Text values of every node that matches the XPath.
private func values(_ xml: String, _ xpath: String) throws -> [String] {
    try document(xml).nodes(forXPath: xpath).map { $0.stringValue ?? "" }
}

/// Builds an XPath to an element inside one component of one pass.
/// The default namespace makes plain names awkward, so each step matches on local-name().
private func path(_ pass: String, _ component: String, _ steps: String...) -> String {
    let tail = steps.map { "*[local-name()='\($0)']" }.joined(separator: "/")
    return "//*[local-name()='settings'][@pass='\(pass)']"
        + "/*[local-name()='component'][@name='\(component)']/\(tail)"
}

private let winPECore = "Microsoft-Windows-International-Core-WinPE"
private let winPESetup = "Microsoft-Windows-Setup"
private let coreComponent = "Microsoft-Windows-International-Core"
private let shellSetup = "Microsoft-Windows-Shell-Setup"
private let deployment = "Microsoft-Windows-Deployment"

// MARK: - Well-formedness

@Test func generatedXMLIsWellFormed() throws {
    _ = try document(UnattendGenerator.autounattendXML(options()))
    _ = try document(UnattendGenerator.autounattendXML(options(keyboard: .japanese)))
}

// MARK: - windowsPE

@Test func windowsPESetsLocaleValues() throws {
    let xml = UnattendGenerator.autounattendXML(options(keyboard: .japanese))
    #expect(try values(xml, path("windowsPE", winPECore, "SetupUILanguage", "UILanguage")) == ["ja-JP"])
    #expect(try values(xml, path("windowsPE", winPECore, "InputLocale")) == ["0411:00000411"])
    #expect(try values(xml, path("windowsPE", winPECore, "SystemLocale")) == ["ja-JP"])
    #expect(try values(xml, path("windowsPE", winPECore, "UILanguage")) == ["ja-JP"])
    #expect(try values(xml, path("windowsPE", winPECore, "UserLocale")) == ["ja-JP"])
}

@Test func windowsPESetsDiskLayoutOnDiskZero() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    let disk = "DiskConfiguration", diskNode = "Disk"
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "DiskID")) == ["0"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "WillWipeDisk")) == ["true"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "CreatePartitions", "CreatePartition", "Type"))
        == ["EFI", "MSR", "Primary"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "CreatePartitions", "CreatePartition", "Size"))
        == ["300", "16"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "ModifyPartitions", "ModifyPartition", "Format"))
        == ["FAT32", "NTFS"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "ModifyPartitions", "ModifyPartition", "Label"))
        == ["System", "Windows"])
    #expect(try values(xml, path("windowsPE", winPESetup, disk, diskNode, "ModifyPartitions", "ModifyPartition", "Letter"))
        == ["C"])
}

@Test func imageInstallTargetsPartitionThreeAndUsesImageIndex() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("windowsPE", winPESetup, "ImageInstall", "OSImage", "InstallTo", "DiskID")) == ["0"])
    #expect(try values(xml, path("windowsPE", winPESetup, "ImageInstall", "OSImage", "InstallTo", "PartitionID")) == ["3"])
    #expect(try values(xml, path("windowsPE", winPESetup, "ImageInstall", "OSImage", "InstallFrom", "MetaData", "Key"))
        == ["/IMAGE/INDEX"])
    #expect(try values(xml, path("windowsPE", winPESetup, "ImageInstall", "OSImage", "InstallFrom", "MetaData", "Value"))
        == ["6"])
}

@Test func userDataAcceptsEulaAndSkipsProductKeyPrompt() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("windowsPE", winPESetup, "UserData", "AcceptEula")) == ["true"])
    #expect(try values(xml, path("windowsPE", winPESetup, "UserData", "ProductKey", "WillShowUI")) == ["Never"])
    #expect(try values(xml, path("windowsPE", winPESetup, "UserData", "ProductKey", "Key")) == [""])
}

@Test func dynamicUpdateIsDisabledForDeterministicSetup() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("windowsPE", winPESetup, "DynamicUpdate", "WillShowUI")) == ["Never"])
    #expect(try values(xml, path("windowsPE", winPESetup, "DynamicUpdate", "Enable")) == ["false"])
}

@Test func japaneseKeyboardAddsLayeredDriver() throws {
    let japanese = UnattendGenerator.autounattendXML(options(keyboard: .japanese))
    let us = UnattendGenerator.autounattendXML(options(keyboard: .us))
    #expect(try values(japanese, path("windowsPE", winPECore, "LayeredDriver")) == ["6"])
    #expect(try values(us, path("windowsPE", winPECore, "LayeredDriver")).isEmpty)
}

// MARK: - specialize

@Test func specializeSetsComputerNameAndTimeZone() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("specialize", shellSetup, "ComputerName")) == ["INTERSECT-VM"])
    #expect(try values(xml, path("specialize", shellSetup, "TimeZone")) == ["Tokyo Standard Time"])
}

@Test func specializeBypassesNetworkRequirementWithRunSynchronous() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("specialize", deployment, "RunSynchronous", "RunSynchronousCommand", "Order")) == ["1"])
    let commands = try values(xml, path("specialize", deployment, "RunSynchronous", "RunSynchronousCommand", "Path"))
    #expect(commands.count == 1)
    #expect(commands.first?.contains("reg add") == true)
    #expect(commands.first?.contains("BypassNRO") == true)
    #expect(commands.first?.contains("HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE") == true)
}

// MARK: - oobeSystem

@Test func oobeSystemSetsLocaleValues() throws {
    let xml = UnattendGenerator.autounattendXML(options(keyboard: .japanese))
    #expect(try values(xml, path("oobeSystem", coreComponent, "InputLocale")) == ["0411:00000411"])
    #expect(try values(xml, path("oobeSystem", coreComponent, "SystemLocale")) == ["ja-JP"])
    #expect(try values(xml, path("oobeSystem", coreComponent, "UILanguage")) == ["ja-JP"])
    #expect(try values(xml, path("oobeSystem", coreComponent, "UserLocale")) == ["ja-JP"])
}

@Test func oobeSkipsSetupScreens() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    for field in ["HideEULAPage", "HideOEMRegistrationScreen", "HideOnlineAccountScreens", "HideWirelessSetupInOOBE"] {
        #expect(try values(xml, path("oobeSystem", shellSetup, "OOBE", field)) == ["true"], "\(field)")
    }
    #expect(try values(xml, path("oobeSystem", shellSetup, "OOBE", "ProtectYourPC")) == ["3"])
}

@Test func localAccountIsAnAdministrator() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    let account = "UserAccounts", list = "LocalAccounts", entry = "LocalAccount"
    #expect(try values(xml, path("oobeSystem", shellSetup, account, list, entry, "Group")) == ["Administrators"])
    #expect(try values(xml, path("oobeSystem", shellSetup, account, list, entry, "DisplayName")) == ["yuki"])
    #expect(try values(xml, path("oobeSystem", shellSetup, account, list, entry, "Name")) == ["yuki"])
}

@Test func autoLogonUsesTheSameAccountOnce() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Enabled")) == ["true"])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "LogonCount")) == ["1"])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Username")) == ["yuki"])
}

@Test func firstLogonRunsTheScriptFromAnyDriveLetter() throws {
    let xml = UnattendGenerator.autounattendXML(options())
    let commands = "FirstLogonCommands", command = "SynchronousCommand"
    #expect(try values(xml, path("oobeSystem", shellSetup, commands, command, "Order")) == ["1"])
    #expect(try values(xml, path("oobeSystem", shellSetup, commands, command, "RequiresUserInput")) == ["false"])
    let line = try values(xml, path("oobeSystem", shellSetup, commands, command, "CommandLine"))
    #expect(line.count == 1)
    #expect(line.first?.contains("for %d in (D E F G H I J K)") == true)
    #expect(line.first?.contains("setup\\first-logon.cmd") == true)
}

// MARK: - Cross-cutting

@Test func everyComponentIsARM64NonSxS() throws {
    let xml = UnattendGenerator.autounattendXML(options(keyboard: .japanese))
    let components = try document(xml).nodes(forXPath: "//*[local-name()='component']")
    #expect(components.count == 6)
    for node in components {
        let element = try #require(node as? XMLElement)
        #expect(element.attribute(forName: "processorArchitecture")?.stringValue == "arm64")
        #expect(element.attribute(forName: "publicKeyToken")?.stringValue == "31bf3856ad364e35")
        #expect(element.attribute(forName: "language")?.stringValue == "neutral")
        #expect(element.attribute(forName: "versionScope")?.stringValue == "nonSxS")
    }
}

@Test func userNameAndPasswordAreXMLEscaped() throws {
    let userName = "a&b'c"
    let password = "p&<>\"'x"
    let xml = UnattendGenerator.autounattendXML(options(userName: userName, password: password))
    #expect(xml.contains("&amp;"))
    #expect(!xml.contains("p&<"))
    #expect(try values(xml, path("oobeSystem", shellSetup, "UserAccounts", "LocalAccounts", "LocalAccount", "DisplayName"))
        == [userName])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Username")) == [userName])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Password", "Value")) == [password])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Password", "PlainText")) == ["true"])
}

@Test func emptyPasswordYieldsEmptyValueWithPlainText() throws {
    let xml = UnattendGenerator.autounattendXML(options(password: ""))
    let account = path("oobeSystem", shellSetup, "UserAccounts", "LocalAccounts", "LocalAccount", "Password")
    #expect(try values(xml, account + "/*[local-name()='Value']") == [""])
    #expect(try values(xml, account + "/*[local-name()='PlainText']") == ["true"])
    #expect(try values(xml, path("oobeSystem", shellSetup, "AutoLogon", "Password", "Value")) == [""])
}
