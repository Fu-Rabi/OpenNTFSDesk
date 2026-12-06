// Test-only bridge. The parent owns the image and closes stdin to end the mount.
import Darwin
import Foundation

#if BENCHMARK_TRACE
private final class RequestTrace: DAVRequestProbe {
    let id: Int
    let target: String
    let method: String
    let arrivalNS: UInt64
    private let volume: MeasuredVolume
    private var timings = [String: UInt64]()
    private var residentBytes = [String: UInt64]()
    private var status: Int?
    private var stagedBytes: UInt64 = 0
    private var stageWriteNS: UInt64 = 0
    private var attributeLookups: UInt64 = 0
    private var engine = DeskTraceCounters()
    private var queueMarkerWaitNS: UInt64?

    init(id: Int, target: String, method: String, arrivalNS: UInt64, volume: MeasuredVolume) {
        self.id = id
        self.target = target
        self.method = method
        self.arrivalNS = arrivalNS
        self.volume = volume
    }

    func mark(_ phase: String) {
        timings[phase] = DispatchTime.now().uptimeNanoseconds - arrivalNS
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), words, &count)
            }
        }
        if result == KERN_SUCCESS { residentBytes[phase] = info.resident_size }
    }

    // Called around synchronous work on the share queue. Other requests can run
    // between receive callbacks, so subtract within the call rather than at close.
    func trackEngineCall() -> () -> Void {
        let attributesBefore = volume.attributeLookups
        let before = volume.session.benchmarkCounters
        volume.session.benchmarkImportPhase = mark
        return {
            self.volume.session.benchmarkImportPhase = nil
            self.attributeLookups += self.volume.attributeLookups - attributesBefore
            let after = self.volume.session.benchmarkCounters
            self.engine.component_lookups += after.component_lookups - before.component_lookups
            self.engine.logical_read_bytes += after.logical_read_bytes - before.logical_read_bytes
            self.engine.logical_write_bytes += after.logical_write_bytes - before.logical_write_bytes
        }
    }

    func staged(bytes: Int, writeNanoseconds: UInt64) {
        stagedBytes += UInt64(bytes)
        stageWriteNS += writeNanoseconds
    }

    func response(status: Int) { self.status = status }
    func queueMarker(waitNanoseconds: UInt64) { queueMarkerWaitNS = waitNanoseconds }

    var report: [String: Any] {
        var result: [String: Any] = ["id": id, "target_class": target, "method": method,
                                     "arrival_uptime_ns": arrivalNS, "phase_offsets_ns": timings,
                                     "process_resident_bytes": residentBytes,
                                     "host_stage_bytes": stagedBytes, "host_stage_write_ns": stageWriteNS,
                                     "adapter_attribute_lookups": attributeLookups,
                                     "engine_component_lookups": engine.component_lookups,
                                     "engine_logical_read_bytes": engine.logical_read_bytes,
                                     "engine_logical_write_bytes": engine.logical_write_bytes]
        if let wait = queueMarkerWaitNS { result["queue_marker_enqueue_to_start_ns"] = wait }
        if let start = timings["stage_copy_begin"], let promote = timings["promotion_begin"] {
            result["stage_copy_ns"] = promote - start
            if let end = timings["promotion_end"] { result["promotion_ns"] = end - promote }
        }
        if let status = status { result["http_status"] = status }
        return result
    }
}
#endif

// Only synthetic traffic from this benchmark reaches this adapter. Keep data and paths out of reports.
private final class MeasuredVolume: FinderShareVolume {
    let session: NTFSSession
    var bytesServed: UInt64 = 0
    var bulkUploads = [[String: UInt64]]()

    init(_ session: NTFSSession) { self.session = session }
    var isReadOnly: Bool { session.isReadOnly }
    #if BENCHMARK_TRACE
    var attributeLookups: UInt64 = 0
    #endif
    func attributes(at path: String) throws -> FinderShareItem {
        #if BENCHMARK_TRACE
        attributeLookups += 1
        #endif
        return try session.attributes(at: path)
    }
    func contentsOfDirectory(at path: String) throws -> [FinderShareItem] { try session.contentsOfDirectory(at: path) }
    func createDirectory(at path: String) throws { try session.createDirectory(at: path) }
    func removeItem(at path: String) throws { try session.removeItem(at: path) }
    func moveItem(at path: String, to destination: String, overwrite: Bool) throws {
        try session.moveItem(at: path, to: destination, overwrite: overwrite)
    }
    func readFile(at path: String, offset: UInt64, count: Int) throws -> Data {
        let data = try session.readFile(at: path, offset: offset, count: count)
        bytesServed += UInt64(data.count)
        return data
    }
    func replaceFile(at path: String, stagedURL: URL) throws {
        guard path == "/bulk.bin" else {
            try session.replaceFile(at: path, stagedURL: stagedURL)
            return
        }
        let size = try stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let start = DispatchTime.now().uptimeNanoseconds
        try session.replaceFile(at: path, stagedURL: stagedURL)
        if let size = size {
            bulkUploads.append(["bytes": UInt64(size), "import_ns": DispatchTime.now().uptimeNanoseconds - start])
        }
    }
}

@main struct BenchmarkMount {
    static func emit(_ record: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: record)
        FileHandle.standardOutput.write(data + Data([10]))
    }

    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else { throw DeskError("Expected a test image.") }
            let image = URL(fileURLWithPath: CommandLine.arguments[1])
            let session = try NTFSSession(image: image, readOnly: false)
            // FinderShare delivers diagnostics on its serial queue. disconnect() drains it.
            var requests = [String: Int]()
            let reportedMethods: Set<String> = ["OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "MKCOL",
                                                "DELETE", "MOVE", "LOCK", "UNLOCK"]
            let directory = image.deletingLastPathComponent().appendingPathComponent("tmp")
            let volume = MeasuredVolume(session)
            let share = FinderMount(volume, name: "DeskBenchmark", temporaryDirectory: directory) { method, status in
                let label = reportedMethods.contains(method) ? method : "OTHER"
                requests["\(label) \(status)", default: 0] += 1
            }
            #if BENCHMARK_TRACE
            let targets = ["/bulk.bin": "bulk", "/Small/sample-0000": "first_small", "/Small": "directory"]
            let methods = ["PUT", "PROPFIND", "LOCK", "UNLOCK", "GET", "HEAD", "MKCOL", "MOVE", "DELETE"]
            var traces = [RequestTrace]()
            var omitted = 0
            var sampledGets = [String: Int]()
            share.traceRequests { method, path, arrival in
                guard let target = targets[path], methods.contains(method) else { return nil }
                guard traces.count < 256 else { omitted += 1; return nil }
                if method == "GET" {
                    guard sampledGets[target, default: 0] < 2 else { omitted += 1; return nil }
                    sampledGets[target, default: 0] += 1
                }
                let trace = RequestTrace(id: traces.count + 1, target: target, method: method,
                                         arrivalNS: arrival, volume: volume)
                traces.append(trace)
                return trace
            }
            #endif
            let mount = try await share.connect()
            try emit(["mount": mount.path])
            _ = readLine()
            try await share.disconnect()
            #if BENCHMARK_TRACE
            let engine = session.benchmarkCounters
            #endif
            try session.close()
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            var report: [String: Any] = ["http_counts": requests, "served_bytes": volume.bytesServed, "bulk_uploads": volume.bulkUploads,
                      "max_rss_bytes": usage.ru_maxrss,
                      "user_cpu_s": seconds(usage.ru_utime), "system_cpu_s": seconds(usage.ru_stime)]
            #if BENCHMARK_TRACE
            report["request_traces"] = traces.map { $0.report }
            report["request_traces_omitted"] = omitted
            report["adapter_attribute_lookups"] = volume.attributeLookups
            report["engine_component_lookups"] = engine.component_lookups
            report["engine_logical_read_bytes"] = engine.logical_read_bytes
            report["engine_logical_write_bytes"] = engine.logical_write_bytes
            report["queue_marker_definition"] = "Elapsed time from enqueuing a marker just after header parsing to its execution on the share serial queue, including the remainder of the active callback and earlier queued work. Socket wait precedes this measurement."
            report["request_trace_get_limit_per_target"] = 2
            report["peak_active_host_stage_bytes"] = share.peakActiveStagedBytes
            #endif
            try emit(report)
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func seconds(_ value: timeval) -> Double {
        Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
    }
}
