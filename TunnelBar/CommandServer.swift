import Foundation
import Darwin

final class CommandServer {
    private let handler: ([String: Any]) -> [String: Any]
    private var listener: Int32 = -1
    private var lockFD: Int32 = -1
    private let directory: String
    private var socketPath: String { directory + "/control.sock" }

    /// 命令处理器负责在主线程操作应用模型。
    init(directory: String = "/tmp/tunnelbar-\(getuid())", handler: @escaping ([String: Any]) -> [String: Any]) {
        self.directory = directory
        self.handler = handler
    }

    /// 使用仅当前用户可访问的本地套接字，并加锁防止多个实例争抢。
    func start() throws {
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw failure("无法创建命令目录") }
        var info = stat()
        guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else {
            throw TunnelError.message("命令目录的所有者或权限不安全。")
        }
        lockFD = open(directory + "/lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw failure("无法打开命令锁") }
        guard fstat(lockFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            close(lockFD); lockFD = -1
            throw TunnelError.message("命令接口已被占用或锁文件不安全。")
        }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { stop(); throw failure("无法创建命令套接字") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { stop(); throw TunnelError.message("命令套接字路径过长。") }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            for (index, byte) in path.enumerated() { bytes[index] = UInt8(bitPattern: byte) }
        }
        unlink(socketPath)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(socketPath, 0o600) == 0, listen(listener, 16) == 0 else {
            let error = failure("无法监听命令套接字"); stop(); throw error
        }
        let fd = listener
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while let self = self {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR { continue }; break }
                DispatchQueue.global(qos: .utility).async { self.serve(client) }
            }
        }
    }

    /// 每个连接只处理一条有长度限制的 JSON 请求，且核对调用者用户身份。
    private func serve(_ client: Int32) {
        defer { close(client) }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= 65_536 && !data.contains(10) {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= 65_536, let newline = data.firstIndex(of: 10),
              let object = try? JSONSerialization.jsonObject(with: data.prefix(upTo: newline)) as? [String: Any] else { return }
        let response = DispatchQueue.main.sync { handler(object) }
        guard var output = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) else { return }
        output.append(10)
        output.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = send(client, base.advanced(by: sent), bytes.count - sent, 0)
                if count <= 0 { break }
                sent += count
            }
        }
    }

    /// 退出时只移除持锁实例自己的套接字，释放已有监听。
    func stop() {
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
        if lockFD >= 0 { unlink(socketPath); flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    /// 将系统错误转为可展示的中文说明。
    private func failure(_ prefix: String) -> TunnelError { .message("\(prefix)：\(String(cString: strerror(errno)))") }
}
