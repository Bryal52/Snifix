import Darwin
import Foundation
import IOKit

/// iPhones and iPads currently plugged into the Mac by USB.
enum AppleUSB {
    static func connectedDevices() -> [String] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            let vendor = IORegistryEntryCreateCFProperty(service, "idVendor" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int
            let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            if vendor == 0x05AC, let name, name.contains("iPhone") || name.contains("iPad") { names.append(name) }
        }
        return names
    }
}

struct AndroidDevice: Identifiable, Hashable {
    var id: String { serial }
    var serial: String
    var state: String
    var model: String
    var proxied = false
}

/// Drives Android phones over adb: traffic goes through the USB cable with `adb reverse`.
final class AndroidBridge {
    let adb: String?

    init() {
        adb = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
               NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func devices() -> [AndroidDevice] {
        guard adb != nil else { return [] }
        // Asked every 2 seconds, so the running adb server is asked directly; the adb tool (a new process) is
        // only started when there is no server yet, and it starts one
        let list = askServer("host:devices-l") ?? run(["devices", "-l"])
        return list.split(separator: "\n").filter { !$0.hasPrefix("List of devices") && !$0.hasPrefix("*") }.compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { return nil }
            let model = parts.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
            return AndroidDevice(serial: parts[0], state: parts[1], model: model ?? parts[0])
        }
    }

    /// One request to the adb server on this Mac: "<4 hex digits: length><request>" → "OKAY<length><answer>".
    private func askServer(_ request: String) -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(5037).bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return nil }
        let message = Array((String(format: "%04x", request.utf8.count) + request).utf8)
        guard send(fd, message, message.count, 0) == message.count else { return nil }
        func read(_ count: Int) -> String? {
            var bytes = [UInt8](repeating: 0, count: count)
            var have = 0
            while have < count {
                let n = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + have, count - have, 0) }
                guard n > 0 else { return nil }
                have += n
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        guard read(4) == "OKAY", let size = read(4).flatMap({ Int($0, radix: 16) }) else { return nil }
        return size == 0 ? "" : read(size)
    }

    func connect(_ serial: String, port: Int) -> Bool {
        _ = run(["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        _ = run(["-s", serial, "shell", "settings", "put", "global", "http_proxy", "127.0.0.1:\(port)"])
        return currentProxy(serial) == "127.0.0.1:\(port)"
    }

    func disconnect(_ serial: String, port: Int) {
        _ = run(["-s", serial, "shell", "settings", "put", "global", "http_proxy", ":0"])
        _ = run(["-s", serial, "reverse", "--remove", "tcp:\(port)"])
    }

    func currentProxy(_ serial: String) -> String {
        run(["-s", serial, "shell", "settings", "get", "global", "http_proxy"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Copies the certificate to Downloads on the phone and opens the security settings there.
    func pushCertificate(_ serial: String, der: Data) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Snifix-CA.crt")
        guard (try? der.write(to: tmp)) != nil else { return false }
        let out = run(["-s", serial, "push", tmp.path, "/sdcard/Download/Snifix-CA.crt"])
        _ = run(["-s", serial, "shell", "am", "start", "-a", "android.settings.SECURITY_SETTINGS"])
        return !out.lowercased().contains("error")
    }

    @discardableResult
    func run(_ args: [String]) -> String {
        guard let adb else { return "" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
