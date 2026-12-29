import Foundation
import CryptoKit

public struct SSHLaunch {
    public var executable = "/usr/bin/ssh"
    public var arguments: [String]
    public var environment: [String: String]
    public var directory: URL
    public var token: String
    public var logURL: URL?
    public var knownHostsURL: URL?
    public var hostKeyEndpoints: [SSHHostKeyEndpoint] = []
    public init(executable: String = "/usr/bin/ssh", arguments: [String], environment: [String: String], directory: URL, token: String, logURL: URL? = nil) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.directory = directory; self.token = token
        self.logURL = logURL
    }
    public func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

public struct ConnectionBuilder {
    public let paths: AppPaths
    public let askPass: String
    public init(paths: AppPaths, askPass: String) { self.paths = paths; self.askPass = askPass }

    public func validate(_ host: Host, hosts: [Host], identities: [Identity]) throws {
        guard !host.name.trimmingCharacters(in: .whitespaces).isEmpty else { throw BozhouError.invalid(L10n.tr("Enter a host name")) }
        guard validAddress(host.address) else { throw BozhouError.invalid(L10n.tr("Host address must be a domain name, IPv4 or IPv6 address")) }
        guard (1...65535).contains(host.port) else { throw BozhouError.invalid(L10n.tr("Port must be between 1 and 65535")) }
        guard !host.username.isEmpty, host.username.range(of: #"^[a-zA-Z0-9_.@\\-]+\z"#, options: .regularExpression) != nil,
              !host.username.hasPrefix("-") else { throw BozhouError.invalid(L10n.tr("Enter a valid SSH username")) }
        if host.authentication == .identity {
            guard let key = identities.first(where: { $0.id == host.identityID }) else { throw BozhouError.invalid(L10n.tr("Select a private key first")) }
            guard key.privateKeyPath.hasPrefix("/"), safeConfigPath(key.privateKeyPath),
                  FileManager.default.isReadableFile(atPath: key.privateKeyPath) else { throw BozhouError.invalid(L10n.tr("Private key file is missing, invalid or unreadable")) }
        }
        if !host.shell.isEmpty {
            guard host.shell.hasPrefix("/"), host.shell.range(of: #"^/[a-zA-Z0-9_./-]+$"#, options: .regularExpression) != nil else {
                throw BozhouError.invalid(L10n.tr("Shell must be an absolute path, such as /bin/bash"))
            }
        }
        for (name, value) in host.environment {
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  !value.contains("\0") else { throw BozhouError.invalid(L10n.tr("Invalid environment variable name or value: \(name)")) }
        }
        if let proxy = host.proxy {
            guard validAddress(proxy.host), (1...65535).contains(proxy.port) else { throw BozhouError.invalid(L10n.tr("Invalid proxy address or port")) }
            guard host.jumpHosts.isEmpty else { throw BozhouError.invalid(L10n.tr("A host cannot use both a network proxy and a jump host chain")) }
        }
        var ports: Set<Int> = []
        for forward in host.forwards where forward.enabled {
            guard (1...65535).contains(forward.localPort), (1...65535).contains(forward.remotePort),
                  validAddress(forward.remoteHost), ports.insert(forward.localPort).inserted else {
                throw BozhouError.invalid(L10n.tr("Forwarding ports must be between 1 and 65535, local ports must be unique per host, and destination addresses must be valid"))
            }
        }
        _ = try chain(for: host, hosts: hosts)
    }

    public func chain(for host: Host, hosts: [Host]) throws -> [Host] {
        var result: [Host] = [], visited: Set<UUID> = [host.id]
        func visit(_ id: UUID) throws {
            guard visited.insert(id).inserted else { throw BozhouError.invalid(L10n.tr("Jump host chain contains a cycle or duplicate host")) }
            guard let hop = hosts.first(where: { $0.id == id }) else { throw BozhouError.invalid(L10n.tr("A jump host has been deleted. Select another host.")) }
            for next in hop.jumpHosts { try visit(next) }
            result.append(hop)
            guard result.count <= 12 else { throw BozhouError.invalid(L10n.tr("Jump host chains support up to 12 hops")) }
        }
        for id in host.jumpHosts { try visit(id) }
        return result
    }

    private func validatedRoute(for host: Host, hosts: [Host], identities: [Identity]) throws -> [Host] {
        try validate(host, hosts: hosts, identities: identities)
        let chain = try chain(for: host, hosts: hosts)
        for hop in chain { try validate(hop, hosts: hosts, identities: identities) }
        // A network proxy may precede the first hop only.
        guard !chain.dropFirst().contains(where: { $0.proxy != nil }) else {
            throw BozhouError.invalid(L10n.tr("A network proxy can only be configured on the first jump host"))
        }
        return chain + [host]
    }

    public func build(host: Host, hosts: [Host], identities: [Identity], sftp: Bool = false) throws -> SSHLaunch {
        let route = try validatedRoute(for: host, hosts: hosts, identities: identities)
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let directory = paths.sessions.appendingPathComponent(token, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let configURL = directory.appendingPathComponent("config")
            var config = """
            Host *
                UserKnownHostsFile \(quoteConfig(paths.knownHosts.path))
                GlobalKnownHostsFile /dev/null
                StrictHostKeyChecking ask
                UpdateHostKeys no
                HashKnownHosts yes
                ConnectTimeout 15
                ServerAliveInterval 15
                ServerAliveCountMax 3
                TCPKeepAlive yes
                ForwardAgent no
                SendEnv LANG
                PermitLocalCommand no
                LogLevel VERBOSE
                NumberOfPasswordPrompts 3

            """
            for (index, item) in route.enumerated() {
                config += "\nHost bz-\(index)\n    HostName \(item.address)\n    User \(item.username)\n    Port \(item.port)\n"
                if let alias = hostKeyAlias(for: Array(route.prefix(index + 1))) {
                    config += "    HostKeyAlias \(alias)\n"
                }
                switch item.authentication {
                case .password:
                    config += "    PreferredAuthentications keyboard-interactive,password\n    PubkeyAuthentication no\n"
                case .identity:
                    let identity = identities.first { $0.id == item.identityID }!
                    config += "    IdentityFile \(quoteConfig(identity.privateKeyPath))\n    IdentitiesOnly yes\n    PreferredAuthentications publickey\n"
                case .agent:
                    // Disable ambient private-key files; agent identities remain available.
                    config += "    IdentityFile none\n    PreferredAuthentications publickey,keyboard-interactive,password\n"
                case .kerberos:
                    config += """
                        GSSAPIAuthentication yes
                        GSSAPIDelegateCredentials no
                        PreferredAuthentications gssapi-with-mic
                        PubkeyAuthentication no
                        PasswordAuthentication no
                        KbdInteractiveAuthentication no

                    """
                }
                if let proxy = item.proxy {
                    let kind = proxy.kind == .socks5 ? "5" : "connect"
                    let address = proxy.host.contains(":") ? "[\(proxy.host)]" : proxy.host
                    config += "    ProxyCommand /usr/bin/nc -X \(kind) -x \(address):\(proxy.port) %h %p\n"
                }
                if index > 0 {
                    // OpenSSH's implicit -J command does not quote its -F path. Build one
                    // shell-quoted command per hop; each child inherits its own credential ID.
                    let previous = route[index - 1]
                    let args = ["/usr/bin/env", "BOZHOU_AUTH_HOST=\(previous.id.uuidString)",
                                "/usr/bin/ssh", "-F", configURL.path, "-W"]
                    let command = args.map { shellQuote($0).replacingOccurrences(of: "%", with: "%%") }.joined(separator: " ")
                    // OpenSSH invokes ProxyCommand through the user's shell with its own
                    // `exec` prefix. Adding another one breaks when that shell is Bash.
                    config += "    ProxyCommand \(command) '[%h]:%p' bz-\(index - 1)\n"
                }
            }
            try config.write(to: configURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            var env = ProcessInfo.processInfo.environment
            env["SSH_ASKPASS"] = askPass
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["BOZHOU_AUTH_HOST"] = host.id.uuidString
            env["BOZHOU_AUTH_DATABASE"] = paths.database.path
            env["BOZHOU_AUTH_SESSION"] = directory.path
            env["BOZHOU_LANGUAGE"] = L10n.language.rawValue
            env["DISPLAY"] = "bozhou:0"
            env["TERM"] = "xterm-256color"
            env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
            let logURL = paths.logs.appendingPathComponent("\(token).ssh.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            var args = ["-E", logURL.path, "-F", configURL.path]
            if sftp {
                args += ["-T", "-s", "bz-\(route.count - 1)", "sftp"]
            } else {
                args += forwardingArguments(for: host)
                args += ["-tt", "bz-\(route.count - 1)", ShellIntegration.bootstrap(host: host, token: token)]
            }
            var launch = SSHLaunch(arguments: args, environment: env, directory: directory, token: token, logURL: logURL)
            launch.knownHostsURL = paths.knownHosts
            launch.hostKeyEndpoints = route.enumerated().map { index, item in
                SSHHostKeyEndpoint(host: item, alias: hostKeyAlias(for: Array(route.prefix(index + 1))))
            }
            return launch
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func forwardingArguments(for host: Host) -> [String] {
        let forwards = host.forwards.filter(\.enabled)
        return forwards.isEmpty ? [] : ["-o", "ExitOnForwardFailure=yes"] + forwards.flatMap { ["-L", $0.specification] }
    }

    /// A standalone login command for the user's terminal; no session files or AskPass.
    public func terminalCommand(for host: Host, hosts: [Host], identities: [Identity]) throws -> String {
        let route = try validatedRoute(for: host, hosts: hosts, identities: identities)
        func word(_ value: String) -> String {
            value.range(of: #"^[A-Za-z0-9_./:@,=+-]+\z"#, options: .regularExpression) != nil ? value : shellQuote(value)
        }
        var via: [String] = [], assignments: [String] = []
        for (index, node) in route.enumerated() {
            let destination = "\(node.username)@\(node.address)"
            let last = index == route.count - 1
            if index == 0, !last, node.authentication == .agent, node.proxy == nil,
               !node.username.contains("\\"), !node.username.contains("@") {
                let address = node.address.contains(":") ? "[\(node.address)]" : node.address
                via = ["-J", "\(node.username)@\(address)" + (node.port == 22 ? "" : ":\(node.port)")]
                continue
            }
            var args = ["ssh"]
            if node.port != 22 { args += ["-p", String(node.port)] }
            switch node.authentication {
            case .agent: break // The terminal's SSH client already uses its local agent.
            case .password: args += ["-o", "PreferredAuthentications=keyboard-interactive,password"]
            case .identity:
                let key = identities.first { $0.id == node.identityID }!
                args += ["-i", key.privateKeyPath, "-o", "IdentitiesOnly=yes"]
            case .kerberos:
                args += ["-o", "GSSAPIAuthentication=yes", "-o", "GSSAPIDelegateCredentials=no",
                         "-o", "PreferredAuthentications=gssapi-with-mic"]
            }
            if let alias = hostKeyAlias(for: Array(route.prefix(index + 1))) {
                args += ["-o", "HostKeyAlias=" + alias]
            }
            if let proxy = node.proxy {
                let address = proxy.host.contains(":") ? "[\(proxy.host)]" : proxy.host
                let nc = ["/usr/bin/nc", "-X", proxy.kind == .socks5 ? "5" : "connect",
                          "-x", "\(address):\(proxy.port)", node.address, String(node.port)]
                args += ["-o", "ProxyCommand=" + nc.map(word).joined(separator: " ")]
            }
            args += via
            if last {
                args += forwardingArguments(for: node) + [destination]
                return (assignments + args.map(word)).joined(separator: " ")
            }
            // -J does not pass identity, Kerberos or proxy options to its child ssh.
            let next = route[index + 1]
            args += ["-W", "[\(next.address)]:\(next.port)", destination]
            let hop = args.map(word).joined(separator: " ")
            if index + 2 < route.count && via.first == "-o" {
                // Bound quoting depth on long chains. Each child shell reads one
                // literal command from its inherited environment, exactly once.
                let name = "BOZHOU_JUMP_\(index)"
                assignments.append(name + "=" + shellQuote(hop))
                via = ["-o", "ProxyCommand=/bin/sh -c \"$\(name)\""]
            } else {
                via = ["-o", "ProxyCommand=" + hop]
            }
        }
        preconditionFailure("A validated route includes the destination")
    }

    private func hostKeyAlias(for route: [Host]) -> String? {
        // Keep direct connections compatible with existing address/port fingerprints.
        // Routed addresses belong to the network reached through the entire prefix,
        // including a proxy before the first jump. Apply this to intermediate hops too.
        guard route.count > 1 || route.first?.proxy != nil else { return nil }
        var components = ["bozhou-route-v1"]
        for host in route {
            if let proxy = host.proxy {
                components += ["proxy", proxy.kind.rawValue, proxy.host.lowercased(), String(proxy.port)]
            }
            components += ["ssh", host.address.lowercased(), String(host.port)]
        }
        // NUL cannot occur in validated endpoints. Do not include session IDs, saved
        // record IDs, names or credentials: edits must not reset an endpoint's trust.
        let digest = SHA256.hash(data: Data(components.joined(separator: "\0").utf8))
        return "bozhou-route-v1-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private func validAddress(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") &&
        value.range(of: #"^[A-Za-z0-9_:][A-Za-z0-9_.:-]*\z"#, options: .regularExpression) != nil
    }
    private func safeConfigPath(_ value: String) -> Bool {
        !value.contains(where: { $0.isNewline || $0 == "\0" || $0 == "\"" || $0 == "%" || $0 == "\\" })
    }
    private func quoteConfig(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "%", with: "%%") + "\""
    }
}

public func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
