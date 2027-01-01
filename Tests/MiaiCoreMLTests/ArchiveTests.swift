#if os(macOS)
import Foundation
import XCTest
@testable import MiaiCoreML

final class ArchiveTests: XCTestCase {
    func testArchiveIsBoundedToOnePackageAndRequiredDocuments() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let fs = FileManager.default
        let docs = ["MODEL-LICENSE.txt", "NOTICE.txt"]
        let paths = docs + ["Model.mlpackage/Manifest.json", "Model.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                            "Model.mlpackage/Data/com.apple.CoreML/weights/weight.bin"]
        XCTAssertEqual(Set(paths), MiaiDownload.packageFiles)
        let sentinel = c.directory.appendingPathComponent("private")
        try fs.createDirectory(at: c.directory, withIntermediateDirectories: true)
        try Data([7, 8, 9]).write(to: sentinel)
        for scenario in ["valid", "missing", "empty", "extra", "directory", "symlink", "rootLink", "dirty", "file"] {
            let pack = c.directory.appendingPathComponent(scenario)
            let archive = c.directory.appendingPathComponent(scenario + ".aar")
            let out = c.directory.appendingPathComponent("out-" + scenario)
            try fs.createDirectory(at: pack, withIntermediateDirectories: false)
            for file in paths {
                let target = pack.appendingPathComponent(file)
                try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if file == docs[0] {
                    if scenario == "missing" { continue }
                    if scenario == "empty" { try Data().write(to: target); continue }
                    if scenario == "symlink" { try fs.createSymbolicLink(at: target, withDestinationURL: sentinel); continue }
                }
                let value = file.hasSuffix(".bin") ? Data(repeating: 29, count: 1_048_583) : Data(file.utf8)
                try value.write(to: target)
            }
            if scenario == "extra" { try Data([7]).write(to: pack.appendingPathComponent("Model.mlpackage/note")) }
            if scenario == "directory" {
                try fs.createDirectory(at: pack.appendingPathComponent("ignored"), withIntermediateDirectories: false)
            }
            let job = Process()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
            job.arguments = ["archive", "-d", pack.path, "-o", archive.path, "-a", "lzfse", "-t", "1",
                             "-exclude-field", "all", "-include-field", "typ,pat,dat,siz"]
            try job.run()
            job.waitUntilExit()
            XCTAssertEqual(job.terminationStatus, 0)
            switch scenario {
            case "rootLink":
                let external = c.directory.appendingPathComponent("other")
                try fs.createDirectory(at: external, withIntermediateDirectories: false)
                try fs.createSymbolicLink(at: out, withDestinationURL: external)
            case "file": try Data([3]).write(to: out)
            default: try fs.createDirectory(at: out, withIntermediateDirectories: false)
            }
            let existing = out.appendingPathComponent("foreign")
            if scenario == "dirty" { try Data([19]).write(to: existing) }
            if scenario == "valid" {
                XCTAssertNoThrow(try MiaiDownload.extractVerified(archive, into: out), "accept the exact five-file package")
                for file in paths {
                    XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(file)),
                                   try Data(contentsOf: pack.appendingPathComponent(file)), file)
                }
            } else {
                XCTAssertThrowsError(try MiaiDownload.extractVerified(archive, into: out), scenario) {
                    let unsafe = ["rootLink", "dirty", "file"].contains(scenario)
                    XCTAssertEqual($0 as? MiaiError, unsafe ? .unsafeDirectory : .invalidArchive, scenario)
                }
                if scenario == "dirty" { XCTAssertEqual(try Data(contentsOf: existing), Data([19])) }
            }
            XCTAssertEqual(try Data(contentsOf: sentinel), Data([7, 8, 9]))
        }
    }
}
#endif
