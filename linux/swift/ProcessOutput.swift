#if os(Linux)
import Foundation
import Glibc

extension Pipe {
    // Foundation's nonthrowing readDataToEndOfFile can trap when a signal
    // interrupts a blocking read on Linux. Keep bytes already read and retry
    // only the interrupted call. The child must be able to exit on failure.
    func readProcessOutput(then finish: () -> Void = {}) throws -> Data {
        let reader = fileHandleForReading
        let fd = reader.fileDescriptor
        defer {
            try? reader.close()
            finish()
        }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Glibc.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                output.append(buffer, count: count)
            } else if count == 0 {
                return output
            } else {
                let code = errno
                if code != EINTR { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
        }
    }
}
#endif
