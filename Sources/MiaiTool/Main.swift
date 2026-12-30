import Darwin
import Foundation
import MiaiCoreML
import MiaiReplay

private func errorLine(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

private struct Options {
    var positional: [String] = []
    var precision: MiaiPrecision?
    var hardware: MiaiHardware?
    var eastOnly = false

    init(_ arguments: [String]) {
        var it = arguments.makeIterator()
        while let argument = it.next() {
            switch argument {
            case "--precision":
                guard precision == nil, let value = it.next(), let value = MiaiPrecision(rawValue: value)
                else { MiaiTool.help() }
                precision = value
            case "--hardware":
                guard hardware == nil, let value = it.next(), let value = MiaiHardware(rawValue: value)
                else { MiaiTool.help() }
                hardware = value
            case "--east-only":
                guard !eastOnly else { MiaiTool.help() }
                eastOnly = true
            default:
                guard !argument.hasPrefix("--") else { MiaiTool.help() }
                positional.append(argument)
            }
        }
    }

    func applying(to value: MiaiPreferences) -> MiaiPreferences {
        .init(precision: precision ?? value.precision, hardware: hardware ?? value.hardware)
    }
}

@main
struct MiaiTool {
    static let usage = """
    miai list
    miai refresh [signed-catalog-folder]
    miai preferences [--precision P] [--hardware H]
    miai install <model-id> [local-folder] [--precision P]
    miai review <model-id> <recording.mjai.jsonl> [A|B|C|H] [--east-only] [--precision P] [--hardware H]
    miai remove <model-id> [--precision P]
    P = automatic, fp32, mixed. H = all, cpuOnly, cpuAndGPU, cpuAndNeuralEngine.
    Override the private storage directory with MIAI_MODELS_DIR.
    """

    static func help() -> Never {
        errorLine(usage)
        exit(2)
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            guard let command = arguments.first, command != "--help" else { print(usage); return }
            let options = Options(Array(arguments.dropFirst()))
            let args = options.positional
            let root = ProcessInfo.processInfo.environment["MIAI_MODELS_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
            let store = try MiaiModelStore(directory: root)
            if arguments == ["list"] {
                for item in store.downloads {
                    print(item.modelID, item.precision.rawValue, item.version,
                          item.byteCount, store.status(item))
                }
                return
            }
            if command == "refresh", args.count <= 1, options.precision == nil,
               options.hardware == nil, !options.eastOnly {
                let local = args.first.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let value = try await store.refreshCatalog(from: local)
                print("revision", value.revision, "assets", value.models.count)
                return
            }
            if command == "preferences", args.isEmpty, !options.eastOnly {
                let value = try options.applying(to: store.preferences())
                if options.hardware != nil || options.precision != nil { try store.savePreferences(value) }
                print(value.precision.rawValue, value.hardware.rawValue)
                return
            }
            guard let modelID = args.first,
                  command == "review" || (!options.eastOnly && options.hardware == nil) else { help() }
            switch command {
            case "install" where args.count == 1 || args.count == 2:
                let directory: URL?
                if args.count == 1 {
                    directory = nil
                } else if args[1].contains("://") {
                    guard let url = URL(string: args[1]) else { throw MiaiError.invalidURL }
                    directory = url
                } else {
                    directory = URL(fileURLWithPath: args[1], isDirectory: true)
                }
                let transfer = Task {
                    if store.cachedCatalog == nil {
                        try await store.refreshCatalog(from: directory)
                    }
                    let item = try store.resolve(modelID: modelID, precision: options.precision)
                    return try await store.install(item, from: directory) { phase in
                        if case .downloading(let n, let limit) = phase, n != 0, n != limit { return }
                        errorLine(String(describing: phase))
                    }
                }
                let signals = [SIGINT, SIGTERM].map { number in
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                    source.setEventHandler { transfer.cancel() }
                    source.resume()
                    return source
                }
                defer { signals.forEach { $0.cancel() } }
                let installed = try await transfer.value
                print(installed.id, installed.version)
            case "remove" where args.count == 1:
                let item = try store.resolve(modelID: modelID, precision: options.precision)
                try store.remove(item)
                print(item.id, store.status(item))
            case "review" where (2...3).contains(args.count):
                let bot = args.dropFirst(2).first.flatMap(MiaiProfile.init(rawValue:))
                guard args.count == 2 || bot != nil else { help() }
                let value = try options.applying(to: store.preferences())
                let model = try store.open(modelID: modelID, preferences: value)
                let file = URL(fileURLWithPath: args[1])
                let result = try MiaiReplay.review(Data(contentsOf: file), model: model,
                                                   profile: bot, eastOnly: options.eastOnly)
                errorLine("\(model.descriptor.id) configured=\(model.configuredHardware.rawValue) " +
                          "fallback=\(model.fellBackToCPU)")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                FileHandle.standardOutput.write(try encoder.encode(result))
                print()
            default: help()
            }
        } catch {
            errorLine(error.localizedDescription)
            exit(1)
        }
    }
}
