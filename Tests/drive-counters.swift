import Foundation
import IOKit

// All partitions and processes using the physical driver contribute to these
// cumulative counters. Subtract two snapshots from the same disk attachment.
// Both byte counters are required. Operations and errors depend on the driver.

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let arguments = CommandLine.arguments
let usage = "Usage: drive-counters diskN[sN...] [--watch-seconds N] (BSD identifier, N from 1 to 3600)"
if arguments.count == 2 && arguments[1] == "--help" {
    print(usage)
    print("One-shot outputs cumulative counters. Watch adds elapsed_ms from a monotonic clock,")
    print("samples immediately and every second, and stops if the attachment changes or a counter resets.")
    print("Missed sampling deadlines are skipped. Operation and error counters depend on the storage driver.")
    exit(0)
}
guard arguments.count == 2 || arguments.count == 4,
      CommandLine.arguments[1].range(
        of: #"\Adisk[0-9]+(?:s[0-9]+)*\z"#,
        options: .regularExpression
      ) != nil else {
    fail(usage, code: 2)
}
var watchSeconds: Int?
if arguments.count == 4 {
    guard arguments[2] == "--watch-seconds",
          arguments[3].range(of: #"\A[0-9]+\z"#, options: .regularExpression) != nil,
          let seconds = Int(arguments[3]), (1...3600).contains(seconds) else {
        fail(usage, code: 2)
    }
    watchSeconds = seconds
}

// Accept only nonnegative integral counters that fit in UInt64.
func counter(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          "cCsSiIlLqQ".contains(String(cString: number.objCType)) else {
        return nil
    }
    return UInt64(number.stringValue)
}

let keys = [
    "bytes_read": "Bytes (Read)",
    "bytes_written": "Bytes (Write)",
    "operations_read": "Operations (Read)",
    "operations_write": "Operations (Write)",
    "errors_read": "Errors (Read)",
    "errors_write": "Errors (Write)"
]

// Keep both original entries retained for the duration of a watch. Their registry
// identities are checked against a fresh BSD-name lookup on every observation.
final class Selection {
    let attachment: io_registry_entry_t
    let driver: io_registry_entry_t
    let attachmentID: UInt64
    let driverID: UInt64
    let counters: [String: UInt64]

    init(attachment: io_registry_entry_t, driver: io_registry_entry_t,
         attachmentID: UInt64, driverID: UInt64, counters: [String: UInt64]) {
        self.attachment = attachment
        self.driver = driver
        self.attachmentID = attachmentID
        self.driverID = driverID
        self.counters = counters
    }

    deinit {
        IOObjectRelease(driver)
        IOObjectRelease(attachment)
    }
}

func select() -> Selection {
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, arguments[1]) else {
        fail("Physical driver counters unavailable.", code: 1)
    }
    let attachment = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard attachment != 0 else {
        fail("Physical driver counters unavailable.", code: 1)
    }
    var attachmentID: UInt64 = 0
    guard IORegistryEntryGetRegistryEntryID(attachment, &attachmentID) == KERN_SUCCESS,
          IOObjectRetain(attachment) == KERN_SUCCESS else {
        IOObjectRelease(attachment)
        fail("Physical driver counters unavailable.", code: 1)
    }
    var entry = attachment
    while entry != 0 {
        if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0,
           let statistics = IORegistryEntryCreateCFProperty(
            entry, "Statistics" as CFString, kCFAllocatorDefault, 0
           )?.takeRetainedValue() as? [String: Any] {
            var snapshot = [String: UInt64]()
            for (field, property) in keys {
                if let value = counter(statistics[property]) {
                    snapshot[field] = value
                }
            }
            if snapshot["bytes_read"] != nil && snapshot["bytes_written"] != nil {
                var driverID: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(entry, &driverID) == KERN_SUCCESS else {
                    IOObjectRelease(entry)
                    IOObjectRelease(attachment)
                    fail("Physical driver counters unavailable.", code: 1)
                }
                return Selection(
                    attachment: attachment, driver: entry,
                    attachmentID: attachmentID, driverID: driverID, counters: snapshot
                )
            }
        }
        var parent: io_registry_entry_t = 0
        let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
        IOObjectRelease(entry)
        entry = status == KERN_SUCCESS ? parent : 0
    }
    IOObjectRelease(attachment)
    fail("Physical driver counters unavailable.", code: 1)
}

func emit(_ counters: [String: UInt64], elapsedMilliseconds: UInt64? = nil) {
    var snapshot = counters
    if let elapsedMilliseconds { snapshot["elapsed_ms"] = elapsedMilliseconds }
    do {
        var data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
        data.append(0x0a)
        // Write directly to the descriptor, bypassing buffered stdio so every
        // observation is visible immediately, including when stdout is piped.
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        fail("Could not write physical driver counters.", code: 1)
    }
}

let started = DispatchTime.now().uptimeNanoseconds
let original = select()
if let watchSeconds {
    // Normally N seconds produces N+1 observations, including the initial one.
    // Resolve again after each read to reject attachment changes during sampling.
    func checked(_ sample: Selection) {
        let confirmation = select()
        guard sample.attachmentID == original.attachmentID,
              sample.driverID == original.driverID,
              confirmation.attachmentID == original.attachmentID,
              confirmation.driverID == original.driverID else {
            fail("Disk attachment changed during watch.", code: 1)
        }
    }
    checked(original)
    emit(original.counters, elapsedMilliseconds: (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    var previous = original.counters
    for second in 1...watchSeconds {
        let deadline = started + UInt64(second) * 1_000_000_000
        let current = DispatchTime.now().uptimeNanoseconds
        // Never burst through missed ticks if an IOKit lookup stalls. Retain one
        // final observation even when the last deadline has already passed.
        if current >= deadline && second < watchSeconds { continue }
        if current < deadline {
            Thread.sleep(forTimeInterval: Double(deadline - current) / 1_000_000_000)
        }
        let sample = select()
        checked(sample)
        guard sample.counters.count == previous.count,
              previous.allSatisfy({ key, value in
                  sample.counters[key].map { $0 >= value } ?? false
              }) else {
            fail("Physical driver counters changed during watch.", code: 1)
        }
        emit(sample.counters, elapsedMilliseconds: (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        previous = sample.counters
    }
} else {
    emit(original.counters)
}
