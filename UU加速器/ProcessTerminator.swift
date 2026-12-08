import Foundation
import Darwin

enum ProcessTerminator {
    static func terminateSelfAfterReturn() {
        let pid = getpid()
        UULOG(.info, "[UU-KILL]", "self pid=%d scheduled exit", pid)
        DispatchQueue.global(qos: .utility).async {
            Thread.sleep(forTimeInterval: 0.35)
            _ = kill(pid, SIGKILL)
        }
    }

    static func terminateProcess(named name: String) -> Bool {
        let rc = name.withCString { UUKillProcessNamed($0) }
        UULOG(.info, "[UU-KILL]", "kill name=%@ rc=%d", name, rc)
        return rc == 0
    }
}
