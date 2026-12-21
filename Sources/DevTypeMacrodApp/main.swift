import Darwin
import DevTypeMacrodCore
import Foundation

private func printUsage() {
    let text = """
    devtype-macrod — Optional local macro provider daemon for DevType

    Usage:
      devtype-macrod [--config <path>] [--socket <path>]
      devtype-macrod --print-sample-config
      devtype-macrod --help

    Security model:
      • Listens only on a local AF_UNIX socket (default: $HOME/Library/Caches/devtype/macro.sock)
      • Enforces 0700 socket directory permissions, 0600 socket permissions, and LOCAL_PEERCRED UID match
      • Default-deny allowlist: only explicitly configured commands run
    """
    fputs(text + "\n", stderr)
}

var configPathOverride: String?
var socketPathOverride: String?

let args = Array(CommandLine.arguments.dropFirst())
var index = 0
while index < args.count {
    let arg = args[index]
    switch arg {
    case "--help", "-h":
        printUsage()
        exit(0)
    case "--print-sample-config":
        print(MacroDaemonConfig.sampleJSON())
        exit(0)
    case "--config":
        index += 1
        guard index < args.count else {
            fputs("error: --config requires a path\n", stderr)
            exit(2)
        }
        configPathOverride = args[index]
    case "--socket":
        index += 1
        guard index < args.count else {
            fputs("error: --socket requires a path\n", stderr)
            exit(2)
        }
        socketPathOverride = args[index]
    default:
        fputs("error: unknown argument '\(arg)'\n", stderr)
        printUsage()
        exit(2)
    }
    index += 1
}

let configPath = configPathOverride ?? MacroDaemonConfig.defaultConfigPath()
let config: MacroDaemonConfig
if let configPath, FileManager.default.fileExists(atPath: configPath) {
    do {
        config = try MacroDaemonConfig.load(from: URL(fileURLWithPath: configPath))
    } catch {
        fputs("error: failed to load config at \(configPath): \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    config = MacroDaemonConfig()
}

guard let socketPath = socketPathOverride ?? config.socketPath ?? MacroDaemonConfig.defaultSocketPath() else {
    fputs("error: unable to resolve socket path (set HOME or pass --socket)\n", stderr)
    exit(1)
}

let server = MacroDaemonServer(socketPath: socketPath, config: config)
do {
    try server.bindAndListen()
} catch {
    fputs("error: failed to bind Unix socket at \(socketPath): \(error.localizedDescription)\n", stderr)
    exit(1)
}

signal(SIGPIPE, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
sigintSource.setEventHandler {
    server.stop()
    exit(0)
}

sigtermSource.setEventHandler {
    server.stop()
    exit(0)
}

sigintSource.resume()
sigtermSource.resume()

fputs("devtype-macrod listening on \(socketPath) (\(config.allowlist.count) allowlist rule(s))\n", stderr)
DispatchQueue.global(qos: .userInitiated).async {
    server.runLoop()
    exit(0)
}

dispatchMain()
