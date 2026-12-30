import Foundation
import Glibc

// Run in a separate process. Only this test installs a signal handler.
@main
struct ProcessOutputCheck {
    static func main() throws {
        var action = sigaction()
        action.__sigaction_handler.sa_handler = { _ in }
        action.sa_flags = 0 // Deliberately omit SA_RESTART.
        precondition(sigemptyset(&action.sa_mask) == 0)
        precondition(sigaction(SIGUSR1, &action, nil) == 0)

        let pipe = Pipe()
        let reader = pthread_self()
        let first = Data("before".utf8)
        let rest = Data(repeating: 0x7f, count: 96 * 1024)
        try pipe.fileHandleForWriting.write(contentsOf: first)
        DispatchQueue.global().async {
            for _ in 0..<12 {
                usleep(5_000)
                precondition(pthread_kill(reader, SIGUSR1) == 0)
            }
            try! pipe.fileHandleForWriting.write(contentsOf: rest)
            try! pipe.fileHandleForWriting.close()
        }
        var finished = 0
        let result = try pipe.readProcessOutput { finished += 1 }
        precondition(result == first + rest && finished == 1)

        // A genuine read error must not look like EOF or trigger an endless retry.
        let empty = Pipe()
        precondition(fcntl(empty.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) == 0)
        do {
            _ = try empty.readProcessOutput { finished += 1 }
            preconditionFailure("An empty nonblocking pipe must report EAGAIN")
        } catch let error as POSIXError {
            precondition(error.code == .EAGAIN && finished == 2)
        }
        print("PASS  Interrupted reads preserve all output and other errors finish cleanly")
    }
}
