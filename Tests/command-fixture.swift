import Foundation
import AppKit

// 验证环境不触发系统通知或访问用户配置。
final class NotificationService {
    var onPermissionChange: ((Bool) -> Void)?
    func refreshPermission() {}
    func requestPermission() {}
    func post(name: String, event: ConnectionEvent) {}
}

@main struct CommandFixture {
    /// 运行隔离的模型与命令服务，由测试脚本提供临时 SSH 配置。
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4 else { throw TunnelError.message("需要测试目录、套接字目录和 SSH 配置。") }
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let store = ConfigStore(fileURL: root.appendingPathComponent("hosts.json"))
        if !FileManager.default.fileExists(atPath: store.fileURL.path) {
            var profile = TunnelProfile()
            profile.name = "fixture"
            profile.connection.hostname = "fixture"
            try store.save([profile])
        }
        let manager = TunnelManager(transport: SSHTransport(configurationFile: URL(fileURLWithPath: arguments[3])))
        let model = AppModel(store: store, logStore: ConnectionLogStore(fileURL: root.appendingPathComponent("logs.json")), manager: manager)
        let server = CommandServer(directory: arguments[2]) { model.handleCommand($0) }
        try server.start()
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termination.setEventHandler {
            server.stop()
            model.shutdown { exit(0) }
        }
        termination.resume()
        print("ready")
        fflush(stdout)
        RunLoop.main.run()
    }
}
