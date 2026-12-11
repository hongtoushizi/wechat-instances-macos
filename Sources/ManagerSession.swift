import Foundation
import AppKit
import Darwin

final class ManagerSession {
    private var descriptor: Int32 = -1
    func acquire(in directory: URL) throws -> Bool {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        descriptor = open(directory.appendingPathComponent("ui-session.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw ManagerError("无法取得管理器会话锁。") }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        close(descriptor); descriptor = -1; return false
    }
    func release() { if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor); descriptor = -1 } }
    deinit { release() }
}
