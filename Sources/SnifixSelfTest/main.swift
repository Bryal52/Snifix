import NIOConcurrencyHelpers
import Foundation
import SnifixCore

ScriptWorker.runIfRequested()

func resolve(_ host: String) -> String {
    var info: UnsafeMutablePointer<addrinfo>?
    var hints = addrinfo(); hints.ai_family = AF_INET
    guard getaddrinfo(host, nil, &hints, &info) == 0, let first = info?.pointee.ai_addr else { return "0.0.0.0" }
    defer { freeaddrinfo(info) }
    var buf = [CChar](repeating: 0, count: 64)
    getnameinfo(first, socklen_t(first.pointee.sa_len), &buf, 64, nil, 0, NI_NUMERICHOST)
    return String(cString: buf)
}

// End-to-end check of the proxy: real requests through curl, with and without rules.

final class PrintSink: FlowSink, @unchecked Sendable {
    let lock = NSLock()
    var flows: [Int: FlowData] = [:]
    func emit(_ event: FlowEvent) {
        guard case .updated(let f) = event else { return }
        lock.withLock { flows[f.id] = f }
    }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snifix-selftest-\(getpid())")
let ca = try CertificateAuthority(directory: dir, name: "Snifix Self-Test CA")
let caFile = dir.appendingPathComponent("snifix-ca.pem").path
let sink = PrintSink()
var settings = ProxySettings()
settings.port = 19090
// The self-test's requests come from this Mac
settings.macCapture = true
var rules = RulesDocument()
var local = Rule(name: "Мок профиля", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://example.com/mock/*"))
local.mapLocal.body = #"{"name":"Snifix","ok":true}"#
var rewrite = Rule(name: "Заголовок", kind: .rewrite, matcher: RuleMatcher(pattern: "*example.com*"))
var step = RewriteStep(); step.operation = .setHeader; step.key = "X-Snifix"; step.value = "yes"
rewrite.rewrite = [step]
var script = Rule(name: "Скрипт", kind: .script, matcher: RuleMatcher(pattern: "https://example.com/mock/script"))
script.script = "function onResponse(c,u,req,res){ res.body.patched = 42; return res; }"
var block = Rule(name: "Блок", kind: .block, matcher: RuleMatcher(pattern: "*/blocked"))
block.blockMode = .notFound
rules.rules = [local, rewrite, script, block]
rules.sslBypass = []
let engine = ProxyEngine(ca: ca, sink: sink, rules: rules, settings: settings)
engine.accessCheckInterval = 1
try engine.start()

var failures = 0
func curl(_ args: [String]) -> (String, Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    p.arguments = ["-s", "-i", "--max-time", "20", "--proxy", "http://127.0.0.1:19090", "--cacert", caFile] + args
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), p.terminationStatus)
}
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "✓ \(name)" : "✗ \(name) \(detail.prefix(400))")
    if !ok { failures += 1 }
}

var (out, code) = curl(["http://example.com/"])
check("HTTP через прокси", code == 0 && out.contains("200") && out.contains("Example Domain"), out)
check("Rewrite добавил заголовок", out.lowercased().contains("x-snifix: yes"), out)
(out, code) = curl(["https://example.com/"])
check("HTTPS расшифрован", code == 0 && out.contains("200") && out.contains("Example Domain"), out)
(out, code) = curl(["https://example.com/mock/profile"])
check("Map Local", out.contains(#""name":"Snifix""#), out)
(out, code) = curl(["https://example.com/mock/script"])
check("Скрипт изменил JSON", out.contains("\"patched\":42"), out)
(out, code) = curl(["https://example.com/blocked"])
check("Блокировка 404", out.contains("404"), out)
(out, code) = curl(["--compressed", "https://www.google.com/"])
check("Сжатый ответ (gzip/br)", code == 0 && out.contains("HTTP/1.1 200"), String(out.prefix(300)))
(out, code) = curl(["-X", "POST", "-d", "a=1&b=2", "https://httpbin.org/post"])
check("POST с телом", out.contains("\"a\": \"1\""), out)
(out, code) = curl(["http://snifix.cert/cert.pem"])
check("Страница сертификата", out.contains("BEGIN CERTIFICATE"), out)
(out, _) = curl(["http://127.0.0.1:19090/proxy.pac"])
check("PAC файл", out.contains("FindProxyForURL"), out)

// HTTP/2: client ↔ Snifix and Snifix ↔ server
(out, code) = curl(["--http2", "-o", "/dev/null", "-w", "%{http_version}", "https://www.google.com/"])
check("HTTP/2 от клиента до Snifix", code == 0 && out.hasSuffix("2"), out)
(out, code) = curl(["--http1.1", "-o", "/dev/null", "-w", "%{http_version}", "https://www.cloudflare.com/"])
check("HTTP/1.1 клиент к HTTP/2 серверу", code == 0 && out.hasSuffix("1.1"), out)
(out, code) = curl(["--http2", "-X", "POST", "-H", "Content-Type: application/json", "-d", #"{"pin":"1234"}"#, "https://httpbin.org/post"])
check("HTTP/2 POST с телом", code == 0 && out.contains("\"pin\": \"1234\""), String(out.prefix(300)))
(out, code) = curl(["--http2", "-o", "/dev/null", "-w", "%{size_download}", "https://speed.cloudflare.com/__down?bytes=2000000"])
check("HTTP/2 загрузка 2 МБ", code == 0 && out.hasSuffix("2000000"), out)
let parallelURLs = (1...6).map { "https://www.google.com/robots.txt?n=\($0)" }
(out, code) = curl(["--http2", "--parallel", "--parallel-max", "6", "-o", "/dev/null", "-o", "/dev/null", "-o", "/dev/null",
                    "-o", "/dev/null", "-o", "/dev/null", "-o", "/dev/null", "-w", "%{http_code} "] + parallelURLs)
check("6 параллельных запросов по HTTP/2", code == 0 && out.components(separatedBy: "200").count == 7, out)
Thread.sleep(forTimeInterval: 0.3)
let h2Flows = sink.lock.withLock { sink.flows.values.filter { $0.response?.version == "HTTP/2" } }
check("Ответы серверов по HTTP/2", h2Flows.count >= 7, "\(h2Flows.count)")
check("Запрос клиента записан как HTTP/2", sink.lock.withLock { sink.flows.values.contains { $0.request.version == "HTTP/2" } })

// WebSocket through the proxy: URLSession tunnels via CONNECT, Snifix decrypts and relays frames
final class TrustCA: NSObject, URLSessionDelegate {
    let anchor: SecCertificate
    init(_ der: Data) { anchor = SecCertificateCreateWithData(nil, der as CFData)! }
    func urlSession(_ s: URLSession, didReceive c: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = c.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        completionHandler(SecTrustEvaluateWithError(trust, nil) ? .useCredential : .cancelAuthenticationChallenge,
                          URLCredential(trust: trust))
    }
}
let config = URLSessionConfiguration.ephemeral
config.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 19090,
                                    "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 19090]
let session = URLSession(configuration: config, delegate: TrustCA(ca.certificateDER), delegateQueue: nil)
let ws = session.webSocketTask(with: URL(string: "wss://echo.websocket.org/")!)
ws.resume()
let wsDone = DispatchSemaphore(value: 0)
var echoed = ""
ws.send(.string("привет от Snifix")) { _ in }
func receiveEcho() {
    ws.receive { result in
        if case .success(.string(let s)) = result, s.contains("Snifix") { echoed = s; wsDone.signal() }
        else if case .success = result { receiveEcho() }
        else { wsDone.signal() }
    }
}
receiveEcho()
_ = wsDone.wait(timeout: .now() + 15)
ws.cancel(with: .normalClosure, reason: nil)
check("WebSocket через прокси", echoed == "привет от Snifix", echoed)
Thread.sleep(forTimeInterval: 0.5)
let wsFlow = sink.lock.withLock { sink.flows.values.first { $0.isWebSocket } }
check("WebSocket сообщения записаны", (wsFlow?.webSocketMessages.count ?? 0) >= 2, "\(wsFlow?.webSocketMessages.count ?? -1)")

// WebSocket payloads have their own store: past its limit the oldest are removed, the messages stay
ProxyLimitsForTest.setWebSocketLimit(1)
let ws2 = session.webSocketTask(with: URL(string: "wss://echo.websocket.org/?store")!)
ws2.resume()
let ws2Done = DispatchSemaphore(value: 0)
ws2.send(.string("store test from Snifix")) { _ in }
func receiveEcho2() {
    ws2.receive { result in
        if case .success(.string(let s)) = result, s.contains("store test") { ws2Done.signal() }
        else if case .success = result { receiveEcho2() }
        else { ws2Done.signal() }
    }
}
receiveEcho2()
_ = ws2Done.wait(timeout: .now() + 15)
Thread.sleep(forTimeInterval: 0.3)
let storeWhileOpen = ProxyLimitsForTest.webSocketStored
let ws2Flow = sink.lock.withLock { sink.flows.values.first { $0.isWebSocket && $0.request.url.contains("store") } }
let ws2Messages = (ws2Flow?.webSocketMessages ?? []).filter { $0.opcode == 1 }
check("WebSocket store removes the oldest payloads past its limit",
      ws2Messages.count >= 2 && ws2Messages.allSatisfy { $0.payload.isEmpty && ($0.droppedSize ?? 0) > 0 } && storeWhileOpen <= 1,
      "\(ws2Messages.map { "\($0.payload.count)/\($0.droppedSize ?? -1)" }) store \(storeWhileOpen)")
ws2.cancel(with: .normalClosure, reason: nil)
ProxyLimitsForTest.setWebSocketLimit(256 * 1024 * 1024)
// The server side of a TLS connection can take a few seconds to finish closing
for _ in 0..<20 where ProxyLimitsForTest.webSocketStored != 0 { Thread.sleep(forTimeInterval: 0.5) }
check("WebSocket store is empty after the connections closed", ProxyLimitsForTest.webSocketStored == 0, "\(ProxyLimitsForTest.webSocketStored)")

// A client that rejects the Snifix certificate (like an app with pinning)
func curlNoCA(_ url: String, proxy: String = "127.0.0.1") -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    p.arguments = ["-s", "-o", "/dev/null", "--max-time", "20", "--proxy", "http://\(proxy):19090", url]
    try? p.run(); p.waitUntilExit()
    return p.terminationStatus
}
check("Пиннинг: первый запрос отклонён клиентом", curlNoCA("https://www.wikipedia.org/") != 0)
Thread.sleep(forTimeInterval: 0.3)
check("Пиннинг: хост пропускается без расшифровки", curlNoCA("https://www.wikipedia.org/") == 0)
// Another device on the network: refused until allowed, never reaches this computer's localhost
let lan = NetworkInfo.primaryAddress() ?? "127.0.0.1"
var asked: [String] = []
engine.onAccessRequest = { address, _ in asked.append(address) }
if lan != "127.0.0.1" && NetworkInfo.isPrivate(lan) {
    // The Mac's own LAN address counts as this computer, so pretend it is another device
    var s2 = engine.settings; s2.remoteAccess = .ask; engine.settings = s2
    let remote = ClientInfo(address: "192.168.77.7", port: 1, isLocal: false)
    check("Unknown device is refused", !engine.allowsForTest(remote))
    Thread.sleep(forTimeInterval: 0.1)
    check("User is asked about it", asked.contains("192.168.77.7"))
    s2.approvedClients = ["192.168.77.7"]; s2.approvedAt = ["192.168.77.7": Date().addingTimeInterval(-40 * 86400)]; engine.settings = s2
    check("An approval older than 30 days asks again", !engine.allowsForTest(remote))
    s2.approvedAt = ["192.168.77.7": Date()]; engine.settings = s2
    check("Allowed device passes", engine.allowsForTest(remote))
    check("Internet address never passes", !engine.allowsForTest(ClientInfo(address: "8.8.8.8", port: 1, isLocal: false)))
    s2.remoteAccess = .never; engine.settings = s2
    check("\"Nobody\" refuses even allowed devices", !engine.allowsForTest(remote))
    s2.remoteAccess = .always; engine.settings = s2
}
check("Localhost is off limits for other devices", ProxyLimitsForTest.isLoopback("127.0.0.1") && ProxyLimitsForTest.isLoopback("localhost") && !ProxyLimitsForTest.isLoopback("192.168.1.5"))
// 2130706433 is 127.0.0.1 written as one number: the check must look at where the connection really goes
let disguised = RequestData(method: "GET", scheme: "http", host: "2130706433", port: 19090, path: "/proxy.pac", headers: [], body: Data())
let blocked = await engine.sendForTest(disguised, remoteClient: true)
check("Disguised localhost is blocked for other devices", blocked?.contains("localhost") == true, blocked ?? "went through")
let fromHere = await engine.sendForTest(disguised, remoteClient: false)
check("This computer still reaches its own localhost", fromHere == nil, fromHere ?? "")

// A catastrophic regex gives up instead of hanging
var slow = RuleMatcher(pattern: "^(a+)+$", useRegex: true)
slow.includeSubpaths = false
let evil = RequestData(method: "GET", scheme: "https", host: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.example", port: 443,
                       path: "/" + String(repeating: "a", count: 60) + "!", headers: [], body: Data())
let regexStart = Date()
_ = slow.matches(evil)
check("Slow regex stops within a moment", Date().timeIntervalSince(regexStart) < 1, "\(Date().timeIntervalSince(regexStart))s")

// Map Local from a folder: nothing outside the folder
let mocks = dir.appendingPathComponent("mocks")
try FileManager.default.createDirectory(at: mocks.appendingPathComponent("users"), withIntermediateDirectories: true)
try Data(#"{"id":42}"#.utf8).write(to: mocks.appendingPathComponent("users/42.json"))
try Data("secret".utf8).write(to: dir.appendingPathComponent("secret.txt"))
try? FileManager.default.createSymbolicLink(at: mocks.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("secret.txt"))
try? FileManager.default.createSymbolicLink(at: mocks.appendingPathComponent("users/7.json"), withDestinationURL: dir.appendingPathComponent("secret.txt"))
var folder = Rule(name: "Folder", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://example.com/api/*"))
folder.mapLocal.source = .directory
folder.mapLocal.path = mocks.path
engine.rules.rules.insert(folder, at: 0)
(out, _) = curl(["https://example.com/api/users/42"])
check("Map Local folder serves its files", out.contains(#""id":42"#), out)
(out, _) = curl(["https://example.com/api/%2E%2E/secret.txt"])
check("Map Local folder blocks ..", !out.contains("secret") || out.contains("not found"), out)
(out, _) = curl(["https://example.com/api/link"])
check("Map Local folder blocks symlinks out", !out.contains("\r\n\r\nsecret"), out)
(out, _) = curl(["https://example.com/api/users/7"])
check("Map Local folder blocks symlinks it would add .json to", !out.contains("\r\n\r\nsecret"), out)
// A pipe never ends: reading one as a mock would hang the request
let pipePath = mocks.appendingPathComponent("pipe.json").path
mkfifo(pipePath, 0o600)
let pipeStart = Date()
(out, _) = curl(["https://example.com/api/pipe.json"])
check("Map Local does not read pipes", out.contains("404") && Date().timeIntervalSince(pipeStart) < 5, String(out.prefix(200)))
engine.rules.rules.removeAll { $0.name == "Folder" }

// A script stuck in a loop is stopped instead of hanging requests
var loop = Rule(name: "Loop", kind: .script, matcher: RuleMatcher(pattern: "https://httpbin.org/uuid"))
loop.script = "function onResponse(c,u,q,r){ while(true){} }"
engine.rules.rules.append(loop)
let started = Date()
(out, code) = curl(["https://httpbin.org/uuid"])
check("Endless script is stopped", code == 0 && out.contains("200") && Date().timeIntervalSince(started) < 15, "\(Date().timeIntervalSince(started))s \(out.prefix(80))")
engine.rules.rules.removeAll { $0.name == "Loop" }
(out, code) = curl(["https://example.com/mock/script"])
check("Scripts work again after an endless one was stopped", out.contains("\"patched\":42"), out)
var logLine = Rule(name: "Log", kind: .script, matcher: RuleMatcher(pattern: "https://example.com/logtest"))
logLine.script = "function onRequest(c,u,r){ console.log('seen ' + r.method); return r; }"
engine.rules.rules.insert(logLine, at: 0)
final class Lines: @unchecked Sendable { let lock = NSLock(); var all: [String] = [] }
let logs = Lines()
await engine.scripts.setLogHandler { line in logs.lock.withLock { logs.all.append(line) } }
(out, code) = curl(["https://example.com/logtest"])
Thread.sleep(forTimeInterval: 0.3)
check("Script console.log reaches Snifix", logs.lock.withLock { logs.all }.contains("[Log] seen GET"), "\(logs.lock.withLock { logs.all })")
engine.rules.rules.removeAll { $0.name == "Log" }
// A script that prints or allocates without end is cut off, and the request still goes through
var flood = Rule(name: "Flood", kind: .script, matcher: RuleMatcher(pattern: "https://example.com/flood"))
flood.script = "function onRequest(c,u,r){ for (let i = 0; i < 5000; i++) console.log('x'.repeat(50000)); return r; }"
var hungry = Rule(name: "Hungry", kind: .script, matcher: RuleMatcher(pattern: "https://example.com/hungry"))
hungry.script = "function onRequest(c,u,r){ let a = []; while (true) a.push(new Uint8Array(20000000).fill(1)); }"
engine.rules.rules.insert(contentsOf: [flood, hungry], at: 0)
logs.lock.withLock { logs.all = [] }
(out, code) = curl(["https://example.com/flood"])
Thread.sleep(forTimeInterval: 0.3)
let flooded = logs.lock.withLock { logs.all }
check("Script output is limited", code == 0 && flooded.count == 201 && flooded.allSatisfy { $0.count <= 4001 }, "\(flooded.count) lines")
logs.lock.withLock { logs.all = [] }
(out, code) = curl(["https://example.com/hungry"])
Thread.sleep(forTimeInterval: 0.3)
check("Script that takes too much memory is stopped", code == 0 && logs.lock.withLock { logs.all }.contains { $0.contains("stopped") },
      "\(logs.lock.withLock { logs.all })")
engine.rules.rules.removeAll { $0.name == "Flood" || $0.name == "Hungry" }

// Map Local: an edited mock answers the very next request, and the app is told not to cache it
var fresh = Rule(name: "Кэш", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://example.com/fresh", includeSubpaths: false))
fresh.mapLocal.headers = [HTTPHeader("Content-Type", "application/json"), HTTPHeader("Cache-Control", "max-age=31536000"),
                          HTTPHeader("ETag", "\"v1\""), HTTPHeader("Last-Modified", "Mon, 01 Jan 2024 00:00:00 GMT")]
fresh.mapLocal.body = #"{"v":1}"#
engine.rules.rules.insert(fresh, at: 0)
(out, _) = curl(["https://example.com/fresh"])
let freshHead = out.lowercased()
check("Map Local: the app is told not to cache the mock",
      freshHead.contains("no-store") && !freshHead.contains("max-age=31536000") && !freshHead.contains("etag") && !freshHead.contains("last-modified"), out)
if let i = engine.rules.rules.firstIndex(where: { $0.name == "Кэш" }) { engine.rules.rules[i].mapLocal.body = #"{"v":2}"# }
(out, _) = curl(["https://example.com/fresh"])
check("Map Local: an edited mock answers the next request", out.contains(#"{"v":2}"#), out)
engine.rules.rules.removeAll { $0.name == "Кэш" }

// Map Local sequence: 1st call 500, then 200, then the last one keeps answering (or it starts over)
var sequence = Rule(name: "Очередь", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://example.com/seq", includeSubpaths: false))
sequence.mapLocal.statusCode = 500
sequence.mapLocal.body = #"{"try":1}"#
var second = MapLocalAction(); second.body = #"{"try":2}"#
sequence.mapLocal.next = [second]
engine.rules.rules.insert(sequence, at: 0)
let calls = (0..<3).map { _ in curl(["https://example.com/seq"]).0 }
check("Map Local sequence: 500, then 200, then the last again",
      calls[0].contains(" 500") && calls[0].contains(#"{"try":1}"#) && calls[1].contains(#"{"try":2}"#) && calls[2].contains(#"{"try":2}"#),
      calls.map { String($0.prefix(40)) }.joined(separator: " | "))
if let i = engine.rules.rules.firstIndex(where: { $0.name == "Очередь" }) { engine.rules.rules[i].mapLocal.afterLast = .restart }
let looped = (0..<3).map { _ in curl(["https://example.com/seq"]).0 }
check("Map Local sequence: start over after the last",
      looped[0].contains(#"{"try":1}"#) && looped[1].contains(#"{"try":2}"#) && looped[2].contains(#"{"try":1}"#),
      looped.map { String($0.prefix(40)) }.joined(separator: " | "))
engine.restartSequence(sequence.id)
engine.rules.rules.removeAll { $0.name == "Очередь" }

// Breakpoints: what is changed at the pause is exactly what goes on
var pause = Rule(name: "Пауза", kind: .breakpoint, matcher: RuleMatcher(pattern: "https://httpbin.org/anything/bp"))
pause.breakOnRequest = true
pause.breakOnResponse = true
engine.rules.rules.append(pause)
engine.breakpointHandler = { event in
    switch event.phase {
    case .request(var r):
        // Longer than the original: the server must get all of it
        r.body = Data(#"{"edited":"a much longer body than the original one"}"#.utf8)
        r.headers.append(HTTPHeader("X-Edited", "yes"))
        return .proceedRequest(r)
    case .response(_, var r):
        r.body = Data((String(decoding: r.body, as: UTF8.self) + "\n<edited response>").utf8)
        return .proceedResponse(r)
    }
}
(out, code) = curl(["-X", "POST", "-H", "Content-Type: application/json", "-d", #"{"x":1}"#, "https://httpbin.org/anything/bp"])
check("Breakpoint: the edited request body reaches the server", code == 0 && out.contains("a much longer body") && out.contains("X-Edited"), out)
check("Breakpoint: the edited response reaches the app, not cached", out.contains("<edited response>") && out.lowercased().contains("no-store"), out)

// A mock added while the request waits at the breakpoint answers that request
engine.breakpointHandler = { event in
    switch event.phase {
    case .request(let r):
        var late = Rule(name: "Поздний мок", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://httpbin.org/anything/bp"))
        late.mapLocal.body = #"{"late":true}"#
        engine.rules.rules.insert(late, at: 0)
        return .proceedRequest(r)
    case .response(_, let r):
        return .proceedResponse(r)
    }
}
(out, _) = curl(["https://httpbin.org/anything/bp"])
check("Breakpoint: a mock saved during the pause answers the paused request", out.contains(#"{"late":true}"#), out)
engine.rules.rules.removeAll { $0.name == "Поздний мок" }

// An app that stops waiting during the pause is reported, not shown as delivered
engine.breakpointHandler = { event in
    try? await Task.sleep(nanoseconds: 4_000_000_000)
    switch event.phase {
    case .request(let r): return .proceedRequest(r)
    case .response(_, let r): return .proceedResponse(r)
    }
}
let impatient = Process()
impatient.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
impatient.arguments = ["-s", "--max-time", "2", "--proxy", "http://127.0.0.1:19090", "--cacert", caFile, "https://httpbin.org/anything/bp?impatient"]
impatient.standardOutput = FileHandle.nullDevice
try impatient.run()
impatient.waitUntilExit()
Thread.sleep(forTimeInterval: 8)
let gaveUp = sink.lock.withLock { sink.flows.values.first { $0.request.url.contains("impatient") } }
check("Breakpoint: an app that stopped waiting is reported", gaveUp.map { f in
    if case .failed(let m) = f.state { return m == Delivery.appStoppedWaiting }; return false } ?? false, "\(gaveUp?.state as Any)")

engine.breakpointHandler = { _ in .abort }
(out, code) = curl(["https://httpbin.org/anything/bp"])
check("Breakpoint: Abort stops the request", !out.contains("httpbin"), "\(code) \(out.prefix(200))")
engine.breakpointHandler = nil
engine.rules.rules.removeAll { $0.name == "Пауза" }

// Scripting: onRequest changes what the server gets, onResponse what the app gets
var both = Rule(name: "Скрипт запроса", kind: .script, matcher: RuleMatcher(pattern: "https://httpbin.org/anything/script"))
both.script = """
function onRequest(c, u, r) { r.headers["X-From-Script"] = "1"; r.body = { changed: true }; return r; }
function onResponse(c, u, q, r) { r.body.fromScript = "yes"; return r; }
"""
engine.rules.rules.append(both)
(out, _) = curl(["-X", "POST", "-H", "Content-Type: application/json", "-d", #"{"changed":false}"#, "https://httpbin.org/anything/script"])
check("Script onRequest: the server gets the changed body and header",
      out.contains(#"\"changed\":true"#) || out.contains(#""changed": true"#), out)
check("Script onRequest: header added", out.contains("X-From-Script"), out)
check("Script onResponse: the app gets the changed body, not cached", out.contains("fromScript") && out.lowercased().contains("no-store"), out)
engine.rules.rules.removeAll { $0.name == "Скрипт запроса" }

// Parallel uploads share one body budget: past it a request is answered with 503
ProxyLimitsForTest.setBufferLimit(1024 * 1024)
let upload = dir.appendingPathComponent("upload.bin")
try Data(repeating: 7, count: 2 * 1024 * 1024).write(to: upload)
(out, code) = curl(["--data-binary", "@\(upload.path)", "https://example.com/mock/profile"])
check("Body budget of all connections refuses with 503", out.contains("503") && out.contains("1 GB"), String(out.prefix(300)))
ProxyLimitsForTest.setBufferLimit(1024 * 1024 * 1024)
(out, code) = curl(["--data-binary", "@\(upload.path)", "https://example.com/mock/profile"])
check("Same upload passes under the normal budget", out.contains(#""name":"Snifix""#), String(out.prefix(300)))

// Mac capture off: apps on this Mac that use the proxy pass through untouched and unrecorded
engine.settings.macCapture = false
let beforeQuiet = sink.lock.withLock { sink.flows.count }
(out, code) = curl(["https://example.com/"])
Thread.sleep(forTimeInterval: 0.5)
let afterQuiet = sink.lock.withLock { sink.flows.count }
check("Mac capture off: a Mac app still gets through", code == 0 && out.contains("Example Domain"), String(out.prefix(200)))
check("Mac capture off: its traffic is not recorded", afterQuiet == beforeQuiet, "\(beforeQuiet) → \(afterQuiet)")
engine.settings.macCapture = true

// Bug report: a prefilled GitHub issue that fits GitHub's address limit and carries the crash summary
let fakeIPS = #"{"app_name":"Snifix"}"# + "\n" + #"{"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS"},"faultingThread":0,"usedImages":[{"name":"Snifix"}],"threads":[{"frames":[{"imageIndex":0,"symbol":"AppModel.drain()"}]}]}"#
let crashText = BugReport.crashSummary(fromIPS: fakeIPS) ?? ""
check("Bug report: crash summary has the exception and the frame",
      crashText.contains("EXC_BAD_ACCESS") && crashText.contains("AppModel.drain()"), crashText)
let longRussian = String(repeating: "Приложение упало после второго нажатия Send. ", count: 200)
let issue = BugReport.issueURL(description: longRussian, steps: "1. Open Edit & Send", environment: "- Snifix test",
                               crash: (Date(), String(repeating: "Snifix  frame\n", count: 40) + "end"))
let issueText = issue.absoluteString
check("Bug report: the issue address fits GitHub's limit", issueText.count <= BugReport.maxURLLength, "\(issueText.count)")
check("Bug report: title, bug label and body are filled",
      issueText.hasPrefix(BugReport.newIssue) && issueText.contains("labels=bug") && issueText.contains("title=")
      && (issue.query?.removingPercentEncoding ?? "").contains("Snifix test"), String(issueText.prefix(300)))

// Copy for Jira: card numbers and phones are masked, tokens removed
let masked = Masking.mask(#"{"card":"4916 9903 0007 3175","pan":"5321540013050170","phone":"+998 90 123 45 67","phoneNumber":"998901234567","amount":"1500000","date":"2026-12-21"}"#)
check("Masking: cards keep only the first and last 4 digits",
      masked.contains("4916 **** **** 3175") && masked.contains("5321********0170"), masked)
check("Masking: phones keep only the code and last 2 digits",
      masked.contains("+998 ** *** ** 67") && masked.contains("998*******67"), masked)
check("Masking: amounts and dates stay", masked.contains("1500000") && masked.contains("2026-12-21"), masked)
var jiraFlow = sink.lock.withLock { Array(sink.flows.values) }.first { $0.request.method != "CONNECT" }!
jiraFlow.request.headers.append(HTTPHeader("Authorization", "Bearer jira-secret"))
let jira = JiraReport.text(jiraFlow, mask: true)
check("Copy for Jira: request, status and no token",
      jira.contains("*Request:*") && jira.contains("{noformat}") && !jira.contains("jira-secret"), String(jira.prefix(300)))

// Check Responses: errors inside 200 answers are found
func probe(_ status: Int, _ body: String, type: String = "application/json") -> String? {
    var f = jiraFlow
    f.state = .completed
    f.response = ResponseData(statusCode: status, headers: [HTTPHeader("Content-Type", type)], body: Data(body.utf8))
    return ResponseCheck.problem(f)
}
check("Check Responses: error field, success false, bad JSON and 5xx are flagged",
      probe(200, #"{"error":"Card blocked"}"#) != nil && probe(200, #"{"data":{"success":false}}"#) != nil
      && probe(200, "<html>oops</html>") != nil && probe(503, "{}") != nil,
      "\(String(describing: probe(200, #"{"error":"Card blocked"}"#)))")
check("Check Responses: a normal answer is not flagged",
      probe(200, #"{"balance":100,"error":null,"errors":[]}"#) == nil && probe(200, "<html></html>", type: "text/html") == nil)

// Encryption
let sealedSession = try PasswordSeal.seal(Data("tokens".utf8), password: "qwerty")
check("Session encrypted", PasswordSeal.isSealed(sealedSession) && !String(decoding: sealedSession, as: UTF8.self).contains("tokens"))
check("Session opens with the password", (try? PasswordSeal.open(sealedSession, password: "qwerty")) == Data("tokens".utf8))
check("Wrong password fails", (try? PasswordSeal.open(sealedSession, password: "nope")) == nil)
var crafted = sealedSession
crafted.replaceSubrange(26..<30, with: [0, 0, 0, 0])
check("A crafted session file is refused, not a crash", (try? PasswordSeal.open(crafted, password: "qwerty")) == nil)
struct TestProtector: KeyProtector {
    func seal(_ plain: Data) throws -> Data { Data(plain.map { $0 ^ 0x5A }) }
    func open(_ sealed: Data) throws -> Data { Data(sealed.map { $0 ^ 0x5A }) }
}
let caDir = dir.appendingPathComponent("ca-migration")
let plainCA = try CertificateAuthority(directory: caDir, name: "Snifix Self-Test CA")
let migrated = try CertificateAuthority(directory: caDir, protector: TestProtector())
check("Plain CA key moved to the encrypted file", !FileManager.default.fileExists(atPath: caDir.appendingPathComponent("snifix-ca-key.pem").path)
      && FileManager.default.fileExists(atPath: caDir.appendingPathComponent("snifix-ca-key.sealed").path))
check("Same CA after encryption", migrated.fingerprint == plainCA.fingerprint)
struct BrokenProtector: KeyProtector {
    func seal(_ plain: Data) throws -> Data { throw KeychainError(status: -25293) }
    func open(_ sealed: Data) throws -> Data { throw KeychainError(status: -25293) }
}
check("A locked key is an error, not a new CA", (try? CertificateAuthority(directory: caDir, protector: BrokenProtector())) == nil)

// App log: encrypted, survives a crash, cleaned daily
let logDir = dir.appendingPathComponent("applog")
func logFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: logDir.path)) ?? []).sorted() }
func logAt(_ day: Int, _ certificate: CertificateAuthority = migrated) -> AppLog {
    let when = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: day, hour: 12))!
    return AppLog(directory: logDir, key: certificate.logKey, clock: { when })
}
var appLog = logAt(1)
appLog.write("Proxy started on port 9090")
let rawLog = (try? String(contentsOf: logDir.appendingPathComponent(logFiles()[0]), encoding: .utf8)) ?? ""
check("Log file is encrypted", !rawLog.isEmpty && !rawLog.contains("Proxy") && !(Data(base64Encoded: rawLog.trimmingCharacters(in: .newlines)).map { String(decoding: $0, as: UTF8.self).contains("Proxy") } ?? true))
check("Log file is private", (try? FileManager.default.attributesOfItem(atPath: logDir.appendingPathComponent(logFiles()[0]).path))?[.posixPermissions] as? Int == 0o600)
check("Another certificate's key does not open the log", logAt(1, try CertificateAuthority(directory: dir.appendingPathComponent("other-ca"))).read().first.map { $0.lines.isEmpty && $0.unreadable == 1 } ?? false)
appLog = logAt(2) // the run of day 1 never called finish(): a crash
check("After a crash the log of that day is kept and noticed", appLog.previousRunCrashed && logFiles().count == 2
      && appLog.read().first?.lines.first?.hasSuffix("Proxy started on port 9090") == true, "\(logFiles())")
appLog.write("line"); appLog.finish(); appLog.write("too late")
check("Nothing is written after a normal quit", appLog.read().last?.lines.count == 2)
appLog = logAt(3)
check("Old logs are deleted the next day", !appLog.previousRunCrashed && logFiles() == ["snifix-2026-03-03.log.enc"], "\(logFiles())")

// Servers addressed by IP: the certificate must be issued for that IP
(out, code) = curl(["-o", "/dev/null", "-w", "%{http_code}", "https://1.1.1.1/"])
check("IP with a matching certificate works", code == 0 && !out.contains(" 999 "), out)
(out, code) = curl(["https://\(resolve("www.google.com"))/"])
check("IP with someone else's certificate is refused", out.contains(" 999 ") && out.contains("failed verification"), String(out.prefix(300)))

// A connection that never sends a request is closed (slowloris)
func secondsUntilClosed() -> Double {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(19090).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var tv = timeval(tv_sec: 25, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0 else { return -1 }
    let start = Date()
    var byte: UInt8 = 0
    _ = recv(fd, &byte, 1, 0)
    return Date().timeIntervalSince(start)
}
let idle = secondsUntilClosed()
check("Silent connection is closed after 15 s", idle > 13 && idle < 20, "\(idle)s")

check("Host names are validated", ProxyLimitsForTest.isValidHost("api.example.com") && ProxyLimitsForTest.isValidHost("1.2.3.4")
      && !ProxyLimitsForTest.isValidHost("") && !ProxyLimitsForTest.isValidHost("*.evil.com") && !ProxyLimitsForTest.isValidHost("a b")
      && !ProxyLimitsForTest.isValidHost(String(repeating: "a", count: 300)))

(out, code) = curl(["https://tls-v1-0.badssl.com:1010/"])
check("Servers with only TLS 1.0 are refused", out.contains(" 999 "), String(out.prefix(200)))

// A server that cannot be reached gets Snifix's own status 999, and the list shows it as an error
(out, _) = curl(["https://no-such-host.snifix-test.invalid/"])
check("Unreachable server: the app gets 999", out.contains(" 999 ") && out.contains("Snifix:"), String(out.prefix(200)))
Thread.sleep(forTimeInterval: 0.3)
let unreachable = sink.lock.withLock { sink.flows.values.first { $0.request.host == "no-such-host.snifix-test.invalid" } }
check("Unreachable server: the flow is an error with status 999",
      unreachable?.response?.statusCode == 999 && { if case .failed = unreachable?.state { return true }; return false }(),
      "\(unreachable?.state as Any) \(unreachable?.response?.statusCode as Any)")

let harFlows = sink.lock.withLock { Array(sink.flows.values) }
// HAR leaves out CONNECT tunnels, so the check needs an ordinary request
var tokenFlow = harFlows.first { $0.request.method != "CONNECT" }!
tokenFlow.request.headers.append(HTTPHeader("Authorization", "Bearer secret-token"))
let har = String(decoding: Export.har([tokenFlow], redactSecrets: true), as: UTF8.self)
check("HAR export removes tokens", !har.contains("secret-token") && har.contains("[removed by Snifix]"))
var queryFlow = tokenFlow
queryFlow.request.setURL("https://api.example.com/login?page=2&access_token=url-secret-1&sig=url-secret-2#top")
queryFlow.request.headers = [HTTPHeader("Content-Type", "application/x-www-form-urlencoded")]
queryFlow.request.body = Data("user=alice&password=form-secret-3".utf8)
let harQuery = String(decoding: Export.har([queryFlow], redactSecrets: true), as: UTF8.self)
check("HAR export removes tokens from the URL and form bodies",
      !harQuery.contains("url-secret") && !harQuery.contains("form-secret") && harQuery.contains("page=2") && harQuery.contains("user=alice"),
      String(harQuery.prefix(600)))

var jsonFlow = tokenFlow
jsonFlow.request.headers = [HTTPHeader("Content-Type", "application/json"), HTTPHeader("X-Device-Token", "json-secret-1"),
                            HTTPHeader("Referer", "https://a.example/?access_token=json-secret-2&page=3")]
jsonFlow.request.body = Data(#"{"login":"alice","password":"json-secret-3","code":7}"#.utf8)
jsonFlow.response = ResponseData(statusCode: 200, headers: [HTTPHeader("Content-Type", "application/json")],
                                 body: Data(#"{"data":{"accessToken":"json-secret-4","items":[{"refresh_token":"json-secret-5"}],"name":"visible"}}"#.utf8))
let harJSON = String(decoding: Export.har([jsonFlow], redactSecrets: true), as: UTF8.self)
check("HAR export removes tokens from JSON and unusual headers",
      !harJSON.contains("json-secret") && harJSON.contains("alice") && harJSON.contains("visible") && harJSON.contains("page=3")
      && harJSON.contains(#"\"code\" : 7"#), String(harJSON.prefix(1500)))
let harFull = String(decoding: Export.har([jsonFlow]), as: UTF8.self)
check("HAR without redaction keeps everything", (1...5).allSatisfy { harFull.contains("json-secret-\($0)") })
check("Jira text has no tokens", !JiraReport.text(jsonFlow, mask: true).contains("json-secret-1"))
// Injection: data from an app must not become shell commands, extra headers or extra Jira markup
let shellBait = RequestData(method: "GET;touch /tmp/x", scheme: "https", host: "example.com", port: 443, path: "/a'$(id)`id`",
                       headers: [HTTPHeader("@/etc/hosts", "1"), HTTPHeader("X-A", "'; id; '")], body: Data("a'b;id".utf8))
let evilCurl = Export.curl(shellBait)
check("cURL: a strange method stays inside quotes", evilCurl.contains("-X 'GET;touch /tmp/x'") && !evilCurl.contains("@/etc/hosts"), evilCurl)
check("cURL: an ordinary method is written as before", Export.curl(RequestData(method: "POST", scheme: "https", host: "a.b", port: 443, path: "/", headers: [], body: Data())).contains("-X POST"))
var markup = jsonFlow
markup.response?.reason = "OK !http://evil.example/r.png!"
markup.request.path = "/a}} !http://evil.example/u.png!"
markup.response?.body = Data("plain {noformat} !http://evil.example/x.png! {code}".utf8)
let jiraMarkup = JiraReport.text(markup, mask: false)
check("Jira: a body cannot close its block", jiraMarkup.components(separatedBy: "{noformat}").count % 2 == 1 && !jiraMarkup.contains("x.png! {code}")
      && !jiraMarkup.contains("r.png!") && !jiraMarkup.contains("/a}}"), jiraMarkup)
let split = RequestData(method: "GET", scheme: "http", host: "httpbin.org", port: 80, path: "/anything/split HTTP/1.1\r\nX-Injected-Path: 1\r\nX-Rest: ",
                        headers: [HTTPHeader("Host", "httpbin.org"), HTTPHeader("X-Good", "yes\r\nX-Injected-Value: 1"), HTTPHeader("X-Bad\r\nX-Injected-Name", "1")], body: Data())
let splitReply = await engine.replay(split).response.map { String(decoding: $0.body, as: UTF8.self) } ?? "no response"
check("Line breaks cannot add headers to a request", splitReply.contains("X-Good") && !splitReply.contains("\"X-Injected"), splitReply)
var splitMock = Rule(name: "Split", kind: .mapLocal, matcher: RuleMatcher(pattern: "https://example.com/split"))
splitMock.mapLocal.headers = [HTTPHeader("X-Mock", "a\r\nX-Injected: 1")]
engine.rules.rules.insert(splitMock, at: 0)
(out, _) = curl(["--http1.1", "https://example.com/split"])
check("Line breaks cannot add headers to a response", out.contains("X-Mock: a") && !out.contains("\nX-Injected"), out)
engine.rules.rules.removeAll { $0.name == "Split" }
check("A host with a dot at the end matches its rules", hostMatches("api.example.com.", ["*.example.com"]) && hostMatches("example.com.", ["example.com"])
      && !hostMatches("badexample.com", ["*.example.com"]))

// A gzip "bomb": 300 MB of zeros compressed to a few hundred KB is not unpacked past the limit
let bombPath = dir.appendingPathComponent("bomb.gz").path
let gz = Process(); gz.executableURL = URL(fileURLWithPath: "/bin/sh")
gz.arguments = ["-c", "head -c 314572800 /dev/zero | gzip -9 > \"$0\"", bombPath]
try? gz.run(); gz.waitUntilExit()
let bomb = (try? Data(contentsOf: URL(fileURLWithPath: bombPath))) ?? Data()
let unpacked = BodyCodec.decoded(bomb, headers: [HTTPHeader("Content-Encoding", "gzip")])
check("Decompression bomb is not unpacked", !bomb.isEmpty && unpacked.count <= bomb.count, "\(bomb.count) → \(unpacked.count)")

// A new device (other address) that has not trusted the CA: every host fails
_ = curlNoCA("https://www.example.org/", proxy: lan)
_ = curlNoCA("https://www.wikipedia.org/", proxy: lan)
Thread.sleep(forTimeInterval: 0.3)
check("Недоверенный сертификат распознан", sink.lock.withLock { sink.flows.values.contains { f in
    if case .failed(let m) = f.state { return m.contains("does not trust") }; return false } })
engine.clearAutoBypass(client: "127.0.0.1")
check("После сброса хост снова расшифровывается", curlNoCA("https://www.wikipedia.org/") != 0)
check("Пиннинг: ошибка записана", sink.lock.withLock { sink.flows.values.contains { f in
    if case .failed(let m) = f.state { return f.request.host == "www.wikipedia.org" && (m.contains("pins") || m.contains("not trusted")) }; return false } })

engine.rules.sslBypass = ["example.com"]
(out, code) = curl(["https://example.com/mock/profile"])
check("Туннель без расшифровки", code != 0 || !out.contains("Snifix"), out)

Thread.sleep(forTimeInterval: 0.3)
let flows = sink.lock.withLock { sink.flows.values.sorted { $0.id < $1.id } }
for f in flows {
    let status = f.response.map { "\($0.statusCode)" } ?? "\(f.state)"
    print("  #\(f.id) \(f.request.method) \(f.request.url) → \(status) [\(f.client.appName ?? "?")] \(f.matchedRules)")
}
check("Клиент определён как curl", flows.contains { $0.client.appName == "curl" })
let decoded = flows.first { $0.request.host == "www.google.com" }.flatMap { f in f.response.map { BodyCodec.decoded($0.body, headers: $0.headers) } }
check("Тело распаковано", decoded.map { String(decoding: $0, as: UTF8.self).lowercased().contains("<html") } ?? false)
// An allowed device must not come back through the proxy itself and pass for this Mac (mitmproxy had CVE-2025-23217)
func shell(_ script: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}
if lan != "127.0.0.1" && NetworkInfo.isPrivate(lan) {
    ClientResolver.loopbackIsRemote.withLockedValue { $0 = true }
    var s3 = engine.settings; s3.remoteAccess = .always; engine.settings = s3
    let nested = shell("""
    (echo INTERNAL-SECRET; sleep 4) | nc -l 127.0.0.1 19555 & L=$!
    sleep 0.5
    (printf 'CONNECT \(lan):19090 HTTP/1.1\\r\\n\\r\\n'; sleep 1; printf 'CONNECT 127.0.0.1:19555 HTTP/1.1\\r\\n\\r\\n'; sleep 1; printf x; sleep 1) | nc -w 3 127.0.0.1 19090
    kill $L 2>/dev/null
    """)
    check("A device cannot reach localhost through the proxy's own address", !nested.contains("INTERNAL-SECRET"), nested)

    s3.remoteAccess = .ask; s3.approvedClients = ["127.0.0.1"]; s3.approvedAt = ["127.0.0.1": Date()]; engine.settings = s3
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
        var s4 = engine.settings; s4.approvedClients = []; s4.approvedAt = [:]; engine.settings = s4
    }
    let revoked = shell("(printf 'CONNECT example.com:80 HTTP/1.1\\r\\n\\r\\n'; sleep 4; printf 'GET / HTTP/1.1\\r\\nHost: example.com\\r\\n\\r\\n'; sleep 3) | nc -w 8 127.0.0.1 19090")
    check("Taking access away closes the device's open connections", revoked.contains("200 Connection established") && !revoked.contains("Example Domain"), revoked)
    // Nothing changes in the settings here: the approval simply runs out 2 seconds after the tunnel opens
    s3.approvedAt = ["127.0.0.1": Date().addingTimeInterval(2 - ProxySettings.approvalLifetime)]; engine.settings = s3
    let expired = shell("(printf 'CONNECT example.com:80 HTTP/1.1\\r\\n\\r\\n'; sleep 5; printf 'GET / HTTP/1.1\\r\\nHost: example.com\\r\\n\\r\\n'; sleep 3) | nc -w 8 127.0.0.1 19090")
    check("An approval that runs out closes the device's open connections", expired.contains("200 Connection established") && !expired.contains("Example Domain"), expired)
    ClientResolver.loopbackIsRemote.withLockedValue { $0 = false }
}
Thread.sleep(forTimeInterval: 1)
check("Body budget returns to zero after all requests", ProxyLimitsForTest.bufferedBytes == 0, "\(ProxyLimitsForTest.bufferedBytes) bytes held")
check("WebSocket frame buffer returns to zero", ProxyLimitsForTest.webSocketPending == 0, "\(ProxyLimitsForTest.webSocketPending) bytes")
engine.stop()
try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "Всё прошло" : "Ошибок: \(failures)")
exit(failures == 0 ? 0 : 1)
