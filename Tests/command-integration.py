#!/usr/bin/env python3
"""在隔离目录和临时 SSH 服务中验证命令、监听状态与过期清理。"""

import importlib.util
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True


def run():
    """编译隔离模型，检查命令行为和真实 SSH 转发，不访问用户配置。"""
    project = Path(__file__).resolve().parents[1]
    spec = importlib.util.spec_from_file_location("ssh_fixture", project / "Tests/run-integration.py")
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    with tempfile.TemporaryDirectory(prefix="tunnelbar-test-") as temporary, \
            tempfile.TemporaryDirectory(prefix="tunnelbar-", dir="/tmp") as command_dir:
        root = Path(temporary)
        source_names = ("Models.swift", "ConfigStore.swift", "SSHTransport.swift", "TunnelManager.swift",
                        "AppModel.swift", "CommandHandler.swift", "CommandServer.swift")
        sources = [project / "TunnelBar" / name for name in source_names]
        executable = root / "command-fixture"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-o", str(executable),
                        *map(str, sources), str(project / "Tests/command-fixture.swift")], check=True, timeout=120)
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            ssh_port = reservation.getsockname()[1]
        server_config, client_config = fixture.make_fixture(root, ssh_port)
        with fixture.EchoServer(("127.0.0.1", 0), fixture.EchoHandler) as echo:
            threading.Thread(target=echo.serve_forever, daemon=True).start()
            with (root / "sshd.log").open("w+") as log:
                sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(server_config)],
                                        stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
                app = None
                try:
                    fixture.wait_for_server(sshd, ssh_port)
                    app = subprocess.Popen([str(executable), str(root), command_dir, str(client_config)],
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    if not select.select([app.stdout], [], [], 10)[0] or app.stdout.readline().strip() != "ready":
                        raise RuntimeError("隔离命令服务启动失败")
                    cli = project / "scripts/tunnelbar"
                    fake_uid = Path(command_dir).name.removeprefix("tunnelbar-")
                    launcher = ("import os,runpy,sys; uid=sys.argv.pop(1); path=sys.argv.pop(1); "
                                "os.getuid=lambda: uid; runpy.run_path(path,run_name='__main__')")

                    def command(*arguments, success=True):
                        """通过真实命令行访问隔离套接字并校验退出状态。"""
                        result = subprocess.run([sys.executable, "-c", launcher, fake_uid, str(cli), *arguments],
                                                capture_output=True, text=True, timeout=30)
                        if (result.returncode == 0) != success:
                            raise AssertionError(f"命令退出状态不符：{arguments} {result.stdout} {result.stderr}")
                        return json.loads(result.stdout)

                    def free_port():
                        """获取一个临时本地端口用于测试。"""
                        with socket.socket() as connection:
                            connection.bind(("127.0.0.1", 0))
                            return connection.getsockname()[1]

                    def eventually(predicate, seconds=10):
                        """等待异步监听或清理完成。"""
                        end = time.monotonic() + seconds
                        while time.monotonic() < end:
                            if predicate():
                                return
                            time.sleep(0.1)
                        raise AssertionError("等待状态变化超时")

                    remote = f"127.0.0.1:{echo.server_address[1]}"
                    local = free_port()
                    added = command("add", "--host", "fixture", "--local", str(local), "--remote", remote,
                                    "--name", "CLI 测试", "--description", "临时排查\n保留测试上下文")
                    identifier = added["forward"]["id"]
                    assert added["forward"]["status"] == "listening"
                    assert added["forward"]["description"] == "临时排查\n保留测试上下文"
                    with socket.create_connection(("127.0.0.1", local), timeout=3) as client:
                        client.sendall(b"first")
                        assert client.recv(5) == b"first"
                        command("describe", identifier, "--description", "更新后的描述")
                        assert command("list")["hosts"][0]["forwards"][0]["description"] == "更新后的描述"
                        saved = json.loads((root / "hosts.json").read_text())
                        assert saved[0]["forwards"][0]["description"] == "更新后的描述"
                        client.sendall(b"notes")
                        assert client.recv(5) == b"notes"
                        command("describe", identifier, "--description", "")
                        assert "description" not in command("list")["hosts"][0]["forwards"][0]
                        second = command("add", "--host", "fixture", "--local", str(free_port()),
                                         "--remote", remote, "--ttl", "2s")
                        client.sendall(b"after")
                        assert client.recv(5) == b"after"
                        second_id = second["forward"]["id"]
                        eventually(lambda: all(r["id"] != second_id for r in command("list")["hosts"][0]["forwards"]), 10)
                        client.sendall(b"alive")
                        assert client.recv(5) == b"alive"
                    with socket.socket() as occupied:
                        occupied.bind(("127.0.0.1", 0))
                        occupied.listen()
                        failed = command("add", "--host", "fixture", "--local", str(occupied.getsockname()[1]),
                                         "--remote", remote, success=False)
                        assert failed["saved"] and failed["forward"]["status"] == "failed"
                        command("remove", failed["forward"]["id"])
                    command("extend", identifier, "--ttl", "1h")
                    listed = command("list")["hosts"][0]["forwards"]
                    assert any(r["id"] == identifier and r["source"] == "cli" and "expiresAt" in r for r in listed)
                    assert command("remove", identifier)["status"] == "stopped"
                    eventually(lambda: socket.socket().connect_ex(("127.0.0.1", local)) != 0)
                    command("remove", identifier, success=False)
                    assert not command("list")["hosts"][0]["forwards"]
                    command("add", "--host", "fixture", "--local", str(free_port()), "--remote", remote,
                            "--ttl", "2s", "--no-wait")
                    app.terminate()
                    app.wait(timeout=8)
                    time.sleep(2.2)
                    app = subprocess.Popen([str(executable), str(root), command_dir, str(client_config)],
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    if not select.select([app.stdout], [], [], 10)[0] or app.stdout.readline().strip() != "ready":
                        raise RuntimeError("重启隔离命令服务失败")
                    assert not command("list")["hosts"][0]["forwards"]
                    print("命令接口集成检查通过：描述保存与修改、现有连接、过期清理与重启、端口冲突、延期和删除。")
                finally:
                    if app:
                        app.terminate()
                        try:
                            app.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            app.kill()
                            app.wait()
                    fixture.stop_process_group(sshd)
                    echo.shutdown()


if __name__ == "__main__":
    run()
