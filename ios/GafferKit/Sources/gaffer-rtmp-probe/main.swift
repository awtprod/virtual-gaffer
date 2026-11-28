import CoreMedia
import CoreVideo
import Darwin
import Foundation
import GafferKit

// gaffer-rtmp-probe — proves the in-app RTMP ingest without the camera.
//   gaffer-rtmp-probe --port 1935 --seconds 30 --out ./probe-out --key gaffer --save-at 2,4
// Listens, accepts publishers (reconnects included), decodes H.264 and writes:
//   conn<N>_pts<ms>.jpg      full-size decoded frames at the first frame with pts ≥ each --save-at second
//   conn<N>_pts<ms>_guide.jpg the same frame as the guide sends it (≤ 768 px, ≤ 300 KB)
//   stats.json               resolution, frames, errors, first-frame latency, peak memory, event log

struct Args {
    var port: UInt16 = 1935
    var seconds: Double = 20
    var out = "probe-out"
    var key: String? = "gaffer"
    var saveAt: [Double] = [2, 4]

    init() {
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--port": port = it.next().flatMap { UInt16($0) } ?? port
            case "--seconds": seconds = it.next().flatMap { Double($0) } ?? seconds
            case "--out": out = it.next() ?? out
            case "--key":
                let k = it.next() ?? ""
                key = k.isEmpty || k == "any" ? nil : k
            case "--save-at": saveAt = (it.next() ?? "").split(separator: ",").compactMap { Double($0) }
            default:
                FileHandle.standardError.write(Data("unknown argument \(a)\n".utf8))
                exit(2)
            }
        }
    }
}

final class Recorder: @unchecked Sendable {
    let lock = NSLock()
    let outDir: URL
    let saveAt: [Double]
    var saved: [String: Bool] = [:]
    var connection = 0
    var lastPts: Double = -1
    var outOfOrder = 0
    var files: [String] = []

    init(outDir: URL, saveAt: [Double]) {
        self.outDir = outDir
        self.saveAt = saveAt
    }

    func frame(_ image: CVPixelBuffer, _ pts: CMTime, connection conn: Int) {
        lock.lock()
        if conn != connection { connection = conn; lastPts = -1 }
        let t = pts.seconds
        if t < lastPts { outOfOrder += 1 }
        lastPts = t
        var targets: [Double] = []
        for s in saveAt where t >= s && saved["\(conn)-\(s)"] != true {
            saved["\(conn)-\(s)"] = true
            targets.append(s)
        }
        lock.unlock()
        guard !targets.isEmpty else { return }
        do {
            let cg = try GuideFrameEncoder.cgImage(from: image)
            let ms = Int((t * 1000).rounded())
            let full = outDir.appendingPathComponent("conn\(conn)_pts\(ms).jpg")
            try GuideFrameEncoder.fullJPEG(cg).write(to: full)
            let guide = outDir.appendingPathComponent("conn\(conn)_pts\(ms)_guide.jpg")
            let g = try GuideFrameEncoder.jpeg(from: cg)
            try g.write(to: guide)
            let gs = GuideFrameEncoder.pixelSize(of: g)
            print("saved \(full.lastPathComponent) (\(cg.width)×\(cg.height)) + guide \(gs.map { "\($0.width)×\($0.height)" } ?? "?") \(g.count) B")
            lock.lock(); files.append(full.lastPathComponent); files.append(guide.lastPathComponent); lock.unlock()
        } catch {
            print("could not save frame at \(t): \(error)")
        }
    }
}

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
}

let args = Args()
let outDir = URL(fileURLWithPath: args.out, isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let recorder = Recorder(outDir: outDir, saveAt: args.saveAt)
let opts = RTMPIngestServer.Options(port: args.port, streamKey: args.key)
let server = RTMPIngestServer(options: opts)
server.onFrame = { image, pts in recorder.frame(image, pts, connection: server.status.publisherConnection ?? 0) }
let start = Date()
server.start()
print("probe: listening on \(args.port) for \(args.seconds) s, key=\(args.key ?? "any"), out=\(outDir.path)")

var peakMB = residentMB()
var lastLogCount = 0
while Date().timeIntervalSince(start) < args.seconds {
    Thread.sleep(forTimeInterval: 0.25)
    peakMB = max(peakMB, residentMB())
    let s = server.status
    if s.logSequence != lastLogCount {
        for line in s.log.suffix(min(s.log.count, s.logSequence - lastLogCount)) { print("log: \(line)") }
        lastLogCount = s.logSequence
    }
}
let final = server.status
server.stop()
Thread.sleep(forTimeInterval: 0.5)

recorder.lock.lock()
let files = recorder.files
let outOfOrder = recorder.outOfOrder
recorder.lock.unlock()

let stats: [String: Any] = [
    "width": final.width ?? 0,
    "height": final.height ?? 0,
    "codec": final.codec ?? "",
    "connections": final.connections,
    "framesReceivedLastConnection": final.framesReceived,
    "framesDecodedLastConnection": final.framesDecoded,
    "decodeErrorsLastConnection": final.decodeErrors,
    "firstFrameLatencySeconds": final.firstFrameLatency ?? -1,
    "bytesReceivedLastConnection": final.bytesReceived,
    "ptsOutOfOrder": outOfOrder,
    "peakResidentMB": (peakMB * 10).rounded() / 10,
    "problem": final.problem ?? "",
    "files": files,
    "log": final.log,
]
if let json = try? JSONSerialization.data(withJSONObject: stats, options: [.prettyPrinted, .sortedKeys]) {
    try? json.write(to: outDir.appendingPathComponent("stats.json"))
    print(String(decoding: json, as: UTF8.self))
}
