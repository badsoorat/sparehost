import Foundation

/// The answers Windows Setup gets from Sparehost's answer disk, so Windows 11 installs with no window and nobody clicking.
///
/// How it goes (found by testing on 2026-12-15, Windows 11 26H2 for Arm):
///  1. The virtual machine's firmware opens its shell, which runs startup.nsh from this disk: it says so on the serial port
///     and starts the Windows disc.
///  2. Setup finds autounattend.xml on this disk (only on a removable one) and runs install.cmd, which prepares the system
///     disk, unpacks Windows Pro from the disc, adds the network and screen drivers, and turns the machine off.
///  3. The first start finishes Windows with the answers in unattend.xml. With "Set it up for me" it also makes the account
///     and signs in; its last step, ready.cmd, leaves a note on this disk and turns the machine off.
/// Each script leaves its note as a file of its own, built from two pieces, so the note's whole text is on the disk only
/// once the script really ran: Sparehost finds it in the raw disk image.
public struct WindowsSetup: Equatable {
    public var imageIndex: Int
    /// The disc's own language ("en-US"): Setup can only speak that one.
    public var language: String
    /// nil: the person answers Windows' own questions ("Set it up for me" off).
    public var account: String?
    public var computerName: String
    /// Windows' name for a time zone ("India Standard Time").
    public var timeZone: String

    public init(imageIndex: Int, language: String, account: String?, computerName: String, timeZone: String) {
        self.imageIndex = imageIndex; self.language = language; self.account = account
        self.computerName = computerName; self.timeZone = timeZone
    }

    public static let diskLabel = "SPAREHOST"
    /// What the firmware's shell prints on the serial port just before it starts the Windows disc.
    public static let started = "SPAREHOST-START"
    public static let copied = "SPAREHOST-COPIED"
    public static let ready = "SPAREHOST-READY"
    public static let failed = "SPAREHOST-FAILED"
    /// Microsoft's public key for choosing Windows 11 Pro at setup. It doesn't activate anything: the person's own licence does.
    static let proKey = "VK7JG-NPHTM-C97JM-9MPGT-3V66T"

    /// Every file of the answer disk; `drivers` are the files of the engine's drivers folder ("NetKVM/netkvm.inf"), `companion`
    /// Sparehost Companion's (WindowsCompanionLine.diskFiles).
    public func files(drivers: [FATImage.File], companion: [FATImage.File] = []) -> [FATImage.File] {
        func text(_ path: String, _ content: String) -> FATImage.File {
            FATImage.File(path: path, data: Data(content.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        }
        return [text("autounattend.xml", setupAnswers), text("startup.nsh", "echo \(Self.started)\n" + (0..<4).map { "if exist fs\($0):\\efi\\boot\\bootaa64.efi then\n  fs\($0):\\efi\\boot\\bootaa64.efi\nendif\n" }.joined()),
                text("sparehost/install.cmd", installScript), text("sparehost/diskpart.txt", Self.diskpart),
                text("sparehost/unattend.xml", firstStartAnswers), text("sparehost/ready.cmd", Self.readyScript)]
            + drivers.map { FATImage.File(path: "drivers/" + $0.path, data: $0.data) } + companion
    }

    // MARK: Notes the scripts leave

    public enum Note: Equatable { case none, copied, ready, failed(String) }

    /// Reads the scripts' notes in the raw answer disk.
    public static func note(in image: Data) -> Note {
        if let found = image.range(of: Data((failed + ":").utf8)) {
            let rest = image[found.upperBound..<min(image.endIndex, found.upperBound + 60)].prefix { $0 >= 0x20 && $0 < 0x7F }
            return .failed(String(decoding: rest, as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
        if image.range(of: Data(ready.utf8)) != nil { return .ready }
        if image.range(of: Data(copied.utf8)) != nil { return .copied }
        return .none
    }

    // MARK: The files

    private static let drives = "C D E F G H I J K L M N O P Q R T U V Y Z"

    private func find(_ file: String) -> String {
        "cmd.exe /c \"for %d in (\(Self.drives)) do if exist %d:\\sparehost\\\(file) call %d:\\sparehost\\\(file) %d:\""
    }

    private static let open = """
    <?xml version="1.0" encoding="utf-8"?>
    <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">

    """
    private static func component(_ name: String, _ body: String) -> String {
        "<component name=\"\(name)\" processorArchitecture=\"arm64\" publicKeyToken=\"31bf3856ad364e35\" language=\"neutral\" versionScope=\"nonSxS\">\n\(body)\n</component>\n"
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A US keyboard first: Sparehost types by key, and these are the keys it presses. The disc's own language keeps its
    /// keyboard as the second one.
    var keyboards: String { language.lowercased().hasPrefix("en") ? "0409:00000409" : "0409:00000409;\(language)" }

    var setupAnswers: String {
        Self.open + "<settings pass=\"windowsPE\">\n"
            + Self.component("Microsoft-Windows-International-Core-WinPE", """
            <SetupUILanguage><UILanguage>\(language)</UILanguage></SetupUILanguage>
            <InputLocale>0409:00000409</InputLocale><SystemLocale>\(language)</SystemLocale><UILanguage>\(language)</UILanguage><UserLocale>\(language)</UserLocale>
            """)
            + Self.component("Microsoft-Windows-Setup", """
            <RunSynchronous><RunSynchronousCommand wcm:action="add"><Order>1</Order>
            <Path>\(Self.escaped(find("install.cmd")).replacingOccurrences(of: "&quot;", with: "\""))</Path>
            </RunSynchronousCommand></RunSynchronous>
            """)
            + "</settings>\n</unattend>\n"
    }

    var firstStartAnswers: String {
        var text = Self.open + "<settings pass=\"specialize\">\n"
            + Self.component("Microsoft-Windows-Shell-Setup", """
            <ComputerName>\(Self.escaped(computerName))</ComputerName>
            <ProductKey>\(Self.proKey)</ProductKey>
            <TimeZone>\(Self.escaped(timeZone))</TimeZone>
            """)
            + Self.component("Microsoft-Windows-Deployment", """
            <RunSynchronous><RunSynchronousCommand wcm:action="add"><Order>1</Order>
            <Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
            </RunSynchronousCommand></RunSynchronous>
            """)
            + "</settings>\n"
        if let account {
            let name = Self.escaped(account)
            text += "<settings pass=\"oobeSystem\">\n"
                + Self.component("Microsoft-Windows-International-Core", """
                <InputLocale>\(keyboards)</InputLocale><SystemLocale>\(language)</SystemLocale><UILanguage>\(language)</UILanguage><UserLocale>\(language)</UserLocale>
                """)
                + Self.component("Microsoft-Windows-Shell-Setup", """
                <OOBE>
                <HideEULAPage>true</HideEULAPage><HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
                </OOBE>
                <UserAccounts><LocalAccounts><LocalAccount wcm:action="add">
                <Name>\(name)</Name><Group>Administrators</Group><DisplayName>\(name)</DisplayName>
                <Password><Value></Value><PlainText>true</PlainText></Password>
                </LocalAccount></LocalAccounts></UserAccounts>
                <AutoLogon><Enabled>true</Enabled><Username>\(name)</Username><Password><Value></Value><PlainText>true</PlainText></Password><LogonCount>9999999</LogonCount></AutoLogon>
                <FirstLogonCommands><SynchronousCommand wcm:action="add"><Order>1</Order>
                <CommandLine>\(Self.escaped(find("ready.cmd")).replacingOccurrences(of: "&quot;", with: "\""))</CommandLine>
                </SynchronousCommand></FirstLogonCommands>
                """)
                + "</settings>\n"
        }
        return text + "</unattend>\n"
    }

    static let diskpart = """
    select disk 0
    clean
    convert gpt
    create partition efi size=260
    format quick fs=fat32 label=System
    assign letter=S
    create partition msr size=16
    create partition primary
    format quick fs=ntfs label=Windows
    assign letter=W
    exit

    """

    /// Runs in Windows Setup. %1 is the answer disk's letter.
    var installScript: String {
        """
        @echo off
        set D=%1
        set L=%D%\\sparehost\\log.txt
        set N=SPAREHOST-
        echo started %date% %time% > %L%
        set WIM=
        for %%w in (\(Self.drives)) do if exist %%w:\\sources\\install.wim set WIM=%%w:\\sources\\install.wim
        set STEP=finding Windows on its disc
        if "%WIM%"=="" goto failed
        set STEP=preparing the disk
        diskpart /s %D%\\sparehost\\diskpart.txt >> %L% 2>&1
        if errorlevel 1 goto failed
        set STEP=copying Windows
        dism /Apply-Image /ImageFile:%WIM% /Index:\(imageIndex) /ApplyDir:W:\\ /Compact >> %L% 2>&1
        if errorlevel 1 goto failed
        set STEP=adding the drivers
        dism /Image:W:\\ /Add-Driver /Driver:%D%\\drivers /Recurse >> %L% 2>&1
        if errorlevel 1 goto failed
        set STEP=making it start
        if not exist W:\\Windows\\Panther mkdir W:\\Windows\\Panther
        copy /y %D%\\sparehost\\unattend.xml W:\\Windows\\Panther\\unattend.xml >> %L%
        if errorlevel 1 goto failed
        bcdboot W:\\Windows /s S: /f UEFI >> %L% 2>&1
        if errorlevel 1 goto failed
        echo %N%COPIED > %D%\\sparehost\\copied.txt
        goto end
        :failed
        echo %N%FAILED:%STEP% > %D%\\sparehost\\failed.txt
        :end
        wpeutil shutdown

        """
    }

    /// Runs once, as the new account first signs in. The screen and the machine stay awake (an agent may be using it), and
    /// no hibernation file takes the Mac's disk space. Windows Update downloads by itself but installs only when asked, as in
    /// a virtual Mac Sparehost sets up: by default Windows restarts itself in the night, in the middle of an agent's work.
    /// The password never has to change (by default after 42 days, even an empty one). Last, Sparehost Companion; without
    /// it Windows is still ready, and Settings adds it later.
    static let readyScript = """
    @echo off
    set N=SPAREHOST-
    powercfg /change monitor-timeout-ac 0
    powercfg /change standby-timeout-ac 0
    powercfg /hibernate off
    set AU=HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows\\WindowsUpdate\\AU
    reg add %AU% /v NoAutoUpdate /t REG_DWORD /d 0 /f
    reg add %AU% /v AUOptions /t REG_DWORD /d 3 /f
    reg add %AU% /v NoAutoRebootWithLoggedOnUsers /t REG_DWORD /d 1 /f
    net accounts /maxpwage:unlimited
    if exist %1\\companion\\setup.cmd call %1\\companion\\setup.cmd %1
    set N=SPAREHOST-
    echo %N%READY > %1\\sparehost\\ready.txt
    shutdown /s /t 10

    """

    // MARK: Names

    private static let reservedAccounts: Set<String> = ["administrator", "guest", "defaultaccount", "wdagutilityaccount", "system", "localservice",
        "networkservice", "none", "con", "prn", "aux", "nul", "com1", "lpt1", "user", "users", "public", "default"]

    /// The account made inside, after the virtual machine: "Windows 11" → "windows11". 1 to 20 letters, digits and hyphens.
    public static func account(for title: String) -> String {
        let name = String(title.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(20))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !name.isEmpty else { return "sparehost" }
        return reservedAccounts.contains(name) ? "my" + name.prefix(18) : name
    }

    /// The computer's name on the network, never the account's (Windows refuses that): 15 characters at most.
    public static func computerName(for title: String) -> String {
        let account = account(for: title), stem = account.uppercased().prefix(12).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return stem + (account.uppercased() == stem + "-PC" ? "-VM" : "-PC")
    }

    /// This Mac's time zone in Windows' words; "UTC" for one not listed here (Windows then shows UTC until it is changed).
    public static func timeZone(for identifier: String) -> String { timeZones[identifier] ?? "UTC" }

    /// From Unicode's CLDR list (windowsZones.xml), the zones most Macs are in.
    static let timeZones: [String: String] = [
        "Asia/Kolkata": "India Standard Time", "Asia/Calcutta": "India Standard Time", "Asia/Colombo": "Sri Lanka Standard Time",
        "Asia/Dhaka": "Bangladesh Standard Time", "Asia/Karachi": "Pakistan Standard Time", "Asia/Kathmandu": "Nepal Standard Time",
        "Asia/Dubai": "Arabian Standard Time", "Asia/Riyadh": "Arab Standard Time", "Asia/Tehran": "Iran Standard Time",
        "Asia/Jerusalem": "Israel Standard Time", "Asia/Singapore": "Singapore Standard Time", "Asia/Kuala_Lumpur": "Singapore Standard Time",
        "Asia/Manila": "Singapore Standard Time", "Asia/Hong_Kong": "China Standard Time", "Asia/Shanghai": "China Standard Time",
        "Asia/Taipei": "Taipei Standard Time", "Asia/Tokyo": "Tokyo Standard Time", "Asia/Seoul": "Korea Standard Time",
        "Asia/Bangkok": "SE Asia Standard Time", "Asia/Jakarta": "SE Asia Standard Time", "Asia/Ho_Chi_Minh": "SE Asia Standard Time",
        "Europe/London": "GMT Standard Time", "Europe/Dublin": "GMT Standard Time", "Europe/Lisbon": "GMT Standard Time",
        "Europe/Paris": "Romance Standard Time", "Europe/Madrid": "Romance Standard Time", "Europe/Brussels": "Romance Standard Time",
        "Europe/Copenhagen": "Romance Standard Time", "Europe/Berlin": "W. Europe Standard Time", "Europe/Amsterdam": "W. Europe Standard Time",
        "Europe/Rome": "W. Europe Standard Time", "Europe/Zurich": "W. Europe Standard Time", "Europe/Vienna": "W. Europe Standard Time",
        "Europe/Stockholm": "W. Europe Standard Time", "Europe/Oslo": "W. Europe Standard Time", "Europe/Warsaw": "Central European Standard Time",
        "Europe/Prague": "Central Europe Standard Time", "Europe/Budapest": "Central Europe Standard Time", "Europe/Athens": "GTB Standard Time",
        "Europe/Bucharest": "GTB Standard Time", "Europe/Helsinki": "FLE Standard Time", "Europe/Kiev": "FLE Standard Time",
        "Europe/Kyiv": "FLE Standard Time", "Europe/Istanbul": "Turkey Standard Time", "Europe/Moscow": "Russian Standard Time",
        "Africa/Cairo": "Egypt Standard Time", "Africa/Johannesburg": "South Africa Standard Time", "Africa/Lagos": "W. Central Africa Standard Time",
        "Africa/Nairobi": "E. Africa Standard Time", "America/New_York": "Eastern Standard Time", "America/Toronto": "Eastern Standard Time",
        "America/Detroit": "Eastern Standard Time", "America/Chicago": "Central Standard Time", "America/Denver": "Mountain Standard Time",
        "America/Phoenix": "US Mountain Standard Time", "America/Los_Angeles": "Pacific Standard Time", "America/Vancouver": "Pacific Standard Time",
        "America/Anchorage": "Alaskan Standard Time", "Pacific/Honolulu": "Hawaiian Standard Time", "America/Halifax": "Atlantic Standard Time",
        "America/Mexico_City": "Central Standard Time (Mexico)", "America/Bogota": "SA Pacific Standard Time", "America/Lima": "SA Pacific Standard Time",
        "America/Sao_Paulo": "E. South America Standard Time", "America/Santiago": "Pacific SA Standard Time",
        "America/Argentina/Buenos_Aires": "Argentina Standard Time", "Australia/Sydney": "AUS Eastern Standard Time",
        "Australia/Melbourne": "AUS Eastern Standard Time", "Australia/Brisbane": "E. Australia Standard Time",
        "Australia/Adelaide": "Cen. Australia Standard Time", "Australia/Perth": "W. Australia Standard Time",
        "Pacific/Auckland": "New Zealand Standard Time", "GMT": "UTC", "UTC": "UTC", "Etc/UTC": "UTC",
    ]
}
