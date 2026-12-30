import Darwin
import Foundation
import MiaiCoreML
import MiaiReplay

private func errorLine(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

private struct Options {
    var positional: [String] = []
    var hardware: MiaiHardware?
    var eastOnly = false
    var viewer: Int?

    init(_ arguments: [String]) {
        var it = arguments.makeIterator()
        while let argument = it.next() {
            switch argument {
            case "--hardware":
                guard hardware == nil, let value = it.next(), let value = MiaiHardware(rawValue: value)
                else { MiaiTool.help() }
                hardware = value
            case "--viewer":
                guard viewer == nil, let raw = it.next(), let seat = Int(raw), (0...3).contains(seat)
                else { MiaiTool.help() }
                viewer = seat
            case "--east-only":
                guard !eastOnly else { MiaiTool.help() }
                eastOnly = true
            default:
                guard !argument.hasPrefix("--") else { MiaiTool.help() }
                positional.append(argument)
            }
        }
    }
}

/// Observe stop requests before creating the task. Wait for its defers to finish
/// before returning the conventional shell status for an interrupted operation.
private final class StopRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Int32?
    private var task: Task<Void, Error>?

    func request(_ number: Int32) {
        let job = lock.withLock {
            if first == nil { first = number }
            return task
        }
        job?.cancel()
    }

    func bind(_ job: Task<Void, Error>) {
        let stopped = lock.withLock {
            task = job
            return first != nil
        }
        if stopped { job.cancel() }
    }

    var code: Int32? { lock.withLock { first.map { 128 + $0 } } }
}

@main
struct MiaiTool {
    static let usage = """
    miai list
    miai refresh [signed-catalog-folder]
    miai preferences [--hardware H]
    miai install <model-id> [local-folder]
    miai review <model-id> <recording.mjai.jsonl> [A|B|C|H] [--east-only] [--viewer 0...3] [--hardware H]
    miai remove <model-id>
    H = all, cpuOnly, cpuAndGPU. Each model uses one FP32 archive.
    Override the private storage directory with MIAI_MODELS_DIR.
    """

    static func help() -> Never {
        errorLine(usage)
        exit(2)
    }

    static func main() async {
        let stop = StopRequest()
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { stop.request(number) }
            source.resume()
            return source
        }
        let job = Task { try await run() }
        stop.bind(job)
        let result = await job.result
        signals.forEach { $0.cancel() }
        if let code = stop.code {
            errorLine("Interrupted")
            exit(code)
        }
        if case .failure(let error) = result {
            errorLine(error.localizedDescription)
            exit(1)
        }
    }

    static func run() async throws {
        try Task.checkCancellation()
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first, command != "--help" else { print(usage); return }
        let options = Options(Array(arguments.dropFirst()))
        guard options.viewer == nil || command == "review" else { help() }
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
            for id in store.unlistedModelIDs { print(id, "damaged (unlisted)") }
            return
        }
        if command == "refresh", args.count <= 1,
           options.hardware == nil, !options.eastOnly {
            let local = args.first.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let value = try await store.refreshCatalog(from: local)
            print("revision", value.revision, "assets", value.models.count)
            return
        }
        if command == "preferences", args.isEmpty, !options.eastOnly {
            if let hardware = options.hardware,
               let backup = try store.savePreferences(.init(hardware: hardware)) {
                errorLine("Previous settings preserved at " + backup.path)
            }
            print(try store.preferences().hardware.rawValue)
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
            if store.cachedCatalog == nil {
                try await store.refreshCatalog(from: directory)
            }
            let item = try store.resolve(modelID: modelID)
            let installed = try await store.install(item, from: directory) { phase in
                if case .downloading(let n, let limit) = phase, n != 0, n != limit { return }
                errorLine(String(describing: phase))
            }
            print(installed.id, installed.version)
        case "remove" where args.count == 1:
            let backup: URL?
            if store.unlistedModelIDs.contains(modelID) {
                backup = try store.removeLocal(modelID: modelID)
            } else {
                backup = try store.remove(store.resolve(modelID: modelID))
            }
            if let backup { errorLine("Unrecognized files preserved at " + backup.path) }
            print(modelID, "notInstalled")
        case "review" where (2...3).contains(args.count):
            let bot = args.dropFirst(2).first.flatMap(MiaiProfile.init(rawValue:))
            guard args.count == 2 || bot != nil else { help() }
            let value = options.hardware.map { MiaiPreferences(hardware: $0) }
            let model = try store.open(modelID: modelID, preferences: value)
            let file = URL(fileURLWithPath: args[1])
            let result = try MiaiReplay.review(Data(contentsOf: file), model: model,
                                               profile: bot, eastOnly: options.eastOnly ? true : nil, viewer: options.viewer)
            errorLine("\(model.descriptor.id) configured=\(model.configuredHardware.rawValue) " +
                      "fallback=\(model.fellBackToCPU)")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(try encoder.encode(result))
            print()
        default: help()
        }
    }
}
