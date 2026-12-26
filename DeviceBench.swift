import SwiftUI
import AppKit
import CoreMIDI

let vanilla = Color(red: 0.96, green: 0.90, blue: 0.72)
let cream = Color(red: 0.87, green: 0.76, blue: 0.49)
let orange = Color(red: 0.95, green: 0.65, blue: 0.35)
let ink = Color(red: 0.23, green: 0.16, blue: 0.09)

func tap() { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) }

func tool(_ name: String) -> String? {
    ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

func run(_ name: String, _ args: [String]) -> String {
    guard let path = tool(name) else { return "\(name) is not installed" }
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return error.localizedDescription }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(decoding: data, as: UTF8.self)
}

func midiName(_ source: MIDIEndpointRef) -> String {
    var value: Unmanaged<CFString>?
    MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &value)
    return value.map { $0.takeRetainedValue() as String } ?? "MIDI device"
}

func midiSources() -> [(String, MIDIEndpointRef)] {
    (0..<MIDIGetNumberOfSources()).map { i in
        let s = MIDIGetSource(i)
        return (midiName(s), s)
    }
}

func describe(_ b: [UInt8]) -> [String] {
    var out: [String] = [], i = 0
    while i < b.count {
        let status = b[i], type = status & 0xF0, ch = Int(status & 0x0F) + 1
        if status < 0x80 || status >= 0xF0 { i += 1; continue }
        let size = (type == 0xC0 || type == 0xD0) ? 2 : 3
        if i + size > b.count { break }
        let a = Int(b[i + 1]), v = size == 3 ? Int(b[i + 2]) : 0
        switch type {
        case 0x90 where v > 0: out.append("Note on   ch \(ch)  note \(a)  velocity \(v)")
        case 0x80, 0x90: out.append("Note off  ch \(ch)  note \(a)")
        case 0xA0: out.append("Key pressure  ch \(ch)  note \(a)  value \(v)")
        case 0xB0: out.append("Control   ch \(ch)  CC \(a)  value \(v)")
        case 0xC0: out.append("Program   ch \(ch)  number \(a)")
        case 0xD0: out.append("Channel pressure  ch \(ch)  value \(a)")
        default: out.append("Pitch bend  ch \(ch)  value \((v << 7 | a) - 8192)")
        }
        i += size
    }
    return out
}

struct Device: Hashable {
    let kind: String, id: String
    var name: String { "\(kind): \(id)" }
}

final class Bench: ObservableObject {
    @Published var devices: [Device] = []
    @Published var picked: Device?
    @Published var lines: [String] = []
    @Published var sessions: [URL] = []
    @Published var viewing: URL?
    @Published var filter = ""
    @Published var command = ""
    @Published var hit: Set<String> = []
    @Published var showTest = false
    @Published var showCode = true
    @Published var busy = false
    @Published var board = "arduino:avr:uno"
    @Published var sketch = "void setup() {\n  Serial.begin(115200);\n}\n\nvoid loop() {\n  Serial.println(\"hello\");\n  delay(1000);\n}\n"
    @Published var script = "echo hello from Device Bench\ngetprop ro.product.model\n"

    func deploy() {
        guard let d = picked, !busy else { return }
        var steps: [[String]] = []
        do {
            if d.kind == "serial" {
                guard let cli = tool("arduino-cli") else { add(["Install arduino-cli first"]); return }
                let dir = folder.appendingPathComponent("Sketch")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try sketch.write(to: dir.appendingPathComponent("Sketch.ino"), atomically: true, encoding: .utf8)
                steps = [[cli, "compile", "--upload", "-p", d.id, "-b", board, dir.path]]
            } else if d.kind == "android" {
                guard let adb = tool("adb") else { add(["Install adb first"]); return }
                let file = folder.appendingPathComponent("script.sh")
                try script.write(to: file, atomically: true, encoding: .utf8)
                let remote = "/data/local/tmp/devicebench.sh"
                steps = [[adb, "-s", d.id, "push", file.path, remote], [adb, "-s", d.id, "shell", "sh", remote]]
            } else { return }
        } catch { add([error.localizedDescription]); return }
        execute(steps, on: d)
    }

    func install() {
        guard let d = picked, !busy, d.kind == "android" || d.kind == "iphone" else { return }
        let panel = NSOpenPanel()
        panel.message = d.kind == "android" ? "Choose an .apk file" : "Choose a signed .app"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if d.kind == "android" {
            guard let adb = tool("adb") else { add(["Install adb first"]); return }
            execute([[adb, "-s", d.id, "install", "-r", url.path]], on: d)
        } else {
            execute([["/usr/bin/xcrun", "devicectl", "device", "install", "app", "--device", d.id, url.path]], on: d)
        }
    }

    private func execute(_ steps: [[String]], on d: Device) {
        stop()
        newSession(d)
        busy = true
        add(["Working..."])
        DispatchQueue.global().async {
            for step in steps {
                let p = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: step[0])
                p.arguments = Array(step.dropFirst())
                p.standardOutput = pipe
                p.standardError = pipe
                var ok = false
                do {
                    try p.run()
                    while true {
                        let data = pipe.fileHandleForReading.availableData
                        if data.isEmpty { break }
                        let out = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                        if !out.isEmpty { DispatchQueue.main.async { self.add(out) } }
                    }
                    p.waitUntilExit()
                    ok = p.terminationStatus == 0
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async { self.add([message]) }
                }
                DispatchQueue.main.async { self.add([ok ? "Step succeeded" : "Step FAILED"]) }
                if !ok { break }
            }
            DispatchQueue.main.async { self.busy = false }
        }
    }

    func mark(_ messages: [String]) {
        for m in messages {
            let w = m.split(separator: " ").map(String.init)
            if w.count > 5, w[0] == "Note", w[1] == "on" { hit.insert((w[3] == "10" ? "pad" : "key") + w[5]) }
            else if w.count > 4, w[0] == "Control" { hit.insert("cc" + w[4]) }
            else if w.first == "Pitch" { hit.insert("bend") }
        }
    }

    private var process: Process?
    private var source: FileHandle?
    private var serial: FileHandle?
    private var current: URL?
    private var writer: FileHandle?
    private var buffer = Data()
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("DeviceBench")

    private var client = MIDIClientRef()
    private var midiIn = MIDIPortRef()
    private var midiSource: MIDIEndpointRef?

    init() {
        UserDefaults.standard.set(false, forKey: "NSAutomaticQuoteSubstitutionEnabled")
        UserDefaults.standard.set(false, forKey: "NSAutomaticDashSubstitutionEnabled")
        MIDIClientCreateWithBlock("DeviceBench" as CFString, &client, nil)
        MIDIInputPortCreateWithBlock(client, "Input" as CFString, &midiIn) { [weak self] list, _ in
            var found: [String] = []
            for packet in list.unsafeSequence() {
                let start = UnsafeRawPointer(packet).advanced(by: MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!)
                let bytes = UnsafeRawBufferPointer(start: start, count: Int(packet.pointee.length))
                found += describe(Array(bytes))
            }
            if !found.isEmpty {
                DispatchQueue.main.async { if self?.midiSource != nil { self?.add(found); self?.mark(found) } }
            }
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        list()
        refresh()
    }

    var shown: [String] { filter.isEmpty ? lines : lines.filter { $0.localizedCaseInsensitiveContains(filter) } }

    func list() {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        sessions = all.filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func refresh() {
        DispatchQueue.global().async {
            var found: [Device] = []
            if tool("adb") != nil {
                for line in run("adb", ["devices"]).split(separator: "\n") {
                    let parts = line.split(separator: "\t")
                    if parts.count == 2 { found.append(Device(kind: "android", id: String(parts[0]))) }
                }
            }
            if tool("idevice_id") != nil {
                for id in run("idevice_id", ["-l"]).split(whereSeparator: \.isWhitespace) {
                    found.append(Device(kind: "iphone", id: String(id)))
                }
            }
            for f in (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [] where f.hasPrefix("cu.usb") {
                found.append(Device(kind: "serial", id: "/dev/" + f))
            }
            DispatchQueue.main.async {
                found += midiSources().map { Device(kind: "midi", id: $0.0) }
                self.devices = found
                if !found.contains(where: { $0 == self.picked }) { self.picked = found.first }
            }
        }
    }

    private func newSession(_ d: Device) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = folder.appendingPathComponent("\(f.string(from: Date())) \(d.kind).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        writer = try? FileHandle(forWritingTo: url)
        current = url
        viewing = url
        lines = []
        hit = []
        list()
    }

    func add(_ new: [String]) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let stamped = new.map { "\(time)  \($0)" }
        try? writer?.write(contentsOf: Data((stamped.joined(separator: "\n") + "\n").utf8))
        if viewing == current { lines = Array((lines + stamped).suffix(2000)) }
    }

    private func listen(_ handle: FileHandle) {
        source = handle
        buffer = Data()
        handle.readabilityHandler = { h in
            let data = h.availableData
            DispatchQueue.main.async {
                guard self.source === h else { return }
                if data.isEmpty { self.add(["-- Stream ended --"]); self.stop(); return }
                self.buffer.append(data)
                var parts = self.buffer.split(separator: 10, omittingEmptySubsequences: false)
                self.buffer = Data(parts.removeLast())
                if !parts.isEmpty { self.add(parts.map { String(decoding: $0, as: UTF8.self) }) }
            }
        }
    }

    func start() {
        guard let d = picked else { return }
        stop()
        newSession(d)
        if d.kind == "serial" { openSerial(d.id); return }
        if d.kind == "midi" {
            guard let match = midiSources().first(where: { $0.0 == d.id }) else { add(["Device not found. Press Refresh."]); return }
            midiSource = match.1
            MIDIPortConnectSource(midiIn, match.1, nil)
            add(["Listening. Press keys and pads, turn knobs."])
            return
        }
        let android = d.kind == "android"
        guard let path = tool(android ? "adb" : "idevicesyslog") else { add(["Log tool is not installed"]); return }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = android ? ["-s", d.id, "logcat", "-T", "100"] : ["-u", d.id]
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { add([error.localizedDescription]); return }
        process = p
        listen(pipe.fileHandleForReading)
    }

    private func openSerial(_ path: String) {
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { add(["Could not open \(path). Is another app using it?"]); return }
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        cfsetspeed(&t, speed_t(B115200))
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        tcsetattr(fd, TCSANOW, &t)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        serial = handle
        listen(handle)
    }

    func stop() {
        if let s = midiSource { MIDIPortDisconnectSource(midiIn, s) }
        midiSource = nil
        source?.readabilityHandler = nil
        source = nil
        serial = nil
        process?.terminate()
        process = nil
    }

    func send() {
        guard let s = serial, !command.isEmpty else { return }
        do {
            try s.write(contentsOf: Data((command + "\n").utf8))
            add(["> " + command])
            command = ""
        } catch { add(["Send failed"]) }
    }

    func checks() {
        guard let d = picked, d.kind == "android" || d.kind == "iphone" else { return }
        stop()
        newSession(d)
        DispatchQueue.global().async {
            let jobs: [(String, [String])] = d.kind == "android"
                ? [("Model", ["getprop", "ro.product.model"]), ("Android", ["getprop", "ro.build.version.release"]),
                   ("Battery", ["dumpsys", "battery"]), ("Storage", ["df", "-h", "/data"])]
                    .map { ($0.0, ["-s", d.id, "shell"] + $0.1) }
                : [("Model", ["-k", "ProductType"]), ("iOS", ["-k", "ProductVersion"]),
                   ("Battery", ["-q", "com.apple.mobile.battery"])].map { ($0.0, ["-u", d.id] + $0.1) }
            if d.kind == "iphone" {
                let pair = run("idevicepair", ["-u", d.id, "validate"])
                DispatchQueue.main.async { self.add(["[Pairing] " + pair.trimmingCharacters(in: .whitespacesAndNewlines)]) }
            }
            for (title, args) in jobs {
                let out = run(d.kind == "android" ? "adb" : "ideviceinfo", args)
                DispatchQueue.main.async { self.add(out.split(separator: "\n").map { "[\(title)] \($0)" }) }
            }
        }
    }

    func openSession(_ url: URL) {
        viewing = url
        let text = (try? String(decoding: Data(contentsOf: url), as: UTF8.self)) ?? ""
        lines = Array(text.split(separator: "\n").map(String.init).suffix(2000))
    }

    func export() {
        guard let url = viewing else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        if panel.runModal() == .OK, let to = panel.url {
            try? Data(contentsOf: url).write(to: to)
        }
    }
}

final class Pointer: ObservableObject { @Published var at = CGPoint(x: -999, y: -999) }

struct Frost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .underWindowBackground
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct Pill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Capsule().fill(configuration.isPressed ? orange : vanilla))
            .overlay(Capsule().stroke(cream, lineWidth: 1.5))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.2), value: configuration.isPressed)
    }
}

struct GlowButton: View {
    let title: String
    let action: () -> Void
    @EnvironmentObject var pointer: Pointer

    var body: some View {
        Button(title) { tap(); action() }
            .buttonStyle(Pill())
            .background(GeometryReader { g in
                let f = g.frame(in: .named("root")), p = pointer.at
                let d = hypot(max(f.minX - p.x, 0, p.x - f.maxX), max(f.minY - p.y, 0, p.y - f.maxY))
                Capsule().fill(orange).padding(-4).blur(radius: 9).opacity(max(0, 1 - d / 90))
            })
            .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

struct MPKTest: View {
    @ObservedObject var bench: Bench

    func row(_ title: String, _ items: [(String, String)]) -> some View {
        let done = items.filter { bench.hit.contains($0.0) }.count
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(title): \(done) of \(items.count)").font(.headline)
            HStack(spacing: 3) {
                ForEach(items, id: \.0) { item in
                    Text(item.1).font(.system(size: 10))
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(RoundedRectangle(cornerRadius: 6)
                            .fill(bench.hit.contains(item.0) ? orange : vanilla))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(cream))
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Keys", (48...72).map { ("key\($0)", "\($0 - 47)") })
            row("Pads, bank A", (36...43).map { ("pad\($0)", "\($0 - 35)") })
            row("Pads, bank B", (44...51).map { ("pad\($0)", "\($0 - 43)") })
            row("Knobs", (70...77).map { ("cc\($0)", "K\($0 - 69)") })
            row("Joystick", [("bend", "Left / right"), ("cc1", "Up / down")])
            Button("Reset test") { tap(); bench.hit = [] }.buttonStyle(Pill())
        }
    }
}

struct CodePanel: View {
    @ObservedObject var bench: Bench

    var body: some View {
        let kind = bench.picked?.kind ?? ""
        VStack(alignment: .leading, spacing: 8) {
            if kind == "android" {
                Text("Android shell script")
                TextEditor(text: $bench.script)
            } else if kind == "iphone" {
                Text("Build and sign your app in Xcode, then install it here.")
            } else {
                Text(kind == "serial" ? "Arduino sketch" : "Arduino sketch. Select a serial board to upload it.")
                TextField("Board (FQBN)", text: $bench.board).textFieldStyle(.roundedBorder)
                TextEditor(text: $bench.sketch)
            }
            HStack(spacing: 12) {
                if kind == "serial" { Button("Compile and upload") { tap(); bench.deploy() }.buttonStyle(Pill()) }
                if kind == "android" { Button("Push and run script") { tap(); bench.deploy() }.buttonStyle(Pill()) }
                if kind == "android" || kind == "iphone" { Button("Install app") { tap(); bench.install() }.buttonStyle(Pill()) }
                if bench.busy { ProgressView().controlSize(.small) }
            }.disabled(bench.busy)
        }
        .font(.system(size: 12, design: .monospaced))
        .frame(maxHeight: 280)
    }
}

struct ContentView: View {
    @StateObject var bench = Bench()
    let pointer = Pointer()

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        if bench.devices.isEmpty { Text("No devices found. Check the cable, then Refresh.") }
                        ForEach(bench.devices, id: \.self) { d in
                            Button((bench.picked == d ? "✓ " : "") + d.name) { tap(); bench.picked = d }
                                .buttonStyle(Pill())
                        }
                    }.padding(3)
                }
                GlowButton(title: "Refresh", action: bench.refresh)
                GlowButton(title: "Start", action: bench.start)
                GlowButton(title: "Stop", action: bench.stop)
                GlowButton(title: "Run checks", action: bench.checks)
                GlowButton(title: "MPK test") { bench.showTest.toggle(); bench.showCode = false }
            }
            HStack(spacing: 12) {
                Menu("Saved sessions") {
                    ForEach(bench.sessions, id: \.self) { url in
                        Button(url.lastPathComponent) { bench.openSession(url) }
                    }
                }.frame(width: 170)
                TextField("Filter the log", text: $bench.filter).textFieldStyle(.roundedBorder)
                GlowButton(title: "Export", action: bench.export)
                GlowButton(title: "Code") { bench.showCode.toggle(); bench.showTest = false }
            }
            if bench.showTest { MPKTest(bench: bench) }
            if bench.showCode { CodePanel(bench: bench) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(bench.shown.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled).id(i)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .background(RoundedRectangle(cornerRadius: 16).fill(vanilla.opacity(0.55)))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(cream, lineWidth: 2))
                .onChange(of: bench.lines) { proxy.scrollTo(bench.shown.count - 1) }
            }
            HStack(spacing: 12) {
                TextField("Serial command", text: $bench.command)
                    .textFieldStyle(.roundedBorder).onSubmit(bench.send)
                GlowButton(title: "Send", action: bench.send)
            }
        }
        .padding(20)
        .foregroundStyle(ink)
        .tint(orange)
        .frame(minWidth: 820, minHeight: 720)
        .coordinateSpace(name: "root")
        .onContinuousHover(coordinateSpace: .named("root")) { phase in
            if case .active(let p) = phase { pointer.at = p } else { pointer.at = CGPoint(x: -999, y: -999) }
        }
        .background(ZStack { Frost(); vanilla.opacity(0.55) }.ignoresSafeArea())
        .environmentObject(pointer)
        .preferredColorScheme(.light)
        .onDisappear(perform: bench.stop)
    }
}

@main
struct DeviceBenchApp: App {
    var body: some Scene {
        WindowGroup("Device Bench") { ContentView() }
            .windowStyle(.hiddenTitleBar)
    }
}
