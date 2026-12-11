import Darwin
import Foundation

/// A cooperative, per-user lock shared by the non-seizing qualification and every supported
/// VibeRemote HID seizer. Keep the file in place so separate processes always lock the same inode.
public final class HIDObservationLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }
    deinit { _ = Darwin.close(fd) }

    public static func acquire() -> HIDObservationLock? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/vibe-remote/hid-observation.lock")
        return acquire(at: url)
    }

    /// Cooperative per-user lock shared by all active BLE ATVV session participants
    /// (VibeRemote app and active probe modes) so they never send overlapping GET_CAPS/MIC_OPEN commands.
    public static func acquireATVVSession() -> HIDObservationLock? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/vibe-remote/atvv-session.lock")
        return acquire(at: url)
    }

    /// The running probe lists itself. Only other VibeRemote binaries can compete
    /// with the observation, including old native probes that do not participate in the lock.
    public static func hasLegacyHIDProcess(in listing: String, excluding ownPID: Int32) -> Bool {
        listing.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), pid != ownPID else { return false }
            let name = URL(fileURLWithPath: String(fields[1])).lastPathComponent
            return ["VibeRemoteApp", "vibe-remote-probe", "VibeRemoteProbe"].contains(name)
        }
    }

    static func acquire(at url: URL) -> HIDObservationLock? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o077) == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            _ = Darwin.close(fd)
            return nil
        }
        return HIDObservationLock(fd: fd)
    }
}
