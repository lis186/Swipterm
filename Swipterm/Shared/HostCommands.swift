import CoreLocation
import Foundation
import SwiptermKit

nonisolated struct HostCommands: Sendable {
    let system: LinuxSystem
    let store: ContainerStore
    let settings: AppSettings
    let fonts: ImportedFontStore
    let powerUsage: PowerUsageStore
    let sessionManager: TerminalSessionManager?
    let location: HostLocation
    #if DEBUG || SIDELOAD
        let jit: SwiptJIT
    #endif
    let hostMounts: HostMountStore
    let catalog: LinuxDistributionCatalogStore

    struct Failure: LocalizedError {
        let message: String
        var status: Int32 = 1

        var errorDescription: String? {
            message
        }
    }

    static let helpFlags: [(value: String, description: String)] = [
        ("-h", "Show help"),
        ("--help", "Show help"),
    ]

    private static let caffeinateModes: [(value: String, description: String)] = [
        ("on", "Enable background execution"),
        ("off", "Disable background execution"),
        ("status", "Show current status"),
    ]

    private static let completionShells: [(value: String, description: String)] = [
        ("bash", "Bash completion script"),
        ("zsh", "Zsh completion script"),
        ("fish", "Fish completion script"),
        ("nushell", "Nushell completion script"),
    ]

    private static let mountCommandEntry: (name: String, arguments: String, description: String) = (
        "mount",
        mountCommandArguments,
        "Mount or list host directories"
    )

    private static var commands: [(name: String, arguments: String, description: String)] {
        var list: [(name: String, arguments: String, description: String)] = [
            ("open", "<url|file...>", "Open a URL or preview files on the host"),
            ("share", "<file|url...>", "Share files or URLs on the host"),
            ("save", "<file...>", "Save files to the host"),
            ("pick", "[options] [<dest>]", "Import files or photos from the host"),
        ]
        list.append(("location", "[options]", "Read device location"))
        list.append(("say", "[options] [<text>...]", "Speak text aloud on the host"))
        list.append(("caffeinate", "[\(caffeinateModes.map(\.value).joined(separator: "|"))]", "Manage background execution"))
        #if DEBUG || SIDELOAD
            list.append(("jit", "[status|on|off|token <token>]", "Manage JIT compilation"))
            if HostExecution.isAvailable {
                list.append(("host", "[options] [<command> [arg...]]", "Run a command or shell on the host"))
            }
        #endif
        list.append(contentsOf: [
            mountCommandEntry,
            ("umount", "<dir>", "Unmount a host directory"),
            ("port", "[<command>]", "Manage container port forwarding"),
            ("container", "<command>", "Manage containers"),
            ("power", "[options|reset]", "Show or reset power usage statistics"),
            ("font", "[<command>]", "Manage terminal fonts"),
            ("tab", "[<command>]", "Manage terminal tabs"),
            ("reclaim", "", "Reclaim guest memory caches"),
            ("restart", "", "Restart the active container"),
            ("completion", "<\(completionShells.map(\.value).joined(separator: "|"))>", "Generate shell completion script"),
        ])
        return list
    }

    private static let accuracyLevels: [(value: String, description: String)] = [
        ("reduced", "Reduced (~5 km, lowest power)"),
        ("3km", "Three kilometers"),
        ("1km", "One kilometer"),
        ("100m", "Hundred meters"),
        ("10m", "Nearest ten meters"),
        ("best", "Best accuracy"),
        ("nav", "Best for navigation"),
    ]

    private static let locationOptions: [(short: Character, long: String, value: String?, description: String)] = [
        ("w", "watch", nil, "Stream location updates continuously"),
        ("a", "accuracy", "<level>", "Desired location accuracy"),
        ("j", "json", nil, "Format output as JSON lines"),
        ("h", "help", nil, "Show help"),
    ]

    private static let swiptermUsage = usage("swipterm <command> [options]", [
        ("commands", (commands + [("help", "[command]", "Show help for a command")]).map {
            ($0.arguments.isEmpty ? $0.name : "\($0.name) \($0.arguments)", $0.description)
        }),
    ])

    private static let locationUsage = usage("swipterm location [options]", [
        ("options", locationOptions.map { option in
            ("-\(option.short), --\(option.long)" + (option.value.map { " \($0)" } ?? ""), option.description)
        }),
        ("levels", accuracyLevels.map { ($0.value, $0.description) }),
    ])

    private static let caffeinateUsage = commandUsage("caffeinate")
    private static let completionUsage = commandUsage("completion")

    static func usage(_ synopsis: String, _ sections: [(title: String, rows: [(syntax: String, description: String)])]) -> String {
        let width = sections.flatMap(\.rows).map(\.syntax.count).max()! + 2
        var text = "usage: \(synopsis)\n"
        for section in sections {
            text += "\n\(section.title):\n"
            for row in section.rows {
                text += "  " + row.syntax.padding(toLength: width, withPad: " ", startingAt: 0) + row.description + "\n"
            }
        }
        return text
    }

    static func commandUsage(_ name: String, invokedAs commandName: String? = nil) -> String {
        let command = commands.first { $0.name == name }!
        let prefix = commandName ?? "swipterm \(name)"
        return command.arguments.isEmpty ? "usage: \(prefix)\n" : "usage: \(prefix) \(command.arguments)\n"
    }

    private struct LocationOptions: Sendable {
        var watch = false
        var accuracy: HostLocation.Accuracy?
        var json = false
        var help = false
    }

    private struct LocationPayload: Encodable {
        let latitude: Double
        let longitude: Double
        let horizontalAccuracy: Double
        let altitude: Double?
        let verticalAccuracy: Double?
        let speed: Double?
        let speedAccuracy: Double?
        let course: Double?
        let courseAccuracy: Double?
        let floor: Int?
        let accuracyAuthorization: String
        let timestamp: String
    }

    func register(on runtime: LinuxRuntime) async throws {
        try await runtime.registerCommand(named: "swipterm") { invocation in
            try await handleSwipterm(invocation)
        }
        for name in ["open", "xdg-open"] {
            try await runtime.registerCommand(named: name) { invocation in
                try await handleOpen(invocation, arguments: invocation.arguments[...], commandName: name, strictHelp: false)
            }
        }
        try await HostFetchCommand.register(on: runtime, store: store)
        try await ShellCompletion.install(on: runtime.fileSystem)
    }

    private func handleSwipterm(_ invocation: HostCommandInvocation) async throws -> Int32 {
        guard let subcommand = invocation.arguments.first else {
            try await invocation.standardError.write(Data(Self.swiptermUsage.utf8))
            return 2
        }
        let rest = invocation.arguments.dropFirst()
        switch subcommand {
        case "-h", "--help":
            try await invocation.standardOutput.write(Data(Self.swiptermUsage.utf8))
            return 0
        case "help":
            guard let topic = rest.first else {
                try await invocation.standardOutput.write(Data(Self.swiptermUsage.utf8))
                return 0
            }
            let helpText: String? = switch topic {
            case "open": Self.commandUsage("open")
            case "share": Self.commandUsage("share")
            case "save": Self.commandUsage("save")
            case "pick": Self.pickUsage
            case "say": Self.sayUsage
            case "mount": Self.mountUsage
            case "umount", "unmount": Self.umountUsage
            case "port": Self.portUsage
            case "container": Self.containerUsage
            case "power": Self.powerUsageText
            case "font": Self.fontUsage
            case "tab": Self.tabUsage
            case "reclaim": Self.commandUsage("reclaim")
            case "restart": Self.commandUsage("restart")
            case "completion": Self.completionUsage
            default: Self.conditionalHelpText(for: topic)
            }
            guard let helpText else {
                try await invocation.standardError.write(Data("swipterm: unknown command: \(topic)\n".utf8))
                return 2
            }
            try await invocation.standardOutput.write(Data(helpText.utf8))
            return 0
        case "open":
            return try await handleOpen(invocation, arguments: rest, commandName: "swipterm open", strictHelp: true)
        case "share":
            return try await handleShare(invocation, arguments: rest)
        case "save":
            return try await handleSave(invocation, arguments: rest)
        case "pick":
            return try await handlePick(invocation, arguments: rest)
        case "location":
            return try await handleLocation(invocation, arguments: rest)
        case "say":
            return try await handleSay(invocation, arguments: rest)
        case "caffeinate":
            return try await handleCaffeinate(invocation, arguments: rest)
        #if DEBUG || SIDELOAD
            case "jit":
                return try await handleJIT(invocation, arguments: rest)
            case "host" where HostExecution.isAvailable:
                return try await handleHost(invocation, arguments: rest)
        #endif
        case "mount":
            return try await handleMount(invocation, arguments: rest)
        case "umount", "unmount":
            return try await handleUnmount(invocation, arguments: rest)
        case "port":
            return try await handlePort(invocation, arguments: rest)
        case "container":
            return try await handleContainer(invocation, arguments: rest)
        case "power":
            return try await handlePower(invocation, arguments: rest)
        case "font":
            return try await handleFont(invocation, arguments: rest)
        case "tab":
            return try await handleTab(invocation, arguments: rest)
        case "reclaim":
            return try await handleReclaim(invocation, arguments: rest)
        case "restart":
            return try await handleRestart(invocation, arguments: rest)
        case "completion":
            return try await Self.handleCompletion(invocation, arguments: rest)
        case "__complete":
            return try await handleCompleteQuery(invocation, arguments: rest)
        default:
            try await invocation.standardError.write(Data("swipterm: unknown command: \(subcommand)\n".utf8))
            return 2
        }
    }

    private static func conditionalHelpText(for topic: String) -> String? {
        if topic == "location" {
            return locationUsage
        }
        if topic == "caffeinate" {
            return caffeinateUsage
        }
        #if DEBUG || SIDELOAD
            if topic == "jit" {
                return jitUsage
            }
            if topic == "host", HostExecution.isAvailable {
                return hostUsage
            }
        #endif
        return nil
    }

    private func handleCaffeinate(
        _ invocation: HostCommandInvocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        if arguments.count > 1 {
            try await invocation.standardError.write(Data(Self.caffeinateUsage.utf8))
            return 2
        }
        switch arguments.first {
        case nil, "on":
            do {
                try await location.enableCaffeinateFromCommand()
                return 0
            } catch is CancellationError {
                return 1
            } catch {
                try await invocation.standardError.write(Data("swipterm caffeinate: \(error.localizedDescription)\n".utf8))
                return 1
            }
        case "off":
            await location.setCaffeinateEnabled(false)
            return 0
        case "status":
            let enabled = await MainActor.run { settings.isCaffeinateEnabled }
            try await invocation.standardOutput.write(Data((enabled ? "enabled\n" : "disabled\n").utf8))
            return 0
        case "-h", "--help":
            try await invocation.standardOutput.write(Data(Self.caffeinateUsage.utf8))
            return 0
        default:
            try await invocation.standardError.write(Data(Self.caffeinateUsage.utf8))
            return 2
        }
    }

    private static func handleCompletion(
        _ invocation: HostCommandInvocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        guard arguments.count == 1, let target = arguments.first else {
            try await invocation.standardError.write(Data(completionUsage.utf8))
            return 2
        }
        switch target {
        case "-h", "--help":
            try await invocation.standardOutput.write(Data(completionUsage.utf8))
            return 0
        case "bash":
            try await invocation.standardOutput.write(Data(ShellCompletion.bashScript.utf8))
            return 0
        case "zsh":
            try await invocation.standardOutput.write(Data(ShellCompletion.zshScript.utf8))
            return 0
        case "fish":
            try await invocation.standardOutput.write(Data(ShellCompletion.fishScript.utf8))
            return 0
        case "nushell", "nu":
            try await invocation.standardOutput.write(Data(ShellCompletion.nushellScript.utf8))
            return 0
        default:
            try await invocation.standardError.write(Data("swipterm completion: unsupported shell: \(target)\n\(completionUsage)".utf8))
            return 2
        }
    }

    private func handleCompleteQuery(
        _ invocation: HostCommandInvocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        var descriptions = false
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let arg = arguments[index]
            index = arguments.index(after: index)
            if arg == "--" {
                break
            }
            if arg == "--descriptions" {
                descriptions = true
            }
        }
        let words = index < arguments.endIndex ? Array(arguments[index...]) : [""]
        if words.first == "font" {
            await fonts.bootstrap()
        }
        let needsSystemFonts = words.count >= 2 && words[0] == "font" && words[1] == "use"
        let state = await MainActor.run {
            let otherContainers = store.containers.filter { $0.id != store.activeContainerID }.map(\.metadata.name)
            let allContainers = store.containers.map { ($0.metadata.name, $0.id) }
            let activeMounts = hostMounts.entries.map { ($0.mount.guestPath, $0.mount.displayHost) }
            var unforwardedPorts: [(String, String)] = []
            var forwardedPorts: [(String, String)] = []
            for port in system.network.ports {
                let spec = port.id.transportProtocol == .tcp ? String(port.id.number) : "\(port.id.number)/udp"
                let proc = port.processes.compactMap(\.name).first ?? port.id.transportProtocol.rawValue.uppercased()
                if port.isForwarded, port.failure == nil {
                    forwardedPorts.append((spec, proc))
                } else {
                    unforwardedPorts.append((spec, proc))
                }
            }
            let importedFonts = fonts.fonts.map(\.familyName)
            let allMonospace = needsSystemFonts ? Self.monospaceFontFamilies() : []
            let tabs = sessionManager?.sessions.map { (String($0.number), $0.title) } ?? []
            return CompletionState(
                otherContainers: otherContainers,
                allContainers: allContainers,
                mounts: activeMounts,
                unforwardedPorts: unforwardedPorts,
                forwardedPorts: forwardedPorts,
                importedFonts: importedFonts,
                allMonospaceFonts: allMonospace,
                tabs: tabs
            )
        }
        let items = Self.completionCandidates(for: words, state: state)
        guard !items.isEmpty else {
            return 0
        }
        var output = ""
        for item in items {
            if descriptions {
                output += "\(item.value)\t\(item.description)\n"
            } else {
                output += "\(item.value)\n"
            }
        }
        try await invocation.standardOutput.write(Data(output.utf8))
        return 0
    }

    private static func completionCandidates(
        for words: [String],
        state: CompletionState
    ) -> [(value: String, description: String)] {
        let subcommands = commands.map { (value: $0.name, description: $0.description) }
        let first = words[0]
        if words.count == 1 {
            if first.hasPrefix("-") {
                return helpFlags.filter { $0.value.hasPrefix(first) }
            }
            return (subcommands + [("help", "Show help for a command")]).filter { $0.value.hasPrefix(first) }
        }

        let current = words[words.count - 1]
        let previous = words.count >= 3 ? words[words.count - 2] : nil
        let prior = words.dropFirst().dropLast()
        if prior.contains("--") {
            return []
        }

        switch first {
        case "help":
            guard words.count == 2, !current.hasPrefix("-") else { return [] }
            return subcommands.filter { $0.value.hasPrefix(current) }

        case "completion":
            if current.hasPrefix("-") {
                return helpFlags.filter { $0.value.hasPrefix(current) }
            }
            guard words.count == 2 else { return [] }
            return completionShells.filter { $0.value.hasPrefix(current) }

        case "open", "share", "save", "say", "reclaim", "restart":
            guard current.hasPrefix("-") else { return [] }
            return helpFlags.filter { $0.value.hasPrefix(current) }

        case "pick":
            return pickCompletionCandidates(for: Array(words.dropFirst()))

        case "container":
            return containerCompletionCandidates(
                for: Array(words.dropFirst()),
                otherContainers: state.otherContainers,
                allContainers: state.allContainers
            )

        case "mount":
            return mountCompletionCandidates(for: Array(words.dropFirst()))

        case "umount", "unmount":
            return unmountCompletionCandidates(for: Array(words.dropFirst()), mounts: state.mounts)

        case "port":
            return portCompletionCandidates(
                for: Array(words.dropFirst()),
                unforwarded: state.unforwardedPorts,
                forwarded: state.forwardedPorts
            )

        case "power":
            return powerCompletionCandidates(for: Array(words.dropFirst()))

        case "font":
            return fontCompletionCandidates(
                for: Array(words.dropFirst()),
                imported: state.importedFonts,
                allMonospace: state.allMonospaceFonts
            )

        case "tab":
            return tabCompletionCandidates(for: Array(words.dropFirst()), tabs: state.tabs)

        #if DEBUG || SIDELOAD
            case "jit":
                if current.hasPrefix("-") {
                    return helpFlags.filter { $0.value.hasPrefix(current) }
                }
                guard words.count == 2 else { return [] }
                return jitModes.filter { $0.value.hasPrefix(current) }

            case "host" where HostExecution.isAvailable:
                return hostCompletionCandidates(for: Array(words.dropFirst()))
        #endif

        case "caffeinate":
            if current.hasPrefix("-") {
                return helpFlags.filter { $0.value.hasPrefix(current) }
            }
            guard words.count == 2 else { return [] }
            return caffeinateModes.filter { $0.value.hasPrefix(current) }

        case "location":
            if let previous, previous == "--accuracy" || isShortAccuracyOption(previous) {
                return accuracyLevels.filter { $0.value.hasPrefix(current) }
            }
            if current.hasPrefix("--accuracy=") {
                let prefix = String(current.dropFirst("--accuracy=".count))
                return accuracyLevels
                    .filter { $0.value.hasPrefix(prefix) }
                    .map { ("--accuracy=\($0.value)", $0.description) }
            }
            if current.hasPrefix("-a"), !current.hasPrefix("--"), current.count > 2 {
                let prefix = String(current.dropFirst(2))
                return accuracyLevels
                    .filter { $0.value.hasPrefix(prefix) }
                    .map { ("-a\($0.value)", $0.description) }
            }

            func hasShortFlag(_ ch: Character) -> Bool {
                prior.contains { token in
                    guard token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 else { return false }
                    if let aIndex = token.dropFirst().firstIndex(of: "a") {
                        return token[token.index(after: token.startIndex) ... aIndex].contains(ch)
                    }
                    return token.dropFirst().contains(ch)
                }
            }

            let includeShort = current.hasPrefix("-") && !current.hasPrefix("--")
            var flags: [(value: String, description: String)] = []
            for option in locationOptions {
                let long = "--\(option.long)"
                guard !prior.contains(where: { $0 == long || $0.hasPrefix(long + "=") }), !hasShortFlag(option.short) else { continue }
                if includeShort {
                    flags.append(("-\(option.short)", option.description))
                }
                flags.append((long, option.description))
            }
            return flags.filter { $0.value.hasPrefix(current) }

        default:
            return []
        }
    }

    private func handleLocation(
        _ invocation: HostCommandInvocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        let options: LocationOptions
        do {
            options = try Self.parseLocationOptions(arguments)
        } catch let error as Failure {
            try await invocation.standardError.write(Data("swipterm location: \(error.message)\n\(Self.locationUsage)".utf8))
            return 2
        }
        if options.help {
            try await invocation.standardOutput.write(Data(Self.locationUsage.utf8))
            return 0
        }

        do {
            try await location.prepareAccess(accuracy: options.accuracy)
            if options.watch {
                try await streamLocations(invocation, options: options)
            } else {
                let (location, accuracyAuth) = try await location.nextLocation(accuracy: options.accuracy)
                try await Self.writeLocation(location, accuracyAuthorization: accuracyAuth, json: options.json, to: invocation.standardOutput)
            }
            return 0
        } catch let error as LinuxError where error == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch {
            try await invocation.standardError.write(Data("swipterm location: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func parseLocationOptions(_ arguments: ArraySlice<String>) throws -> LocationOptions {
        var options = LocationOptions()
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index = arguments.index(after: index)
            if argument == "--" {
                if index < arguments.endIndex {
                    throw Failure(message: "unexpected argument: \(arguments[index])")
                }
                break
            }
            if argument.hasPrefix("--") {
                if let equals = argument.firstIndex(of: "=") {
                    let flag = argument[..<equals]
                    let value = String(argument[argument.index(after: equals)...])
                    guard flag == "--accuracy" else {
                        throw Failure(message: "unknown option: \(flag)")
                    }
                    guard let accuracy = HostLocation.Accuracy(argument: value) else {
                        throw Failure(message: "invalid accuracy: \(value)")
                    }
                    options.accuracy = accuracy
                    continue
                }
                switch argument {
                case "--watch":
                    options.watch = true
                case "--json":
                    options.json = true
                case "--help":
                    options.help = true
                case "--accuracy":
                    guard index < arguments.endIndex else {
                        throw Failure(message: "missing value for --accuracy")
                    }
                    let value = arguments[index]
                    index = arguments.index(after: index)
                    guard let accuracy = HostLocation.Accuracy(argument: value) else {
                        throw Failure(message: "invalid accuracy: \(value)")
                    }
                    options.accuracy = accuracy
                default:
                    throw Failure(message: "unknown option: \(argument)")
                }
                continue
            }
            if argument.hasPrefix("-"), argument.count > 1 {
                var chars = argument.dropFirst()[...]
                while let flag = chars.popFirst() {
                    switch flag {
                    case "w":
                        options.watch = true
                    case "j":
                        options.json = true
                    case "h":
                        options.help = true
                    case "a":
                        let value: String
                        if !chars.isEmpty {
                            value = String(chars)
                            chars = chars[chars.endIndex...]
                        } else {
                            guard index < arguments.endIndex else {
                                throw Failure(message: "missing value for -a")
                            }
                            value = arguments[index]
                            index = arguments.index(after: index)
                        }
                        guard let accuracy = HostLocation.Accuracy(argument: value) else {
                            throw Failure(message: "invalid accuracy: \(value)")
                        }
                        options.accuracy = accuracy
                    default:
                        throw Failure(message: "unknown option: -\(flag)")
                    }
                }
                continue
            }
            throw Failure(message: "unexpected argument: \(argument)")
        }
        return options
    }

    private static func isShortAccuracyOption(_ token: String) -> Bool {
        guard token.hasPrefix("-"), !token.hasPrefix("--"), token.count >= 2 else { return false }
        let flags = token.dropFirst()
        guard flags.last == "a" else { return false }
        return flags.dropLast().allSatisfy { flag in locationOptions.contains { $0.short == flag && $0.value == nil } }
    }

    private final class StreamLeaseState: @unchecked Sendable {
        private let lock = NSLock()
        private var leaseID: UUID?
        private var terminated = false

        func attach(_ id: UUID) -> Bool {
            lock.withLock {
                guard !terminated else { return false }
                leaseID = id
                return true
            }
        }

        func terminate() -> UUID? {
            lock.withLock {
                terminated = true
                let id = leaseID
                leaseID = nil
                return id
            }
        }
    }

    private func streamLocations(
        _ invocation: HostCommandInvocation,
        options: LocationOptions
    ) async throws {
        let stream = AsyncThrowingStream<(CLLocation, CLAccuracyAuthorization), any Error> { continuation in
            let state = StreamLeaseState()
            continuation.onTermination = { _ in
                if let leaseID = state.terminate() {
                    Task { @MainActor in
                        location.removeLease(leaseID)
                    }
                }
            }
            Task { @MainActor in
                let leaseID = location.addLease(accuracy: options.accuracy) { result in
                    switch result {
                    case let .success(value):
                        continuation.yield(value)
                    case let .failure(error):
                        continuation.finish(throwing: error)
                    }
                }
                if !state.attach(leaseID) {
                    location.removeLease(leaseID)
                }
            }
        }
        for try await (location, accuracyAuth) in stream {
            try Task.checkCancellation()
            try await Self.writeLocation(location, accuracyAuthorization: accuracyAuth, json: options.json, to: invocation.standardOutput)
        }
    }

    private static func writeLocation(
        _ location: CLLocation,
        accuracyAuthorization: CLAccuracyAuthorization,
        json: Bool,
        to output: LinuxPipeWriter
    ) async throws {
        let line: Data
        if json {
            let hasVertical = location.verticalAccuracy >= 0
            let hasSpeed = location.speed >= 0
            let hasSpeedAccuracy = location.speedAccuracy >= 0
            let hasCourse = location.course >= 0
            let hasCourseAccuracy = location.courseAccuracy >= 0
            let payload = LocationPayload(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                horizontalAccuracy: location.horizontalAccuracy,
                altitude: hasVertical ? location.altitude : nil,
                verticalAccuracy: hasVertical ? location.verticalAccuracy : nil,
                speed: hasSpeed ? location.speed : nil,
                speedAccuracy: hasSpeedAccuracy ? location.speedAccuracy : nil,
                course: hasCourse ? location.course : nil,
                courseAccuracy: hasCourseAccuracy ? location.courseAccuracy : nil,
                floor: location.floor?.level,
                accuracyAuthorization: accuracyAuthorization == .fullAccuracy ? "full" : "reduced",
                timestamp: location.timestamp.ISO8601Format()
            )
            let encoder = JSONEncoder()
            var encoded = try encoder.encode(payload)
            encoded.append(0x0A)
            line = encoded
        } else {
            var parts = [
                String(format: "%.6f,%.6f", location.coordinate.latitude, location.coordinate.longitude),
                String(format: "±%.1fm", location.horizontalAccuracy),
            ]
            if location.verticalAccuracy >= 0 {
                parts.append(String(format: "alt %.1fm", location.altitude))
            }
            if accuracyAuthorization != .fullAccuracy {
                parts.append("(reduced)")
            }
            line = Data((parts.joined(separator: " ") + "\n").utf8)
        }
        try await output.write(line)
    }
}
