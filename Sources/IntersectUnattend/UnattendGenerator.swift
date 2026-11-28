/// Generates the Windows 11 ARM64 answer file (autounattend.xml) and the first-logon script.
public enum UnattendGenerator {
    // Constants marked "unverified" are checked on a real install in W6.

    /// LayeredDriver value for the JIS keyboard. unverified; checked in W6.
    private static let japaneseLayeredDriver = "6"

    /// Lets local accounts through the network requirement on 24H2 and later. unverified; checked in W6.
    private static let bypassNROCommand = #"reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f"#

    /// Runs first-logon.cmd from whichever drive holds the answer media.
    private static let firstLogonCommandLine =
        #"cmd /c for %d in (D E F G H I J K) do @if exist %d:\setup\first-logon.cmd call %d:\setup\first-logon.cmd %d:"#

    private static let rootAttributes =
        #" xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State""#
    private static let wcmAdd = #" wcm:action="add""#

    // MARK: - autounattend.xml

    public static func autounattendXML(_ o: WindowsInstallOptions) -> String {
        var x = XMLWriter()
        x.open("unattend", attributes: rootAttributes)
        windowsPE(&x, o)
        specialize(&x, o)
        oobeSystem(&x, o)
        x.close("unattend")
        return #"<?xml version="1.0" encoding="utf-8"?>"# + "\n" + x.text
    }

    private static func windowsPE(_ x: inout XMLWriter, _ o: WindowsInstallOptions) {
        x.open("settings", attributes: #" pass="windowsPE""#)

        x.open("component", attributes: componentAttributes(winPECore))
        x.open("SetupUILanguage")
        x.leaf("UILanguage", o.uiLanguage)
        x.close("SetupUILanguage")
        if o.keyboard == .japanese {
            x.leaf("LayeredDriver", japaneseLayeredDriver)
        }
        x.leaf("InputLocale", o.inputLocale)
        x.leaf("SystemLocale", o.uiLanguage)
        x.leaf("UILanguage", o.uiLanguage)
        x.leaf("UserLocale", o.uiLanguage)
        x.close("component")

        x.open("component", attributes: componentAttributes(winPESetup))
        // Keeps Setup offline and deterministic.
        x.open("DynamicUpdate")
        x.leaf("WillShowUI", "Never")
        x.leaf("Enable", "false")
        x.close("DynamicUpdate")
        x.open("DiskConfiguration")
        x.open("Disk", attributes: wcmAdd)
        x.leaf("DiskID", "0")
        x.leaf("WillWipeDisk", "true")
        x.open("CreatePartitions")
        // GPT is implied by the EFI and MSR partitions.
        createPartition(&x, order: 1, type: "EFI", size: "300")
        createPartition(&x, order: 2, type: "MSR", size: "16")
        x.open("CreatePartition", attributes: wcmAdd)
        x.leaf("Order", "3")
        x.leaf("Type", "Primary")
        x.leaf("Extend", "true")
        x.close("CreatePartition")
        x.close("CreatePartitions")
        x.open("ModifyPartitions")
        modifyPartition(&x, order: 1, partitionID: 1, format: "FAT32", label: "System", letter: nil)
        modifyPartition(&x, order: 2, partitionID: 2, format: nil, label: nil, letter: nil)
        modifyPartition(&x, order: 3, partitionID: 3, format: "NTFS", label: "Windows", letter: "C")
        x.close("ModifyPartitions")
        x.close("Disk")
        x.close("DiskConfiguration")
        x.open("ImageInstall")
        x.open("OSImage")
        x.open("InstallTo")
        x.leaf("DiskID", "0")
        x.leaf("PartitionID", "3")
        x.close("InstallTo")
        x.open("InstallFrom")
        x.open("MetaData", attributes: wcmAdd)
        x.leaf("Key", "/IMAGE/INDEX")
        x.leaf("Value", String(o.imageIndex))
        x.close("MetaData")
        x.close("InstallFrom")
        x.close("OSImage")
        x.close("ImageInstall")
        // The empty ProductKey with WillShowUI Never skips the product-key page. unverified; checked in W6.
        x.open("UserData")
        x.leaf("AcceptEula", "true")
        x.open("ProductKey")
        x.leaf("WillShowUI", "Never")
        x.leaf("Key", "")
        x.close("ProductKey")
        x.close("UserData")
        x.close("component")

        x.close("settings")
    }

    private static func createPartition(_ x: inout XMLWriter, order: Int, type: String, size: String) {
        x.open("CreatePartition", attributes: wcmAdd)
        x.leaf("Order", String(order))
        x.leaf("Type", type)
        x.leaf("Size", size)
        x.close("CreatePartition")
    }

    private static func modifyPartition(
        _ x: inout XMLWriter, order: Int, partitionID: Int, format: String?, label: String?, letter: String?
    ) {
        x.open("ModifyPartition", attributes: wcmAdd)
        x.leaf("Order", String(order))
        x.leaf("PartitionID", String(partitionID))
        if let format { x.leaf("Format", format) }
        if let label { x.leaf("Label", label) }
        if let letter { x.leaf("Letter", letter) }
        x.close("ModifyPartition")
    }

    private static func specialize(_ x: inout XMLWriter, _ o: WindowsInstallOptions) {
        x.open("settings", attributes: #" pass="specialize""#)

        x.open("component", attributes: componentAttributes(shellSetup))
        x.leaf("ComputerName", o.computerName)
        x.leaf("TimeZone", o.timeZone)
        x.close("component")

        x.open("component", attributes: componentAttributes(deployment))
        x.open("RunSynchronous")
        x.open("RunSynchronousCommand", attributes: wcmAdd)
        x.leaf("Order", "1")
        x.leaf("Path", bypassNROCommand)
        x.leaf("Description", "Allow local accounts (BypassNRO)")
        x.close("RunSynchronousCommand")
        x.close("RunSynchronous")
        x.close("component")

        x.close("settings")
    }

    private static func oobeSystem(_ x: inout XMLWriter, _ o: WindowsInstallOptions) {
        x.open("settings", attributes: #" pass="oobeSystem""#)

        x.open("component", attributes: componentAttributes(coreComponent))
        x.leaf("InputLocale", o.inputLocale)
        x.leaf("SystemLocale", o.uiLanguage)
        x.leaf("UILanguage", o.uiLanguage)
        x.leaf("UserLocale", o.uiLanguage)
        x.close("component")

        x.open("component", attributes: componentAttributes(shellSetup))
        x.open("OOBE")
        x.leaf("HideEULAPage", "true")
        x.leaf("HideOEMRegistrationScreen", "true")
        x.leaf("HideOnlineAccountScreens", "true")
        x.leaf("HideWirelessSetupInOOBE", "true")
        x.leaf("ProtectYourPC", "3")
        x.close("OOBE")

        x.open("UserAccounts")
        x.open("LocalAccounts")
        x.open("LocalAccount", attributes: wcmAdd)
        password(&x, o.password)
        x.leaf("Group", "Administrators")
        x.leaf("DisplayName", o.userName)
        x.leaf("Name", o.userName)
        x.close("LocalAccount")
        x.close("LocalAccounts")
        x.close("UserAccounts")

        x.open("AutoLogon")
        password(&x, o.password)
        x.leaf("Enabled", "true")
        x.leaf("LogonCount", "1")
        x.leaf("Username", o.userName)
        x.close("AutoLogon")

        x.open("FirstLogonCommands")
        x.open("SynchronousCommand", attributes: wcmAdd)
        x.leaf("Order", "1")
        x.leaf("CommandLine", firstLogonCommandLine)
        x.leaf("RequiresUserInput", "false")
        x.leaf("Description", "Run the Intersect first-logon script from the answer media")
        x.close("SynchronousCommand")
        x.close("FirstLogonCommands")
        x.close("component")

        x.close("settings")
    }

    /// Plain-text password. An empty password still writes an empty Value element.
    private static func password(_ x: inout XMLWriter, _ password: String) {
        x.open("Password")
        x.leaf("Value", password)
        x.leaf("PlainText", "true")
        x.close("Password")
    }

    private static func componentAttributes(_ name: String) -> String {
        #" name="\#(name)" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS""#
    }

    private static let winPECore = "Microsoft-Windows-International-Core-WinPE"
    private static let winPESetup = "Microsoft-Windows-Setup"
    private static let coreComponent = "Microsoft-Windows-International-Core"
    private static let shellSetup = "Microsoft-Windows-Shell-Setup"
    private static let deployment = "Microsoft-Windows-Deployment"

    // MARK: - first-logon.cmd

    /// Contents of setup\first-logon.cmd, with CRLF line endings. The first argument is the answer-media drive.
    public static func firstLogonScript(_ o: WindowsInstallOptions) -> String {
        var lines: [String] = [
            "@echo off",
            "REM Intersect first-logon script. The first argument is the drive that holds this media, for example D:.",
            "REM Step 1: install the guest tools. install.cmd is safe to run again.",
            #"call %1\GuestTools\install.cmd"#,
        ]
        if o.keyboard == .japanese {
            let i8042 = #"reg add HKLM\SYSTEM\CurrentControlSet\Services\i8042prt\Parameters"#
            lines += [
                "REM Step 2: Japanese keyboard. Point the i8042 driver at the JIS 106 layout.",
                i8042 + #" /v "LayerDriver JPN" /t REG_SZ /d kbd106.dll /f"#,
                i8042 + " /v OverrideKeyboardIdentifier /t REG_SZ /d PCAT_106KEY /f",
                i8042 + " /v OverrideKeyboardSubtype /t REG_DWORD /d 2 /f",
                i8042 + " /v OverrideKeyboardType /t REG_DWORD /d 7 /f",
            ]
        }
        lines += [
            "REM Step 3: remove the answer-file copies Setup left in Panther, so the password is not kept on disk.",
            #"if exist "%WINDIR%\Panther\unattend.xml" del /f /q "%WINDIR%\Panther\unattend.xml""#,
            #"if exist "%WINDIR%\Panther\unattend-original.xml" del /f /q "%WINDIR%\Panther\unattend-original.xml""#,
            #"if exist "%WINDIR%\Panther\Unattend\*.xml" del /f /q "%WINDIR%\Panther\Unattend\*.xml""#,
            "REM Step 4: switch AutoLogon off and clear the stored password.",
            #"reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon /t REG_SZ /d 0 /f"#,
            #"reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /t REG_SZ /d "" /f"#,
            "REM Step 5: write the done marker, so that the host can see first logon has finished.",
            #"if not exist "%ProgramData%\Intersect" mkdir "%ProgramData%\Intersect""#,
            #"echo done> "%ProgramData%\Intersect\first-logon.done""#,
            "exit /b 0",
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}

/// Minimal indented XML writer. Every text value is escaped.
private struct XMLWriter {
    private(set) var text = ""
    private var depth = 0

    private var indent: String { String(repeating: "  ", count: depth) }

    mutating func open(_ tag: String, attributes: String = "") {
        text += "\(indent)<\(tag)\(attributes)>\n"
        depth += 1
    }

    mutating func close(_ tag: String) {
        depth -= 1
        text += "\(indent)</\(tag)>\n"
    }

    mutating func leaf(_ tag: String, _ value: String) {
        text += "\(indent)<\(tag)>\(xmlEscaped(value))</\(tag)>\n"
    }
}

private func xmlEscaped(_ value: String) -> String {
    var out = ""
    for character in value {
        switch character {
        case "&": out += "&amp;"
        case "<": out += "&lt;"
        case ">": out += "&gt;"
        case "\"": out += "&quot;"
        case "'": out += "&apos;"
        default: out.append(character)
        }
    }
    return out
}
