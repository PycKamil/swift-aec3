import AEC3
import Foundation
import TestSignals

// Compares this package with the Rust version it was written after, and measures speed.
//
//   aec3-check LIBRARY [--seconds N] [FOLDER…]
//   aec3-check LIBRARY --write FILE     store the levels the Rust version gives, for the tests
//
// LIBRARY is a dylib with aec3_new, aec3_process and aec3_free: Reference/, built by scripts/compare.sh. A FOLDER holds pairs NAME.mic.wav and NAME.ref.wav,
// 16 kHz mono 16-bit. `--seconds` compares only the start of each, for a debug build.
// Without folders only made-up signals are compared.

struct Reference {
    typealias Create = @convention(c) (UInt32) -> OpaquePointer?
    typealias Process = @convention(c) (
        OpaquePointer, UnsafePointer<Float>, UnsafePointer<Float>, UnsafeMutablePointer<Float>,
        UnsafeMutablePointer<Float>
    ) -> Void
    typealias Free = @convention(c) (OpaquePointer) -> Void
    let create: Create, process: Process, free: Free

    init(_ path: String) {
        guard let library = dlopen(path, RTLD_NOW) else { fatalError(String(cString: dlerror())) }
        create = unsafeBitCast(dlsym(library, "aec3_new")!, to: Create.self)
        process = unsafeBitCast(dlsym(library, "aec3_process")!, to: Process.self)
        free = unsafeBitCast(dlsym(library, "aec3_free")!, to: Free.self)
    }

    func run(_ microphone: [Float], _ played: [Float], room: Int) -> ([Float], [Float]) {
        let handle = create(UInt32(room))!
        defer { free(handle) }
        let count = microphone.count / 64 * 64
        var a = [Float](repeating: 0, count: count), b = a
        for start in stride(from: 0, to: count, by: 64) {
            microphone.withUnsafeBufferPointer { m in played.withUnsafeBufferPointer { p in
                a.withUnsafeMutableBufferPointer { a in b.withUnsafeMutableBufferPointer { b in
                    process(handle, m.baseAddress! + start, p.baseAddress! + start, a.baseAddress! + start, b.baseAddress! + start)
                } }
            } }
        }
        return (a, b)
    }
}

func readWave(_ url: URL) -> [Float] {
    let data = try! Data(contentsOf: url)
    var at = 12
    while at + 8 <= data.count {
        let size = Int(data[at + 4]) | Int(data[at + 5]) << 8 | Int(data[at + 6]) << 16 | Int(data[at + 7]) << 24
        if data[at..<at + 4] == Data("data".utf8) {
            let end = min(at + 8 + size, data.count)
            return stride(from: at + 8, to: end - 1, by: 2).map {
                Float(Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8)) / 32768
            }
        }
        at += 8 + size + size % 2
    }
    fatalError("no sound in \(url.path)")
}

var seconds = (swift: 0.0, reference: 0.0, sound: 0.0)
var failures = 0

@MainActor func compare(_ item: Case, _ reference: Reference) {
    let item = Case(
        name: item.name, room: item.room, microphone: Array(item.microphone.prefix(limit)),
        played: Array(item.played.prefix(limit)))
    let start = DispatchTime.now().uptimeNanoseconds
    let ours = EchoCanceller(roomBlocks: item.room).process(microphone: item.microphone, played: item.played)
    let middle = DispatchTime.now().uptimeNanoseconds
    let theirs = reference.run(item.microphone, item.played, room: item.room)
    seconds.swift += Double(middle - start) / 1e9
    seconds.reference += Double(DispatchTime.now().uptimeNanoseconds - middle) / 1e9
    seconds.sound += Double(item.microphone.count) / 16_000

    func difference(_ a: [Float], _ b: [Float]) -> (first: Int, largest: Float)? {
        guard let first = a.indices.first(where: { !(a[$0] == b[$0]) }) else { return nil }
        return (first, zip(a, b).map { abs($0 - $1) }.max()!)
    }
    let results = [("subtracted", difference(ours.subtracted, theirs.0)), ("turned down", difference(ours.turnedDown, theirs.1))]
    let input = item.microphone.map { $0 * $0 }.reduce(0, +), left = ours.turnedDown.map { $0 * $0 }.reduce(0, +)
    let quieter = String(format: "%.1f dB quieter", 10 * log10((input + 1e-9) / (left + 1e-9)))
    if results.allSatisfy({ $0.1 == nil }) {
        print("same   \(item.name) (\(item.microphone.count / 64) blocks, \(quieter))")
    } else {
        failures += 1
        for case (let name, let found?) in results {
            print("DIFFER \(item.name): \(name) from block \(found.first / 64), sample \(found.first % 64), at most \(found.largest)")
        }
    }
}

guard CommandLine.arguments.count > 1 else {
    print("usage: aec3-check LIBRARY [--seconds N] [FOLDER…]")
    exit(2)
}
let reference = Reference(CommandLine.arguments[1])
var folders = Array(CommandLine.arguments.dropFirst(2))
var limit = Int.max
if folders.first == "--seconds" {
    limit = Int(folders[1])! * 16_000
    folders.removeFirst(2)
}
if folders.first == "--write" {
    let stored = madeUpCases().flatMap { item -> [Float] in
        let output = reference.run(item.microphone, item.played, room: item.room)
        return levels(output.0) + levels(output.1)
    }
    try stored.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: folders[1])) }
    exit(0)
}
for item in madeUpCases() { compare(item, reference) }
for folder in folders {
    let files = try! FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
    for file in files.sorted(by: { $0.path < $1.path }) where file.path.hasSuffix(".mic.wav") {
        let microphone = readWave(file)
        let played = readWave(URL(fileURLWithPath: file.path.replacingOccurrences(of: ".mic.wav", with: ".ref.wav")))
        let count = min(microphone.count, played.count)
        compare(Case(name: file.lastPathComponent, microphone: Array(microphone[..<count]), played: Array(played[..<count])), reference)
    }
}
print(String(format: "%.0f s of sound: Swift %.2f s (%.0f times as fast as the sound), Rust %.2f s (%.0f times)",
    seconds.sound, seconds.swift, seconds.sound / seconds.swift, seconds.reference, seconds.sound / seconds.reference))
if failures > 0 { print("\(failures) differ"); exit(1) }
