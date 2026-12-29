import Foundation
@testable import BozhouCore

final class CoreTests {
    var root: URL!
    func setUpWithError() throws {
        let base = ProcessInfo.processInfo.environment["BOZHOU_TEST_ROOT"] ?? FileManager.default.currentDirectoryPath + "/.runtime/tests"
        root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func testPersistenceAndHistoryRetention() throws {
        let path = root.appendingPathComponent("test.sqlite")
        let store = try Store(url: path)
        var host = Host(name: "中文主机 ' \"", address: "::1")
        host.environment = ["A": "hello\n'中文"]
        try store.save(host)
        XCTAssertEqual(try Store(url: path).list(Host.self), [host])
        host.port = 2222; try store.save(host)
        XCTAssertEqual(try store.list(Host.self).count, 1)
        for index in 0..<5 {
            try store.save(Interaction(hostName: "test", sessionID: UUID(), shell: "#!/bin/bash", command: "\(index)"))
        }
        let pin = Pin(try XCTUnwrap(store.list(Interaction.self).first))
        try store.save(pin)
        try store.trimHistory(limit: 2)
        XCTAssertEqual(try store.list(Interaction.self).count, 2)
        try store.clearHistory()
        XCTAssertEqual(try store.list(Pin.self), [pin])
        try store.delete(Host.self, id: host.id)
        XCTAssertTrue(try store.list(Host.self).isEmpty)
    }
    func testChainPreservesHopSettingsAndIsolation() throws {
        let paths = try AppPaths(root: root)
        let builder = ConnectionBuilder(paths: paths, askPass: "/not-used")
        let first = Host(name: "跳板一", address: "jump.example", port: 2222, username: "jump", authentication: .password)
        var second = Host(name: "跳板二", address: "second.example", port: 2200, username: "ops")
        second.jumpHosts = [first.id]
        var final = Host(name: "目标", address: "host.example", username: "server")
        final.jumpHosts = [second.id]
        XCTAssertEqual(try builder.chain(for: final, hosts: [first, second]).map(\.id), [first.id, second.id])
        let launch = try builder.build(host: final, hosts: [first, second], identities: [])
        defer { launch.cleanup() }
        let text = try String(contentsOf: launch.directory.appendingPathComponent("config"))
        XCTAssertTrue(text.contains("'[%h]:%p' bz-0"))
        XCTAssertTrue(text.contains("'[%h]:%p' bz-1"))
        XCTAssertTrue(text.contains("ProxyCommand '/usr/bin/env'"))
        XCTAssertTrue(!text.contains("ProxyCommand exec "))
        XCTAssertTrue(text.contains("User jump\n    Port 2222"))
        XCTAssertTrue(text.contains("GlobalKnownHostsFile /dev/null"))
        XCTAssertTrue(text.contains("StrictHostKeyChecking ask"))
        XCTAssertEqual(launch.environment["SSH_ASKPASS_REQUIRE"], "force")
    }
    func testTerminalSSHCommand() throws {
        let builder = ConnectionBuilder(paths: try AppPaths(root: root), askPass: "")
        var host = Host(name: "Display name", address: "server.example", username: "ops")
        host.password = "not-for-the-clipboard"
        host.environment = ["TOKEN": "private-environment-value"]
        func export(_ hops: [BozhouCore.Host] = []) throws -> String {
            try builder.terminalCommand(for: host, hosts: hops, identities: [])
        }
        XCTAssertEqual(try export(), "ssh ops@server.example")
        host.port = 2222
        XCTAssertEqual(try export(), "ssh -p 2222 ops@server.example")
        host.authentication = .password
        XCTAssertEqual(try export(), "ssh -p 2222 -o PreferredAuthentications=keyboard-interactive,password ops@server.example")
        host.authentication = .kerberos
        XCTAssertTrue(try export().contains("GSSAPIDelegateCredentials=no"))
        host.authentication = .agent
        let hop = Host(name: "Gateway", address: "2001:db8::1", port: 2201, username: "jump")
        host.jumpHosts = [hop.id]
        XCTAssertTrue(try export([hop]).contains("-J 'jump@[2001:db8::1]:2201'"))
        XCTAssertThrowsError(try export())
        host.jumpHosts = []
        var proxy = ProxyConfiguration(); proxy.host = "::1"
        host.proxy = proxy
        for (kind, flag) in [(ProxyKind.socks5, "5"), (.http, "connect")] {
            host.proxy?.kind = kind
            XCTAssertTrue(try export().contains("/usr/bin/nc -X \(flag) -x"))
        }
        host.proxy = nil
        host.forwards = [LocalForward(localPort: 1234), LocalForward(localPort: 4321, enabled: false)]
        XCTAssertTrue(try export().contains("-L 127.0.0.1:1234:127.0.0.1:80"))
        XCTAssertTrue(try !export().contains("4321"))
        host.authentication = .identity
        XCTAssertThrowsError(try export())
        host.authentication = .agent; host.username += "\n"
        XCTAssertThrowsError(try export())
    }

    func testRejectsCyclesAndInjection() throws {
        let builder = ConnectionBuilder(paths: try AppPaths(root: root), askPass: "")
        var host = Host(name: "bad", address: "host\nProxyCommand touch /tmp/oops")
        XCTAssertThrowsError(try builder.validate(host, hosts: [], identities: []))
        host.address = "localhost"; host.jumpHosts = [host.id]
        XCTAssertThrowsError(try builder.chain(for: host, hosts: [host]))
        host.jumpHosts = []; host.environment = ["A;bad": "1"]
        XCTAssertThrowsError(try builder.validate(host, hosts: [], identities: []))
        host.address = "::1"; host.environment = [:]
        var proxy = ProxyConfiguration(); proxy.host = "::1"
        host.proxy = proxy
        let launch = try builder.build(host: host, hosts: [], identities: [])
        defer { launch.cleanup() }
        let config = try String(contentsOf: launch.directory.appendingPathComponent("config"))
        XCTAssertTrue(config.contains("-x [::1]:1080"))
        XCTAssertEqual(shellQuote("x'y"), "'x'\\''y'")
    }
    func testPasswordMigrationAndCacheIsolation() throws {
        let paths = try AppPaths(root: root)
        let store = try Store(url: paths.database)
        var host = Host(name: "目标", address: "localhost", authentication: .password)
        XCTAssertEqual(host.username, "root")
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as! [String: Any]
        old.removeValue(forKey: "password"); old.removeValue(forKey: "username")
        let migrated = try JSONDecoder().decode(Host.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(migrated.password, ""); XCTAssertEqual(migrated.username, "root")
        host.password = "target-password"
        var jump = Host(name: "跳板", address: "localhost", authentication: .password)
        jump.password = "jump-password"
        try store.save(host); try store.save(jump)
        var env = ["BOZHOU_AUTH_DATABASE": paths.database.path, "BOZHOU_AUTH_SESSION": root.path,
                   "BOZHOU_AUTH_HOST": host.id.uuidString]
        let cache = try XCTUnwrap(PasswordCache(environment: env, prompt: "root@localhost's password: "))
        XCTAssertEqual(cache.takeSavedPassword(), host.password)
        XCTAssertNil(cache.takeSavedPassword())
        for prompt in ["Enter passphrase for key:", "Verification code:", "New password:", "One-time password:"] {
            XCTAssertNil(try PasswordCache(environment: env, prompt: prompt))
        }
        host.notes = "concurrent change"; try store.save(host)
        try cache.save("corrected-password")
        let saved = try XCTUnwrap(store.list(Host.self).first { $0.id == host.id })
        XCTAssertEqual(saved.notes, host.notes); XCTAssertEqual(saved.password, "corrected-password")
        env["BOZHOU_AUTH_HOST"] = jump.id.uuidString
        XCTAssertEqual(try PasswordCache(environment: env, prompt: "Password:")?.takeSavedPassword(), jump.password)
    }
    func testKerberosConfig() throws {
        let host = Host(name: "devbox", address: "localhost", username: "remote-user", authentication: .kerberos)
        let launch = try ConnectionBuilder(paths: AppPaths(root: root), askPass: "").build(host: host, hosts: [], identities: [])
        defer { launch.cleanup() }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", launch.directory.appendingPathComponent("config").path, "bz-0"]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        for line in ["gssapiauthentication yes", "gssapidelegatecredentials no", "preferredauthentications gssapi-with-mic",
                     "passwordauthentication no", "kbdinteractiveauthentication no", "user remote-user"] {
            XCTAssertTrue(output.contains(line))
        }
    }
    func testRecorderEveryByteBoundaryAndOutputCap() throws {
        let recorder = InteractionRecorder(token: "abc", hostID: nil, hostName: "测试", sessionID: UUID(), maximumOutput: 8)
        var captured: [Interaction] = []
        var ready = ""
        recorder.onInteraction = { captured.append($0) }
        recorder.onReady = { ready = $0 }
        let text = "密码提示\u{1b}]777;bozhou;abc;ready;bash\u{7}\u{1b}]777;bozhou;abc;command;bash;echo 中文%3B%25%0A\u{7}0123456789\u{1b}]777;bozhou;abc;end;7\u{7}$ "
        var visible: [UInt8] = []
        for byte in text.utf8 { visible += recorder.feed([byte]) }
        XCTAssertEqual(ready, "bash")
        XCTAssertEqual(String(decoding: visible, as: UTF8.self), "密码提示0123456789$ ")
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured[0].command, "echo 中文;%\n")
        XCTAssertEqual(captured[0].output, "01234567")
        XCTAssertEqual(captured[0].exitCode, 7)
        XCTAssertTrue(captured[0].truncated)
    }
    func testRecorderPreservesOSCHyperlinkText() {
        for terminator in ["\u{7}", "\u{1b}\\"] {
            let content = "前\u{1b}]0;title\(terminator)文 " +
                "\u{1b}]8;;https://example.test/路径\(terminator)\u{1b}[32m链接 🛶\u{1b}[0m" +
                "\u{1b}]8;;\(terminator) 后\r\n" +
                "\u{1b}]8;;https://example.test\(terminator)second\u{1b}]8;;\(terminator)"
            let expected = "前文 链接 🛶 后\nsecond"
            XCTAssertEqual(InteractionRecorder.clean(content), expected)
            let recorder = InteractionRecorder(token: "links", hostID: nil, hostName: "fixture", sessionID: UUID())
            var records: [Interaction] = []
            recorder.onInteraction = { records.append($0) }
            let stream = "\u{1b}]777;bozhou;links;command;bash;printf links\u{7}" +
                content + "\u{1b}]777;bozhou;links;end;0\u{7}"
            for byte in stream.utf8 { _ = recorder.feed([byte]) }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.output, expected)
        }
        XCTAssertEqual(InteractionRecorder.clean("\u{1b}]0;one\u{1b}\\A\u{1b}]0;two\u{7}B"), "AB")
    }
    func testRecorderIgnoresForeignTokenAndFlushesOnDisconnect() {
        let recorder = InteractionRecorder(token: "ours", hostID: nil, hostName: "test", sessionID: UUID())
        var records: [Interaction] = []
        recorder.onInteraction = { records.append($0) }
        _ = recorder.feed(Array("\u{1b}]777;bozhou;other;command;bash;x\u{7}".utf8))
        XCTAssertTrue(records.isEmpty)
        _ = recorder.feed(Array("\u{1b}]777;bozhou;ours;command;bash;x\u{7}中文".utf8))
        recorder.finish()
        XCTAssertEqual(records.first?.output, "中文")
        XCTAssertNil(records.first?.exitCode)
        _ = recorder.feed(Array("\u{1b}]777;bozhou;ours;command;/bin/bash;exit 7\u{7}".utf8))
        recorder.finish(exitCode: 7)
        XCTAssertEqual(records.last?.exitCode, 7)
        let partial = "\u{1b}]777;bozhou;ours;"
        _ = recorder.feed(Array("tail".utf8))
        _ = recorder.feed(Array(partial.utf8))
        recorder.finish()
        XCTAssertTrue(String(decoding: recorder.recentOutput, as: UTF8.self).hasSuffix("tail" + partial))
        let finished = recorder.recentOutput
        recorder.finish()
        XCTAssertEqual(recorder.recentOutput, finished)
    }

    func testRecorderTailAcrossWrapsAndChunks() throws {
        for limit in [0, 1, 8, 257, 256 * 1024] {
            let recorder = InteractionRecorder(token: "tail", hostID: nil, hostName: "fixture",
                                               sessionID: UUID(), maximumOutput: limit)
            var expected: [UInt8] = []
            var sequence = 0
            // Cross the limit, wrap repeatedly, then replace the whole tail.
            for count in [limit + 3, 1, 7, 19, 3, limit / 2, limit - 1, limit, 2, 0].map({ max(0, $0) }) {
                let bytes = (0..<count).map { UInt8(32 + (sequence + $0) % 90) }
                sequence += count
                let padded = [UInt8(0)] + bytes + [UInt8(0)]
                let previous = recorder.recentOutput
                let visible = recorder.feed(padded[1..<(count + 1)])
                XCTAssertEqual(visible, bytes)
                XCTAssertEqual(previous, expected)
                expected = Array((expected + bytes).suffix(limit))
                XCTAssertEqual(recorder.recentOutput, expected)
            }
            let partial = Array("\u{1b}]777;bozhou;tail;".utf8)
            XCTAssertTrue(recorder.feed(partial).isEmpty)
            recorder.finish()
            expected = Array((expected + partial).suffix(limit))
            XCTAssertEqual(recorder.recentOutput, expected)
            recorder.finish()
            XCTAssertEqual(recorder.recentOutput, expected)
        }
    }
    func testTerminalDiagnosticPersistence() throws {
        let secret = "fake-private-password"
        let oversized = secret + String(repeating: "中文", count: 30_000) + secret
        var interaction = Interaction(hostName: secret, sessionID: UUID(), shell: "/bin/zsh",
                                      command: oversized, output: oversized, hostname: secret)
        interaction.date = Date(timeIntervalSince1970: 123)
        let context = TerminalDiagnostic(
            sessionID: UUID(), connectionID: "../\(secret)", hostID: nil, hostName: secret, shell: "/bin/zsh",
            reason: "shell_nonzero_exit", waitStatus: 134 << 8, shellExitCode: 134, connectedSeconds: 2,
            columns: 80, rows: 24, terminalTail: oversized, sshTail: oversized,
            interactions: Array(repeating: interaction, count: 8), secrets: [secret, ""])
        XCTAssertEqual(context.interactions.count, 5)
        XCTAssertTrue(context.terminalTail.utf8.count <= 65536 && context.sshTail.utf8.count <= 16384)
        XCTAssertTrue(context.interactions.allSatisfy { $0.command.utf8.count <= 4096 && $0.output.utf8.count <= 8192 && $0.truncated })
        XCTAssertEqual(context.processExitCode, 134)
        XCTAssertNil(context.processSignal)
        for (status, code) in [(Int32(0), 0), (7 << 8, 7), (255 << 8, 255), (6, 134), (6 | 0x80, 134)] {
            XCTAssertEqual(TerminalDiagnostic.exitCode(status), code)
        }
        XCTAssertNil(TerminalDiagnostic.exitCode(nil))
        let directory = root.appendingPathComponent("reports")
        let first = try context.save(in: directory)
        let bytes = try Data(contentsOf: first)
        XCTAssertTrue(!String(decoding: bytes, as: UTF8.self).contains(secret))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(TerminalDiagnostic.self, from: bytes)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.sessionID, context.sessionID)
        XCTAssertEqual(decoded.terminalTail, context.terminalTail)
        XCTAssertEqual(decoded.interactions, context.interactions)
        XCTAssertTrue(first.lastPathComponent.hasSuffix(".terminal-context.json"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        // Preserve unrelated logs and always retain the just-written report, even if
        // another report has a future mtime (e.g. after a system clock correction).
        let raw = directory.appendingPathComponent("original.ssh.log")
        try Data("original-log".utf8).write(to: raw)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: first.path)
        var newest = first
        for _ in 0..<23 { newest = try context.save(in: directory) }
        let reports = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(reports.filter { $0.lastPathComponent.hasSuffix(".terminal-context.json") }.count, 20)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
        XCTAssertEqual(TerminalDiagnostic.tail(of: raw, maximumBytes: 3), "log")
        XCTAssertEqual(TerminalDiagnostic.tail(of: raw, maximumBytes: 0), "")
        XCTAssertEqual(TerminalDiagnostic.tail(of: root.appendingPathComponent("absent")), "")
    }
    func testPacketHandlesUnicodeAndRejectsTruncation() throws {
        var packet = Packet()
        packet.uint(0x1234abcd); packet.long(0x12345678abcdef01); packet.string("中文 ' \n 文件")
        XCTAssertEqual(try packet.readUInt(), 0x1234abcd)
        XCTAssertEqual(try packet.readLong(), 0x12345678abcdef01)
        XCTAssertEqual(try packet.readString(), "中文 ' \n 文件")
        XCTAssertThrowsError(try packet.readByte())
        var short = Packet(data: Data([0, 0, 0, 9, 1]))
        XCTAssertThrowsError(try short.readBytes())
    }
    func testRealBashAndZshShellHooks() throws {
        for shell in ["bash", "zsh"] {
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let rcDirectory = root.appendingPathComponent(shell)
            try FileManager.default.createDirectory(at: rcDirectory, withIntermediateDirectories: true)
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/\(shell)")
            var environment = ProcessInfo.processInfo.environment
            environment["HISTFILE"] = "/dev/null"
            environment["__bp_delay_install"] = "1" // Permit non-TTY input for this bounded shell test.
            if shell == "bash" {
                let rc = rcDirectory.appendingPathComponent("bashrc")
                let script = ShellIntegration.bash(token: token)
                    .replacingOccurrences(of: "[[ -r ~/.bashrc ]] && source ~/.bashrc", with: "HISTFILE=/dev/null\nPROMPT_COMMAND='printf original-prompt-hook'")
                try (script + "\n__bp_install\n").write(to: rc, atomically: true, encoding: .utf8)
                process.arguments = ["--noprofile", "--rcfile", rc.path, "-i"]
            } else {
                try ShellIntegration.zsh(token: token).write(to: rcDirectory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
                environment["ZDOTDIR"] = rcDirectory.path
                environment["BOZHOU_OLD_ZDOTDIR"] = root.path
                process.arguments = ["-d", "-i"]
            }
            process.environment = environment; process.currentDirectoryURL = root
            process.standardInput = input; process.standardOutput = output; process.standardError = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data("printf '中文 shell-ok\\n'\nfalse\nexit\n".utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            if shell == "bash" { XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("original-prompt-hook")) }
            let recorder = InteractionRecorder(token: token, hostID: nil, hostName: "test", sessionID: UUID())
            var records: [Interaction] = []
            recorder.onInteraction = { records.append($0) }
            _ = recorder.feed(Array(data)); recorder.finish()
            XCTAssertTrue(records.contains { $0.command.contains("printf") && $0.output.contains("中文 shell-ok") && $0.exitCode == 0 })
            XCTAssertTrue(records.contains { $0.command == "false" && $0.exitCode == 1 })
        }
    }

    func testSettingsMigrationAndReconnectPolicy() throws {
        let old = Data(#"{"fontSize":18,"appearance":"dark","saveHistory":false,"notifications":false,"historyLimit":500}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: old)
        XCTAssertEqual(settings.fontName, "Menlo-Regular")
        XCTAssertEqual(settings.fontSize, 18)
        XCTAssertEqual(settings.appearance, "dark")
        XCTAssertNil(settings.terminalBackgroundHex)
        XCTAssertTrue(settings.expandedHostGroups.isEmpty)
        var customized = settings
        customized.terminalBackgroundHex = "#E7EBEF"
        customized.expandedHostGroups = ["生产", "生产/华北", "开发"]
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(customized)), customized)
        let database = root.appendingPathComponent("settings.sqlite")
        try Store(url: database).saveSettings(customized)
        XCTAssertEqual(try Store(url: database).loadSettings(), customized)
        XCTAssertTrue(try Store(url: root.appendingPathComponent("other.sqlite")).loadSettings().expandedHostGroups.isEmpty)
        XCTAssertTrue(settings.autoReconnect)
        XCTAssertTrue(!settings.saveHistory)
        XCTAssertEqual(AppSettings().appearance, "light")
        var policy = ReconnectPolicy()
        for delay in [5, 10, 30, 60, 120] {
            XCTAssertEqual(policy.nextDelay(exitCode: 255, output: "Connection reset", enabled: true), delay)
        }
        XCTAssertNil(policy.nextDelay(exitCode: 255, output: "", enabled: true))
        XCTAssertTrue(policy.exhausted)
        policy.reset()
        XCTAssertTrue(!policy.exhausted)
        for message in ["Permission denied", "REMOTE HOST IDENTIFICATION HAS CHANGED", "Host key verification failed"] {
            XCTAssertNil(policy.nextDelay(exitCode: 255, output: message, enabled: true))
        }
        XCTAssertNil(policy.nextDelay(exitCode: 0, output: "", enabled: true))
        XCTAssertNil(policy.nextDelay(exitCode: 255, output: "", enabled: false))
        XCTAssertEqual(policy.nextDelay(exitCode: nil, output: "", enabled: true), 5)
    }

    func testHostDisplayAndInteractionMigration() throws {
        let name = HostDisplayName(name: "ecs-shared-nat_proxy", hostname: "iv-yet1b78rggygp2fbqnpj")
        XCTAssertEqual(name.full, "ecs-shared-nat_proxy(iv-yet1b78rggygp2fbqnpj)")
        XCTAssertEqual(name.compact, "ecs-shared-nat_proxy(...fbqnpj)")
        XCTAssertEqual(HostDisplayName(name: "短名", hostname: "abcdef").compact, "短名(abcdef)")
        XCTAssertEqual(HostDisplayName(name: "本地终端", hostname: " \n").full, "本地终端")
        let host = Host(name: "未登录", address: "host.example", group: "生产/华北")
        XCTAssertEqual(host.displayName.full, "未登录(host.example)")
        XCTAssertEqual(host.folderPath, "All Hosts/生产/华北")
        let item = Interaction(hostID: host.id, hostName: host.name, sessionID: UUID(), shell: "bash", command: "pwd")
        let old = try JSONEncoder().encode(item)
        XCTAssertNil(try JSONDecoder().decode(Interaction.self, from: old).hostname)
        var recorded: Interaction?
        let recorder = InteractionRecorder(token: "display", hostID: host.id, hostName: host.name,
                                           sessionID: UUID(), hostname: "iv-yet1b78rggygp2fbqnpj")
        recorder.onInteraction = { recorded = $0 }
        let stream = "\u{1b}]777;bozhou;display;command;/bin/bash;exit 255\u{7}"
            + "\u{1b}]777;bozhou;foreign;exit;0\u{7}"
            + "\u{1b}]777;bozhou;display;exit;255\u{7}"
        for byte in stream.utf8 { _ = recorder.feed([byte]) }
        XCTAssertEqual(recorder.shellExitCode, 255)
        recorder.finish(exitCode: recorder.shellExitCode)
        XCTAssertEqual(recorded?.hostname, "iv-yet1b78rggygp2fbqnpj")
        XCTAssertEqual(recorded?.exitCode, 255)
        let snapshot = try XCTUnwrap(recorded)
        let store = try Store(url: root.appendingPathComponent("display.sqlite"))
        try store.save(snapshot)
        try store.save(Pin(snapshot))
        XCTAssertEqual(try store.list(Interaction.self).first?.hostname, snapshot.hostname)
        XCTAssertEqual(try store.list(Pin.self).first?.interaction.hostname, snapshot.hostname)
        XCTAssertEqual(try JSONDecoder().decode(Interaction.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }

    func testDiffAlignmentAndBoundedLargeOutput() {
        for (old, new) in [("a\n旧值\nc\n", "a\n新值\n增加\nc\n"), ("相同", "相同"), ("", "新增"), ("删除", "")] {
            let diff = OutputDiff(old, new)
            XCTAssertEqual(diff.left.count, diff.right.count)
            XCTAssertEqual(diff.left.filter { $0.kind != .gap }.map(\.text).joined(separator: "\n"), old)
            XCTAssertEqual(diff.right.filter { $0.kind != .gap }.map(\.text).joined(separator: "\n"), new)
            for (left, right) in zip(diff.left, diff.right) where left.kind == .equal && right.kind == .equal {
                XCTAssertEqual(left.text, right.text)
            }
        }
        let diff = OutputDiff("a\n旧值\nc", "a\n新值\n增加\nc")
        XCTAssertEqual(diff.removed, 1); XCTAssertEqual(diff.added, 2)
        let large = (0..<5000).map(String.init).joined(separator: "\n")
        let bounded = OutputDiff(large, large + "\nextra")
        XCTAssertEqual(bounded.added, 1); XCTAssertEqual(bounded.removed, 0)
    }

    func testStructuredLogFilteringAndLegacyRead() throws {
        let log = AppLog(paths: try AppPaths(root: root))
        try "2026-10-04T01:00:00Z 旧日志\n".write(to: log.url, atomically: true, encoding: .utf8)
        log.write("连接成功 中文", category: "连接")
        log.write("认证失败", level: .error, category: "连接")
        let entries = log.entries()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.filter { $0.matches(search: "中文", level: nil, category: "") }.count, 1)
        XCTAssertEqual(entries.filter { $0.matches(search: "", level: .error, category: "连接") }.count, 1)
        XCTAssertEqual(entries.last?.message, "旧日志")
    }
    func testFoldersMetadataAndForwardingMigration() throws {
        var host = Host(name: "三期", address: "127.0.0.1", group: "生产/华北")
        let encoded = try JSONEncoder().encode(host)
        var old = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        for key in ["createdAt", "lastLoginAt", "systemProfile", "forwards"] { old.removeValue(forKey: key) }
        let migrated = try JSONDecoder().decode(Host.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(migrated.group, host.group); XCTAssertTrue(migrated.forwards.isEmpty)
        XCTAssertNil(migrated.lastLoginAt)
        XCTAssertEqual(try HostTree.normalize("/生产/华北/"), "生产/华北")
        XCTAssertEqual(HostTree.ancestors("生产/华北/应用"), ["生产", "生产/华北", "生产/华北/应用"])
        XCTAssertTrue(!HostTree.contains("生产2/华北", in: "生产"))
        XCTAssertThrowsError(try HostTree.normalize("生产/../华北"))
        let paths = try AppPaths(root: root)
        let builder = ConnectionBuilder(paths: paths, askPass: "")
        host.forwards = [LocalForward(remoteHost: "::1")]
        let ssh = try builder.build(host: host, hosts: [host], identities: [])
        defer { ssh.cleanup() }
        XCTAssertTrue(ssh.arguments.contains("127.0.0.1:58080:[::1]:80"))
        XCTAssertTrue(ssh.arguments.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(ssh.logURL?.path.hasSuffix(".ssh.log") == true)
        let sftp = try builder.build(host: host, hosts: [host], identities: [], sftp: true)
        defer { sftp.cleanup() }
        XCTAssertTrue(!sftp.arguments.contains("-L"))
        host.forwards.append(LocalForward())
        XCTAssertThrowsError(try builder.validate(host, hosts: [host], identities: []))
    }
    func testPinDeduplicationAndWorkspaceCopy() throws {
        let paths = try AppPaths(root: root.appendingPathComponent("source"))
        let store = try Store(url: paths.database)
        let first = Interaction(hostName: "A", sessionID: UUID(), shell: "bash", command: "pwd", output: "/tmp\n")
        let other = Interaction(hostName: "B", sessionID: UUID(), shell: "zsh", command: "pwd", output: "/tmp\n")
        try store.save(Pin(first)); try store.save(Pin(other))
        XCTAssertEqual(try store.list(Pin.self).count, 1)
        var different = other; different.output = "/var\n"
        try store.save(Pin(different))
        XCTAssertEqual(try store.list(Pin.self).count, 2)
        try store.save(HostFolder(path: "生产/华北"))
        try store.save(Host(name: "sample", address: "localhost", group: "生产/华北"))
        var settings = AppSettings()
        settings.expandedHostGroups = ["生产", "生产/华北"]
        try store.saveSettings(settings)
        try Data("test fingerprint".utf8).write(to: paths.knownHosts)
        let copied = try WorkspaceLocation.copy(store: store, from: paths, to: root.appendingPathComponent("target"))
        let loaded = try Store(url: copied.database)
        XCTAssertEqual(try loaded.list(Pin.self), try store.list(Pin.self))
        XCTAssertEqual(try loaded.list(Host.self), try store.list(Host.self))
        XCTAssertEqual(try loaded.list(HostFolder.self), try store.list(HostFolder.self))
        XCTAssertEqual(try loaded.loadSettings(), settings)
        XCTAssertEqual(try Data(contentsOf: copied.knownHosts), try Data(contentsOf: paths.knownHosts))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.database.path))
        XCTAssertThrowsError(try WorkspaceLocation.copy(store: store, from: paths, to: copied.root))
        XCTAssertThrowsError(try WorkspaceLocation.copy(store: store, from: paths, to: paths.root.appendingPathComponent("nested")))
    }
    func testReadOnlySystemProbe() throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", SystemProbe.script(token: "system-test")]
        process.standardOutput = output; process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let recorder = InteractionRecorder(token: "system-test", hostID: nil, hostName: "test", sessionID: UUID())
        var profile: SystemProfile?
        var interactions = 0
        recorder.onSystemProfile = { profile = $0 }
        recorder.onInteraction = { _ in interactions += 1 }
        var visible: [UInt8] = []
        for byte in data { visible += recorder.feed([byte]) }
        XCTAssertTrue(visible.isEmpty)
        XCTAssertTrue(profile?.operatingSystem.contains("macOS") == true)
        XCTAssertTrue(profile?.kernel.contains("Darwin") == true)
        XCTAssertTrue(profile?.cpu.isEmpty == false)
        XCTAssertTrue(profile?.hostname?.isEmpty == false)
        let oldProfile = Data(#"{"collectedAt":0,"operatingSystem":"Linux","kernel":"6.1","cpu":"x86","memory":"1G"}"#.utf8)
        let migrated = try JSONDecoder().decode(SystemProfile.self, from: oldProfile)
        XCTAssertNil(migrated.hostname)
        XCTAssertEqual(migrated.kernel, "6.1")
        let sections = "[os]\nLinux\n[memory]\n1G\n[future]\nnot-memory\n[hostname]\nserver-a\n[kernel]\n6.1\n[cpu]\nx86\n"
        let parsed = SystemProbe.parse(Data(sections.utf8).base64EncodedString())
        XCTAssertEqual(parsed?.hostname, "server-a")
        XCTAssertEqual(parsed?.memory, "1G")
        XCTAssertEqual(parsed?.kernel, "6.1")
        XCTAssertEqual(parsed?.cpu, "x86")
        let legacy = SystemProbe.parse(Data("[os]\nLinux\n[kernel]\n5.10\n[cpu]\nx86\n[memory]\n2G\n".utf8).base64EncodedString())
        XCTAssertNil(legacy?.hostname)
        XCTAssertEqual(legacy?.memory, "2G")
        XCTAssertEqual(try JSONDecoder().decode(SystemProfile.self, from: JSONEncoder().encode(parsed!)), parsed)
        XCTAssertEqual(interactions, 0)
    }

    func testSystemProfileSummaries() throws {
        let os = """
        NAME="Debian GNU/Linux"
        VERSION_ID="12"
        PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
        HOME_URL="https://www.debian.org/"
        """
        let cpu = """
        Architecture: x86_64
        CPU(s): 64
        On-line CPU(s) list: 0-63
        Model name: AMD EPYC 7R13 64-Core Processor
        Thread(s) per core: 2
        Core(s) per socket: 32
        Socket(s): 1
        Vulnerability Spectre v1: Mitigation
        """
        let memory = "MemTotal: 67108864 kB\nMemFree: 1048576 kB\nMemAvailable: 12582912 kB\nBuffers: 2048 kB"
        let profile = SystemProfile(operatingSystem: os, kernel: "Linux x86_64", cpu: cpu, memory: memory)
        XCTAssertEqual(profile.operatingSystem, "Debian GNU/Linux 12 (bookworm)")
        XCTAssertEqual(profile.cpu, "AMD EPYC 7R13 64-Core Processor")
        XCTAssertEqual(profile.cpuLogicalCount, 64)
        XCTAssertEqual(profile.cpuSummary, "AMD EPYC 7R13 64-Core Processor · 64 logical CPUs")
        XCTAssertEqual(profile.memory, "12.00 GiB")
        let legacy: [String: Any] = ["collectedAt": 0, "operatingSystem": os, "cpu": cpu, "memory": memory, "kernel": "Linux"]
        let decoded = try JSONDecoder().decode(SystemProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.operatingSystem, profile.operatingSystem)
        XCTAssertEqual(decoded.cpuSummary, profile.cpuSummary)
        XCTAssertEqual(decoded.memory, profile.memory)
        XCTAssertEqual(try JSONDecoder().decode(SystemProfile.self, from: JSONEncoder().encode(decoded)), decoded)
        let mac = SystemProfile(operatingSystem: "ProductName: macOS\nProductVersion: 26.1\nBuildVersion: 25B",
                                kernel: "Darwin", cpu: "Apple M4\n10", memory: """
                                Mach Virtual Memory Statistics: (page size of 16384 bytes)
                                Pages free: 65536.
                                Pages inactive: 131072.
                                Pages speculative: 65536.
                                Pages purgeable: 65536.
                                """)
        XCTAssertEqual(mac.operatingSystem, "macOS 26.1")
        XCTAssertEqual(mac.cpuSummary, "Apple M4 · 10 logical CPUs")
        XCTAssertEqual(mac.memory, "4.00 GiB")
        let absent = SystemProfile(operatingSystem: "ID=unknown", kernel: "", cpu: "Flags: unknown", memory: "hw.memsize: 17179869184")
        XCTAssertTrue(absent.operatingSystem.isEmpty && absent.cpu.isEmpty && absent.memory.isEmpty)
        XCTAssertEqual(SystemProfile(operatingSystem: #"PRETTY_NAME="Linux \"quoted\"""#, kernel: "", cpu: "", memory: "").operatingSystem, #"Linux "quoted""#)
        XCTAssertEqual(SystemProfile(operatingSystem: "", kernel: "", cpu: "", memory: "MemAvailable: 0 kB").memory, "0.00 GiB")
    }
}
