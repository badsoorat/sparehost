import Foundation

/// The command that runs a Windows virtual machine with QEMU (Contents/Helpers/qemu): Apple's hypervisor, no network port,
/// a control socket (QMP) and a screen socket (VNC), both only for this user's own programs. Files of the machine are named
/// relative to its folder, where QEMU runs.
public struct QEMUCommand {
    public enum Mode: Equatable {
        /// Windows Setup from its disc, with the answer disk.
        case install(disc: String)
        /// Windows' first start: the answer disk is still there for its last step.
        case firstStart
        case run
    }

    /// What Windows' microphone hears.
    public enum Microphone: Equatable {
        /// Windows has no microphone.
        case off
        /// This Mac's.
        case mac
        /// Nothing, and this Mac's microphone is never touched: for tests (SPAREHOST_MIC_TEST=none).
        case silence
    }

    public static let disk = "windows.img", firmwareNotes = "firmware-vars.fd", firmware = "firmware-code.fd"
    public static let answers = "answers.img", serial = "serial.log", log = "qemu.log"

    public var machine: Machine
    public var mode: Mode
    /// The engine's share folder (the keyboard list QEMU's screen socket needs).
    public var share: String
    public var control: String
    public var screen: String
    /// The socket of the line to Sparehost Companion inside Windows.
    public var line: String
    /// The socket of Sync clipboard's own line.
    public var clipboard: String
    public var sound: Bool
    /// Only used with the sound on, as on an Android phone.
    public var microphone: Microphone

    public init(machine: Machine, mode: Mode, share: String, control: String, screen: String, line: String, clipboard: String, sound: Bool, microphone: Microphone = .off) {
        self.machine = machine; self.mode = mode; self.share = share; self.control = control; self.screen = screen; self.line = line
        self.clipboard = clipboard; self.sound = sound; self.microphone = microphone
    }

    /// QEMU splits its options at commas; a comma in a path is written twice.
    public static func escaped(_ path: String) -> String { path.replacingOccurrences(of: ",", with: ",,") }

    public var arguments: [String] {
        var list = ["-name", "sparehost", "-nodefaults", "-no-user-config", "-L", share,
                    "-machine", "virt", "-accel", "hvf", "-cpu", "host",
                    // One processor with several cores: Windows Pro uses two processors at most.
                    "-smp", "cpus=\(machine.cpu),sockets=1,cores=\(machine.cpu),threads=1", "-m", "\(machine.memoryGiB)G",
                    "-rtc", "base=localtime",
                    "-drive", "if=pflash,format=raw,readonly=on,file=\(Self.firmware)",
                    "-drive", "if=pflash,format=raw,file=\(Self.firmwareNotes)",
                    // 8 ports: with the usual 4, QEMU puts the later devices behind a slow USB 1 hub.
                    "-device", "qemu-xhci,id=usb,p2=8,p3=8", "-device", "usb-kbd,bus=usb.0", "-device", "usb-tablet,bus=usb.0",
                    "-drive", "if=none,id=system,format=raw,discard=unmap,file=\(Self.disk)",
                    "-device", "nvme,drive=system,serial=sparehost,bootindex=1"]
        // Setup has no driver for the virtual screen card yet, so it draws on the firmware's plain 800 x 600 one.
        if case .install = mode { list += ["-device", "ramfb"] }
        else { list += ["-device", "virtio-gpu-pci,xres=\(machine.width * machine.displayScale),yres=\(machine.height * machine.displayScale)"] }
        if case .install(let disc) = mode {
            list += ["-drive", "if=none,id=disc,media=cdrom,readonly=on,file=\(Self.escaped(disc))", "-device", "usb-storage,bus=usb.0,drive=disc,bootindex=0"]
        }
        if mode != .run {
            // Removable: Windows Setup looks for its answers only on such a disk. On the start list (last): the firmware
            // wakes only the USB disks on it, and its shell then finds startup.nsh there (2026-12-17).
            list += ["-drive", "if=none,id=answers,format=raw,file=\(Self.answers)", "-device", "usb-storage,bus=usb.0,drive=answers,removable=on,bootindex=2"]
        }
        if machine.network { list += ["-netdev", "user,id=net", "-device", "virtio-net-pci,netdev=net,romfile="] } else { list += ["-nic", "none"] }
        if mode == .run || mode == .firstStart {
            // After every other PCI device: a Windows installed before 1.2.1 keeps its network card where it knows it.
            list += ["-chardev", "socket,id=\(WindowsCompanionLine.id),path=\(Self.escaped(line)),server=on,wait=off", "-device", "virtio-serial-pci,id=line",
                     "-device", "virtserialport,bus=line.0,chardev=\(WindowsCompanionLine.id),name=\(WindowsCompanionLine.port),id=\(WindowsCompanionLine.id)",
                     "-chardev", "socket,id=\(WindowsClipboard.id),path=\(Self.escaped(clipboard)),server=on,wait=off",
                     "-device", "virtserialport,bus=line.0,chardev=\(WindowsClipboard.id),name=\(WindowsClipboard.port),id=\(WindowsClipboard.id)"]
        }
        if mode == .run { list += ["-audiodev", sound ? "coreaudio,id=sound" : "none,id=sound", "-device", "usb-audio,bus=usb.0,audiodev=sound"] }
        if mode == .run, sound, microphone != .off {
            // QEMU's USB sound card can't record, so the microphone sits on an HD Audio card of its own, which Windows has a
            // driver for. It is the last PCI device, so the network card stays where Windows knows it. This card always has
            // a speaker too, so Windows lists a second one: on the same "sound", it is heard whichever one Windows picks.
            if microphone == .silence { list += ["-audiodev", "none,id=mic"] }
            list += ["-device", "intel-hda,id=hda", "-device", "hda-micro,bus=hda.0,audiodev=\(microphone == .silence ? "mic" : "sound")"]
        }
        // No wait after each key: by default QEMU rests 10 ms, holds about 340 key movements and silently drops the rest, so a
        // long text typed on a busy Mac lost letters and Shift (2026-12-17).
        list += ["-qmp", "unix:\(Self.escaped(control)),server=on,wait=off", "-vnc", "unix:\(Self.escaped(screen)),key-delay-ms=0",
                 "-display", "none", "-monitor", "none", "-serial", "file:\(Self.serial)",
                 // Sparehost gone (a crash, Force Quit): QEMU ends too, as Apple's virtual Macs do.
                 "-run-with", "exit-with-parent=on"]
        return list
    }
}

/// QEMU's control protocol (QMP): one JSON object on each line.
public enum QMPMessage: Equatable {
    case greeting
    case reply(id: Int?, values: [String: String])
    case failure(id: Int?, message: String)
    /// "SHUTDOWN", with "reason" "guest-shutdown" and "guest" "true".
    case event(String, [String: String])

    public static func parse(_ line: Data) -> QMPMessage? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        func flat(_ value: Any?) -> [String: String] {
            guard let dictionary = value as? [String: Any] else { return [:] }
            return dictionary.compactMapValues { item in
                if let number = item as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
                if let text = item as? String { return text }
                return (item as? NSNumber)?.stringValue
            }
        }
        let id = object["id"] as? Int
        if object["QMP"] != nil { return .greeting }
        if let event = object["event"] as? String { return .event(event, flat(object["data"])) }
        if let error = object["error"] as? [String: Any] { return .failure(id: id, message: error["desc"] as? String ?? "QEMU refused") }
        if object["return"] != nil { return .reply(id: id, values: flat(object["return"])) }
        return nil
    }

    public static func command(_ name: String, _ arguments: [String: Any] = [:], id: Int) -> Data {
        var object: [String: Any] = ["execute": name, "id": id]
        if !arguments.isEmpty { object["arguments"] = arguments }
        return ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()) + Data([0x0A])
    }
}

/// Cuts a stream of bytes into lines.
public struct LineCutter {
    private var rest = Data()
    public init() {}
    public mutating func feed(_ data: Data) -> [Data] {
        rest += data
        var lines: [Data] = []
        while let end = rest.firstIndex(of: 0x0A) {
            lines.append(Data(rest[rest.startIndex..<end].filter { $0 != 0x0D }))
            rest = Data(rest[rest.index(after: end)...])
        }
        return lines
    }
}
