#!/usr/bin/env python3
"""Systematic predicate mutations and explicit state transitions in the Swift API."""
from engine import ROOT, Mutation, arguments, edit, execute, swift_copy, swift_test, swift_baseline
import re
from mutantkit import supplement

FLIP = {"==": "!=", "!=": "==", ">=": "<", "<=": ">", "<": ">=", ">": "<=",
        "&&": "||", "||": "&&", "!": ""}
TOKENS = re.compile(r"(?<=\s)(?:==|!=|>=|<=|&&|\|\||<|>)(?=\s)|(?<![=!<>&|\w])!(?=[a-zA-Z(])")


def operators(path, category, select, skip=()):
    for n, line in enumerate((ROOT/path).read_text().splitlines(), 1):
        if n in skip or line.lstrip().startswith("//"):
            continue
        for match in TOKENS.finditer(line):
            test = select(n)
            if not test:
                continue
            name = path.split("/")[-1].split(".")[0]
            yield Mutation(f"{name}-{n:03d}-{match.start()+1:03d}", category, path, n, match.start()+1,
                           match.group(), FLIP[match.group()], test)


def store_test(n):
    if n == 34: return "CatalogTests.testRecheckDirectory"
    if 158 <= n <= 160: return "CatalogTests.testCacheDoesNot"
    if 75 <= n <= 82 or n in (188, 299): return "ModelInfoTests.testRename"
    if n in (67, 70): return "EngineTests.testModelLookup"
    if n == 407: return "InstallationTests.testRetiring|InstallationTests.testDelisted"
    if n < 67 or 103 <= n <= 129 or n >= 430:
        return "ProtocolTests.testSignedReceipts|ProtocolTests.testInterrupted"
    if n in (140,141,147,148,151,217,218): return "CatalogTests|ProtocolTests.testLayouts"
    if 200 <= n <= 207 or n == 382: return "InstallationTests.testDelisted|InstallationTests.testForged"
    if n in (282,300,303): return "InstallationTests.testReuses"
    if n in (338,340): return "InstallationTests.testChangedCatalog|InstallationTests.testVerifiedReceipt"
    if 370 <= n <= 375: return "InstallationTests.testRetiring|InstallationTests.testVerifiedReceipt"
    return "EngineTests.testModelLookup"


def transfer_test(n):
    if n in (32, 34): return None  # URLSession delegate, tested over a real loopback connection
    if n >= 128: return "ProtocolTests.testRedirect"
    if n > 65: return "ArchiveTests"
    return "InstallationTests.testChangedCatalog"


def basic():
    root = "Sources/MiaiCoreML/"
    yield from operators(root+"ModelInfo.swift", "metadata", lambda n: "ModelInfoTests.testSignedNames")
    yield from operators(root+"Catalog.swift", "layout", lambda n: "ProtocolTests.testLayouts")
    yield from operators(root+"Preferences.swift", "preferences", lambda n: "CatalogTests.testAllPreferences")
    yield from operators(root+"SignedCatalog.swift", "catalog", lambda n: "CatalogTests|ProtocolTests")
    yield from operators(root+"Store.swift", "store", store_test)
    yield from operators(root+"Transport.swift", "host", lambda n:
                         "ProtocolTests.testRedirect|CatalogTests.testUntrusted" if 46 <= n <= 53 else None)
    yield from operators(root+"Transfer.swift", "integrity", transfer_test)
    yield from operators(root+"Model.swift", "engine", lambda n: "EngineTests.testContract")
    recording = "Sources/MiaiReplay/Recording.swift"
    lines = (ROOT/recording).read_text().splitlines()
    yield from operators(recording, "recording", lambda n:
                         "EventTests.testReviewTemporary|EventTests.testRejectMisplaced|EventTests.testBoundariesStored"
                         if re.search(r"temporary|TemporaryLength", lines[n - 1])
                         else "ReplayTests.testNormalize|ReplayTests.testReject|EventTests.testBoundaries")
    yield from operators("Sources/MiaiReplay/Replay.swift", "replay", lambda n: "EventTests.testReview|EventTests.testBoundaries")
    yield from operators("Sources/MiaiDownloads/DownloadState.swift", "settings", lambda n: "SettingsTests")


def transitions():
    yield edit("Sources/MiaiDownloads/MiaiModelSettings.swift", "settings", "settings-locale",
               "locale: locale, bundle: .atURL", 'locale: Locale(identifier: "en"), bundle: .atURL',
               "SettingsTests.testViewLocale")
    for key, before, after in [
        ("flag", "tooLarge = true", "tooLarge = false"),
        ("reason", "if exceeded { throw MiaiError.sizeMismatch }", "if exceeded { throw CancellationError() }"),
        ("stop", "downloadTask.cancel()", "_ = downloadTask"),
        ("count", "received: written, total: limit", "received: 0, total: limit"),
    ]:
        yield edit("Sources/MiaiCoreML/Transfer.swift", "download", "delegate-"+key,
                   before, after, "ProtocolTests.testRedirect")

    core = "Sources/MiaiCoreML/"
    contract = "EngineTests.testContract"
    history = "HistoryTests"
    fallback = "EngineTests.testContractFallback"
    cancel = "EngineTests.testContractCancellation"
    prefs = "CatalogTests.testAllPreferences"
    lookup = "EngineTests.testModelLookup"
    protocol = "ProtocolTests.testSignedReceipts"
    change = "InstallationTests.testChangedCatalog"
    damaged = "InstallationTests.testVerifiedReceipt"
    retired = "InstallationTests.testRetiring"
    delisted = "InstallationTests.testDelisted"
    updates = "UpdateTests"
    review = "EventTests.testReview"
    boundaries = "EventTests.testBoundaries|ReplayTests.testNormalize"
    data = "ProtocolTests.testReadBoth"
    settings = "SettingsTests"
    for file, group, probes in (
        (core+"Preferences.swift", "choice", [
            ("precision", "CatalogTests.testSignedButMalformed", "case fp32", "case fp32, fp64"),
            ("all", prefs, "case .all: return .all", "case .all: return .cpuOnly"),
            ("cpu", prefs, "case .cpuOnly: return .cpuOnly", "case .cpuOnly: return .all"),
            ("gpu", prefs, "case .cpuAndGPU: return .cpuAndGPU", "case .cpuAndGPU: return .cpuOnly"),
            ("default", "CatalogTests.testOfflineFirst", "hardware: MiaiHardware = .all", "hardware: MiaiHardware = .cpuOnly"),
            ("save", prefs, "self.hardware = hardware", "self.hardware = .all"),
            ("preserve", prefs, "preserved = backup", "preserved = nil"),
            ("lock", prefs, "exclusive: true", "exclusive: false"),
            ("read", prefs, "return try JSONDecoder().decode(MiaiPreferences.self, from: Data(contentsOf: preferencesURL))",
             "return .init()"),
        ]),
        (core+"Model.swift", "memory", [
            ("reset", history, "            cursor = 0", "            cursor += 0"),
            ("clear", history, "UInt8.self, repeating: 0", "UInt8.self, repeating: 1"),
            ("advance", history, "legal, commit: true", "legal, commit: false"),
            ("probe", history, "legal, commit: false", "legal, commit: true"),
            ("position", history, "NSNumber(value: cursor)", "NSNumber(value: cursor + 1)"),
            ("slot", history, "cursor % 127", "cursor % 126"),
            ("rows", history, "0..<(12 * variant.keys * 2)", "0..<(11 * variant.keys * 2)"),
            ("offset", history, "row * 127 + slot", "row * 126 + slot"),
            ("width", history, "64 * MemoryLayout<Float>.stride", "63 * MemoryLayout<Float>.stride"),
            ("source", history, "let src = row * width", "let src = 0"),
            ("copy", history, "if commit {", "if !commit {"),
            ("increment", history, "cursor += 1", "cursor += 2"),
            ("input", history, "ids.withUnsafeBytes { raw.copyMemory(from: $0) }",
             "ids.withUnsafeBytes { raw.copyMemory(from: $0) }; raw[4] = 1"),
            ("mask", history, "floats[i] = Float(legal[i])", "floats[i] = 1"),
            ("frame", history, "lock.withLock { cursor }", "lock.withLock { cursor + 1 }"),
        ]),
        (core+"Model.swift", "hardware", [
            ("override", "InstallationTests.testReuses", "config.computeUnits = hardware.computeUnits", "config.computeUnits = .cpuOnly"),
            ("requested", fallback, "self.requestedHardware = hardware", "self.requestedHardware = .cpuOnly"),
            ("initial", fallback, "self.configuration = hardware", "self.configuration = .cpuOnly"),
            ("load", contract, "model = try loader(compiled, hardware)", "model = try loader(compiled, .cpuOnly)"),
            ("retry", contract, "model = try loader(compiled, .cpuOnly)", "model = try loader(compiled, hardware)"),
            ("strict", cancel, "allowFallback ? reloadCPU : nil", "reloadCPU"),
            ("load-strict", "SessionTests.testLoad", "guard allowFallback, hardware", "guard true, hardware"),
            ("cancelled", cancel, "error is CancellationError ||", "false ||"),
            ("url-cancel", cancel, "(error as? URLError)?.code == .cancelled", "false"),
            ("user-cancel", cancel, "(error as? CocoaError)?.code == .userCancelled", "false"),
            ("pre-load", cancel, "try Task.checkCancellation()\n        self.descriptor", "self.descriptor"),
            ("post-load", cancel, "try Task.checkCancellation()\n        try validate(model)", "try validate(model)"),
            ("before-retry", cancel, "try Task.checkCancellation()\n        if error", "if error"),
            ("before-step", cancel, "try Task.checkCancellation()\n        do {", "do {"),
            ("before-replace", cancel, "try Task.checkCancellation()\n            try validate(replacement)",
             "try validate(replacement)"),
            ("after-replace", cancel, "try Task.checkCancellation()\n            configuration", "configuration"),
            ("before-commit", cancel, "try Task.checkCancellation()\n        if commit", "if commit"),
            ("status", fallback, "configuration = .cpuOnly\n            model = replacement",
             "configuration = .all\n            model = replacement"),
            ("keep-cpu", fallback, "model = replacement", "_ = replacement"),
            ("repeat", fallback, "read(predict(replacement, input))", "read(predict(model, input))"),
        ]),
        (core+"Model.swift", "output", [
            ("encoding", contract, '"riichi-\\(variant.players)p-2612"', '"unknown"'),
            ("negative", contract, "prediction.policy[$0] >= 0", "true"),
            ("mask", contract, "legal[$0] != 0 || prediction.policy[$0] == 0", "true"),
            ("outcome", contract, "distributions(prediction.endings, width: 32, masked: true)", "true"),
            ("danger", contract, "distributions(prediction.danger, width: 7)", "true"),
            ("value", contract, "distributions(prediction.values, width: 64)", "true"),
            ("temperature", contract, "prediction.temperature > 0", "true"),
            ("finite", contract, "floats.allSatisfy(\\.isFinite)", "true"),
            ("stride", contract, "if !isContiguous {", "if false {"),
            ("token", contract, "$0 >= -1 && $0 < variant.vocabulary", "$0 >= -2 && $0 < variant.vocabulary"),
            ("legal", contract, "legal.allSatisfy({ $0 <= 1 })", "true"),
        ]),
(core+"Store.swift", "storage", [
            ("directory-link", "CatalogTests.testRecheckDirectory", "guard lstat(url.path, &info)",
             "guard lstat(url.resolvingSymlinksInPath().path, &info)"),
            ("status-smoke", protocol, "try model.smokeTest()\n    }", "_ = model\n    }"),
            ("hash", protocol, "guard try Self.inventory(folder) == files else", "guard !files.isEmpty else"),
            ("same-id", retired, "if installed.sameAsset(as: item)", "if installed.id == item.id"),
            ("receipt-name", "ModelInfoTests.testRename", "Receipt(download: original,", "Receipt(download: saved.download,"),
            ("label", "ModelInfoTests.testRename", "authenticated ? item : installed", "authenticated ? installed : item"),
            ("listing-not-local", "ModelInfoTests.testRename", "available: item.version), installed)", "available: item.version), item)"),
            ("loaded", "ModelInfoTests.testRename", "info.download.sameAsset(as: item) ? item : info.download", "item"),
            ("loaded-rename", "ModelInfoTests.testRename", "info.download.sameAsset(as: item) ? item : info.download", "info.download"),
            ("redownload", "ModelInfoTests.testRename", "if !redownload, let saved", "if let saved"),
            ("update-order", retired, "installed: installed.version, available: item.version",
             "installed: item.version, available: installed.version"),
            ("open-device", "InstallationTests.testReuses", "hardware: preference.hardware", "hardware: .all"),
            ("verify-before-open", lookup, "try info.check(in: current)\n        let network", "let network", 1),
            ("reload-integrity", lookup, "try info.check(in: current)\n            return try MiaiModel.load",
             "return try MiaiModel.load"),
            ("reload-version", updates, "guard try receipt(item).download.sameAsset(as: info.download)", "guard true"),
            ("before-download", "InstallationTests.testForged", "verified.catalog.models.contains(item)", "true"),
            ("cache-version", updates, "let saved = try? receipt(item), saved.download.sameAsset(as: item),",
             "let saved = try? receipt(item), saved.download.id == item.id,"),
            ("damaged-cache", damaged, "(try? checkInstallation(saved, in: current)) != nil", "true"),
            ("recheck", change, "guard currentCatalog()?.catalog.models.contains(item) == true else { throw MiaiError.catalogChanged }",
             "guard true else { throw MiaiError.catalogChanged }", 1),
            ("validation", updates, "try MiaiModel(compiled: network, descriptor: item, hardware: .cpuOnly).smokeTest()",
             "_ = network"),
            ("receipt", updates, "Receipt(download: item, source: verified.source, files: Receipt.inventory(staged))",
             'Receipt(download: item, source: verified.source, files: ["unused":"wrong"])'),
            ("rollback", updates, "renameDirectory(staged, current, swap: replacing)",
             "renameDirectory(staged, current, swap: false)"),
            ("preserve", damaged, "let preserve = replacing && needsPreservation(current, id: item.id)",
             "let preserve = false"),
            ("remove-save", delisted, "if needsPreservation(current, id: id) {", "if false {"),
            ("remove", retired, 'try renameDirectory(current, work.appendingPathComponent("retired"), swap: false)',
             '_ = current'),
            ("unlisted", delisted, 'String(name.dropLast(5))', 'String(name.dropLast(4))'),
            ("marker", change, "Data(item.id.utf8).write(to: folder", 'Data("bad".utf8).write(to: folder'),
            ("install-cleanup", change, "defer { try? fs.removeItem(at: work) }", "_ = work", 0),
            ("remove-cleanup", updates, "defer { try? fs.removeItem(at: work) }", "_ = work", 1),
            ("cleanup", "ProtocolTests.testInterrupted", "try cleanInterrupted(parent)", "_ = parent", 1),
            ("cleanup-ownership", "ProtocolTests.testInterrupted", "guard (try? requireOwned(url, id: name)) != nil else",
             "guard true else"),
            ("cleanup-foreign", "ProtocolTests.testInterrupted", "if try containsForeignFiles(url, parent: parent)",
             "if false"),
            ("same-table", "CatalogTests.testSignedButMalformed|ProtocolTests.testLayouts",
             "item.modelID == prior.modelID, item.variant == prior.variant", "item.modelID == prior.modelID"),
            ("case", "ProtocolTests.testLayouts", "item.modelID.lowercased() == prior.modelID.lowercased()",
             "item.modelID == prior.modelID"),
            ("revision", "CatalogTests.testRejectsRollback", "source.payload == old.source.payload", "true"),
            ("link", "CatalogTests.testCacheDoesNot", "lstat(cacheURL.path, &entry)", "fstatat(AT_FDCWD, cacheURL.path, &entry, 0)"),
            ("empty-folder", protocol, 'files[prefix] = "directory"', '_ = prefix'),
            ("cache-history", protocol, "var options = localReceipts().map(\\.source)", "var options = [SignedCatalog]()"),
            ("persist", "CatalogTests.testNewCompatible", "try JSONEncoder().encode(source).write(to: cacheURL, options: .atomic)",
             "_ = source"),
        ]),
        (core+"ModelInfo.swift", "identity", [
            ("id", "ModelInfoTests.testSignedNames", "var id: String { modelID }", "var id: String { displayName }"),
            ("name", "ModelInfoTests.testSignedNames", 'displayName ?? "Miai \\(modelID)"', 'modelID'),
            ("version", "ModelInfoTests.testSignedNames", 'title: String { "\\(displayName) · \\(version)" }',
             'title: String { displayName }'),
            ("source", "ModelInfoTests.testSignedNames", 'source: source ?? MiaiSource', 'source: MiaiSource'),
            ("table", "ModelInfoTests.testSignedNames", 'players: variant.players', 'players: 3'),
            ("origin", "ModelInfoTests.testSignedNames", '["github.com", "riichi.miai.moe"].contains(host)', '!host.isEmpty'),
            ("label", "ModelInfoTests.testSignedNames", '(1...96).contains(value.count)', '(0...256).contains(value.count)'),
            ("asset-name", "ModelInfoTests.testSignedNames", "asset.displayName = other.displayName", "asset.displayName = nil"),
            ("asset-origin", "ModelInfoTests.testSignedNames", "asset.source = other.source", "asset.source = nil"),
            ("asset-players", "ModelInfoTests.testSignedNames", "asset.players = other.players", "asset.players = nil"),
        ]),
        (core+"SignedCatalog.swift", "catalog", [
            ("metadata", "ModelInfoTests.testSignedNames", "try model.validateMetadata(revision: revision)", "_ = model"),
            ("major", "CatalogTests.testSignedButMalformed", "guard info.schema == 1 else", "guard info.schema > 0 else"),
            ("min-sdk", "CatalogTests.testSignedButMalformed", "Self.versionParts(minSDK)", "Self.versionParts(Self.sdkVersion)"),
            ("contract", "CatalogTests.testSignedButMalformed", "$0.contract == 1", "$0.contract <= 2"),
            ("no-models", "CatalogTests.testSignedButMalformed", "(1...256).contains(models.count)", "(0...256).contains(models.count)"),
            ("signature", "CatalogTests.testTamper", "verifier.isValidSignature(signature, for: payload)", "signature.count == 64"),
            ("filename", data, '"v1.sig"), limit: 128', '"other.sig"), limit: 128'),
            ("local-fallback", data, 'appendingPathComponent("catalog.json")', 'appendingPathComponent("unknown.json")'),
            ("union", protocol, "return available + localReceipts()", "return [] + localReceipts()"),
            ("layout", "ProtocolTests.testLayouts", "model.sha256, model.checkpointSHA256", "model.sha256, model.sha256"),
            ("version", "ProtocolTests.testLayouts", 'model.version.range(of: #"\\A[1-9][0-9]{0,11}\\z"#',
             'model.version.range(of: #"\\A[0-9]{1,12}\\z"#'),
        ]),
        (core+"Transfer.swift", "content", [
            ("digest", updates, "guard try Self.digest(file) == sha256 else", "guard true else"),
            ("byte", "ArchiveTests", "try handle.write(contentsOf: data)", "try handle.write(contentsOf: data.dropLast())"),
            ("files", "ArchiveTests", "guard files.isEmpty, directories.isEmpty", "guard directories.isEmpty"),
            ("bytes", "ArchiveTests", "size == count, size > 0", "size == count, size >= 0"),
        ]),
        ("Sources/MiaiReplay/Recording.swift", "record", [
            ("temporary", "EventTests.testReviewTemporary", "return temporary", "return false"),
            ("malformed", "EventTests.testRejectMisplaced", "guard let temporary = boolean(flag) else { throw invalid }",
             "let temporary = boolean(flag) ?? true"),
            ("missing", "EventTests.testRejectMisplaced", 'else if event["__nakiTemporaryLength"] != nil', "else if false"),
            ("viewer", boundaries, "event[\"id\"] == nil ? assignedSeat", 'event["id"] == nil ? 0'),
            ("assigned", boundaries, "assignedSeat == nil || assignedSeat == id", "true"),
            ("line", boundaries, "line += 1", "line += 2"),
            ("north", boundaries, 'kind = "kita"', 'kind = "nukidora"'),
            ("north-tile", boundaries, 'event["pai"] = "N"', 'event["pai"] = "S"'),
            ("mask", boundaries, 'event["pai"] = "?"', 'event["pai"] = "3p"'),
            ("hands", boundaries, 'event["tehais"] = privateHands', '_ = privateHands'),
            ("dealer", boundaries, "firstDraw = restoring ? nil : dealer", "firstDraw = nil"),
            ("restored-draw", boundaries, "firstDraw = restoring ? nil : dealer", "firstDraw = dealer"),
            ("restored-line", boundaries, "pending.remove(i + 1)", "pending.remove(i)"),
            ("restored-end", boundaries, "reader.finished, pending.isEmpty", "reader.finished"),
            ("restored-mark", boundaries, "guard marked else", "guard marked || restoring else"),
            ("restored-prefix", boundaries, "restoringPrefix = restoring", "restoringPrefix = true"),
            ("restored-kind", boundaries, '"dora", "tsumo"].contains(kind)', '"dora", "tsumo", "dahai"].contains(kind)'),
            ("restored-size", boundaries, "(1...13).contains(hands[id].count)", "(0...14).contains(hands[id].count)"),
            ("private", boundaries, "guard dealer != viewer,", "guard true,"),
            ("implicit", boundaries, 'type: "tsumo",\n                            json:', 'type: "dahai",\n                            json:'),
            ("turn", boundaries, "firstDraw = nil", "firstDraw = dealer"),
            ("target", boundaries, "losingSeat = target", "losingSeat = nil"),
            ("winner", boundaries, "winners[actor] = value", "_ = value"),
            ("terminal", boundaries, 'terminal = kind', 'terminal = nil'),
            ("next", review, "terminal = nil", "terminal = terminal.map { $0 }"),
            ("debit", boundaries, "acceptedRiichi.removeAll()", "_ = acceptedRiichi"),
            ("count", boundaries, "hands += 1", "hands += 0"),
            ("end", boundaries, "finished = true", "finished = false"),
            ("partial", boundaries, "guard round, activity", "guard round"),
        ]),
        ("Sources/MiaiReplay/Replay.swift", "replay", [
            ("host", boundaries, "viewer: viewer, restoredLines: restoredLines", "viewer: viewer, restoredLines: []"),
            ("host-seat", boundaries, "viewer: viewer, restoredLines: restoredLines", "viewer: nil, restoredLines: restoredLines"),
            ("profile", review, "bot.rawValue)", 'MiaiProfile.a.rawValue)'),
            ("wind", review, "eastOnly ? 1 : 0", "0"),
            ("default-h", review, "variant == .fourPlayerH ? .h : .a", "variant == .fourPlayerH ? .a : .a"),
            ("seat", review, "assignedSeat: seat", "assignedSeat: nil"),
            ("clear", review, "session.reset()", "_ = session"),
            ("advance", review, "try session.advance(", "try session.probe("),
            ("hand", review, "hands += 1", "hands += 2"),
            ("frame", review, "frames += 1", "frames += 0"),
            ("failed", review, "failed = true", "failed = false"),
            ("trace", review, "onFrame?(event.line, frame.prediction)", "onFrame?(event.line + 1, frame.prediction)", 0),
            ("index", review, "MiaiDecision(line: event.line", "MiaiDecision(line: event.line + 1"),
            ("legal", review, "legalCount: mask.filter { $0 == 1 }.count", "legalCount: 1"),
            ("probability", review, "probability: policy[id]", "probability: 0"),
            ("rank", review, "options.prefix(count)", "options.prefix(1)"),
            ("observer", review, "try onFrame?(event.line, frame.prediction)", "_ = onFrame", 1),
            ("viewer", review, "players: model.variant.players, viewer: viewer", "players: model.variant.players, viewer: nil"),
            ("top", review, "eastOnly: eastOnly, topK: topK", "eastOnly: eastOnly, topK: 1"),
            ("report", review, "decisions.append(decision)", "_ = decision"),
            ("recorded", review, "recording.eastOnly ?? eastOnly ?? false", "eastOnly ?? false"),
            ("legacy", review, "recording.eastOnly ?? eastOnly ?? false", "recording.eastOnly ?? true"),
            ("device", review, "requestedHardware: model.requestedHardware", "requestedHardware: .cpuAndGPU"),
            ("configured", review, "configuredHardware: model.configuredHardware", "configuredHardware: .cpuAndGPU"),
            ("identity", review, "model: model.descriptor.info", 'model: MiaiModelInfo(modelID: "a", displayName: "b", version: "other", players: 3, source: model.descriptor.info.source)'),
        ]),
        ("Sources/MiaiDownloads/DownloadState.swift", "settings", [
            ("error-reason", "SettingsTests.testInvalidPreferences", "throw MiaiError.unreadablePreferences",
             "throw MiaiError.notInstalled"),
            ("repairable", "SettingsTests.testPreferenceRepair", "canRepairPreferences = error is DecodingError",
             "canRepairPreferences = true"),
            ("already-repaired", "SettingsTests.testInvalidPreferences", "guard canRepairPreferences else", "guard true else"),
            ("recovered-value", "SettingsTests.testPreferenceRepair", "preferences = repaired.value", "preferences = .init()"),
            ("recovered-file", "SettingsTests.testInvalidPreferences", "preserved = repaired.backup", "preserved = nil"),
            ("recovered-state", "SettingsTests.testInvalidPreferences", "preserved = repaired.backup\n            settingsFailed = false",
             "preserved = repaired.backup\n            settingsFailed = true"),
            ("restored", "SettingsTests.testInvalidPreferences", "canRepairPreferences = false\n            problem = nil\n        } catch { problem",
             "canRepairPreferences = true\n            problem = nil\n        } catch { problem"),
            ("cached", settings, "let latest = store.downloads", "let latest = [MiaiDownload]()"),
            ("listing", settings, "listed = Set(store.cachedCatalog?.models.map(\\.modelID) ?? [])", "listed = []"),
            ("load", settings, "preferences = try store.preferences()", "preferences = .init()"),
            ("corrupt", settings, "settingsFailed = true", "settingsFailed = false"),
            ("preserved", settings, "preserved = try store.savePreferences(next)", "_ = try store.savePreferences(next)"),
            ("change", settings, "preserved = try store.savePreferences(next)", "preserved = nil"),
            ("failed", settings, "refreshFailed = true", "refreshFailed = false"),
            ("restart", settings, "refreshFailed = false", "refreshFailed = true", 1),
            ("installed-count", settings, r"inspections.values.compactMap(\.installed).count", "assets.count"),
            ("available", settings, r"rows(players: players).compactMap(\.installed)", r"rows(players: players).map(\.item)"),
            ("busy", settings, "guard listed, !working", "guard listed, true"),
            ("idle", settings, "                jobs[id] = nil", "                _ = jobs[id]"),
            ("cancel", settings, "        task.cancel()", "        _ = task"),
            ("bulk-cancel", settings, "for id in progress.keys { cancel(id) }", "for id in progress.keys { _ = id }"),
            ("clear", settings, "                cancelling.remove(id)", "                cancelling.insert(id)"),
            ("progress", settings, "progress[id] = .downloading(received: 0, total: item.byteCount)", "progress[id] = nil"),
            ("finish", settings, "                progress[id] = nil", "                progress[id] = .installed"),
            ("errors", settings, "if !Task.isCancelled { problems[id] = error.localizedDescription }", "problems[id] = error.localizedDescription"),
            ("verify", settings, "try store.open(modelID: id, preferences: preferences).descriptor",
             "{ _ = (store, preferences); return installed }()"),
            ("redownload", settings, "redownload: redownload", "redownload: false"),
            ("remove", settings, "onRemove(model)", "_ = onRemove"),
            ("removed", settings, "backups[model] = try await Self.background", "_ = try await Self.background"),
            ("loaded", settings, "return session.version", "return item.version"),
            ("update", settings, r'return "\(old) → \(new)"', r'return "\(new) → \(old)"'),
            ("repair", settings, 'case .damaged: return "repair"', 'case .damaged: return "download"'),
            ("action", settings, 'case .updateAvailable: return "update"', 'case .updateAvailable: return nil'),
            ("info", settings, 'case .updateAvailable: return "hasUpdate"', 'case .updateAvailable: return "installed"'),
        ]),
    ):
        for key, test, before, after, *which in probes:
            yield edit(file, group, group+"-"+key, before, after, test, *which)


if __name__ == "__main__":
    args = arguments(__doc__).parse_args()
    plan = supplement(ROOT, ROOT/"scripts/quality/mutantkit.json", [*basic(), *transitions()])
    execute(args, list(plan), swift_copy,
            lambda folder, setup, log, m: swift_test(folder, setup, log, m.test), swift_baseline)
