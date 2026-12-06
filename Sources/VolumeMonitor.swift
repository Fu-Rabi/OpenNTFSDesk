import Foundation
import DiskArbitration

/// Disk Arbitration notifications only schedule a refresh; disk inspection belongs off-main.
final class VolumeMonitor {
    private let session: DASession
    private let onChange: () -> Void
    private var pending: DispatchWorkItem?

    init?(onChange: @escaping () -> Void) {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, context in
            guard let context = context else { return }
            Unmanaged<VolumeMonitor>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, context in
            guard let context = context else { return }
            Unmanaged<VolumeMonitor>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        let watched = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey,
                       kDADiskDescriptionVolumeKindKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, watched, { _, _, context in
            guard let context = context else { return }
            Unmanaged<VolumeMonitor>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DASessionSetDispatchQueue(session, .main)
    }

    private func changed() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pending = nil
            self.onChange()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    deinit {
        pending?.cancel()
        DASessionSetDispatchQueue(session, nil)
    }
}
