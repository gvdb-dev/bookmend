import Foundation
import Testing
@testable import BookMend

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private func box(_ type: String, _ body: Data) -> Data {
    var d = Data()
    let size = UInt32(body.count + 8)
    for s in [24, 16, 8, 0] { d.append(UInt8((size >> UInt32(s)) & 0xFF)) }
    d.append(Data(type.utf8))
    d.append(body)
    return d
}

private func sha(_ d: Data, in dir: URL) throws -> String {
    let u = dir.appendingPathComponent("hash.tmp")
    try d.write(to: u)
    return try SafeUpdate.sha256(of: u)
}

private func hidden(in dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".bookmend-") }
}

@Test func failedVerifyLeavesFileAlone() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    let original = Data((0..<1000).map { UInt8($0 % 251) })
    try original.write(to: url)
    struct No: Error {}
    #expect(throws: No.self) {
        try SafeUpdate.update(url, change: { try Data([1, 2, 3]).write(to: $0) }, verify: { _ in throw No() })
    }
    #expect(try Data(contentsOf: url) == original)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func updateSwapsInTheChange() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Data([0, 0, 0]).write(to: url)
    try SafeUpdate.update(url, change: { try Data([9, 9]).write(to: $0) }, verify: { _ in })
    #expect(try Data(contentsOf: url) == Data([9, 9]))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func refusesALink() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let real = dir.appendingPathComponent("real.m4b")
    let link = dir.appendingPathComponent("link.m4b")
    try Data([1, 2, 3]).write(to: real)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    #expect(throws: SafeUpdateError.notARegularFile("link.m4b")) {
        try SafeUpdate.update(link, change: { _ in Issue.record("changed") }, verify: { _ in })
    }
    #expect(try Data(contentsOf: real) == Data([1, 2, 3]))
}

@Test func refusesALockedFile() throws {
    let dir = try tempDir()
    let url = dir.appendingPathComponent("a.m4b")
    try Data([1, 2, 3]).write(to: url)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
    defer {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
        try? FileManager.default.removeItem(at: dir)
    }
    #expect(throws: SafeUpdateError.locked("a.m4b")) {
        try SafeUpdate.update(url, change: { _ in Issue.record("changed") }, verify: { _ in })
    }
    #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
}

@Test func revertRestoresBytes() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.mp3")
    let before = Data((0..<5000).map { UInt8($0 % 241) })
    try before.write(to: url)
    let shaBefore = try SafeUpdate.sha256(of: url)
    try SafeUpdate.update(url, change: { copy in
        let h = try FileHandle(forUpdating: copy)
        defer { try? h.close() }
        try h.seek(toOffset: 100)
        try h.write(contentsOf: Data([0xAA, 0xBB, 0xCC]))
    }, verify: { _ in })
    let shaAfter = try SafeUpdate.sha256(of: url)
    #expect(shaAfter != shaBefore)
    let record = UndoRecord(fileName: "a.mp3", sha256Before: shaBefore, sha256After: shaAfter,
                            soundChanges: [SoundChange(offset: 100, original: before[100..<103])])
    try Undo.revert(url, with: record)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
    #expect(try Data(contentsOf: url) == before)
}

@Test func revertRefusesAChangedFile() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.mp3")
    let data = Data(repeating: 7, count: 500)
    try data.write(to: url)
    let record = UndoRecord(fileName: "a.mp3", sha256Before: "x", sha256After: "y",
                            soundChanges: [SoundChange(offset: 0, original: Data([1]))])
    #expect(throws: UndoError.fileChangedSince) { try Undo.revert(url, with: record) }
    #expect(try Data(contentsOf: url) == data)
}

@Test func revertThatDoesNotRestoreLeavesTheFile() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.mp3")
    let data = Data(repeating: 7, count: 500)
    try data.write(to: url)
    let record = UndoRecord(fileName: "a.mp3", sha256Before: "wrong", sha256After: try SafeUpdate.sha256(of: url),
                            soundChanges: [SoundChange(offset: 0, original: Data([1]))])
    #expect(throws: UndoError.didNotRestore) { try Undo.revert(url, with: record) }
    #expect(try Data(contentsOf: url) == data)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func revertRebuildsALayout() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ftyp = box("ftyp", Data("M4B ".utf8) + Data(count: 8))
    let moov = box("moov", Data((0..<60).map { UInt8($0) }))
    let free = box("free", Data(count: 40))
    var mdatBody = Data((0..<200).map { UInt8($0 % 250) })
    let mdat = box("mdat", mdatBody)
    let before = ftyp + moov + free + mdat
    let shaBefore = try sha(before, in: dir)

    // After: moov moved to the end, free 8 bytes smaller, one sound byte changed.
    let shrunk = box("free", Data(count: 32))
    mdatBody[50] = 0xEE
    let after = ftyp + shrunk + box("mdat", mdatBody) + moov
    let url = dir.appendingPathComponent("a.m4b")
    try after.write(to: url)

    let soundOffset = ftyp.count + moov.count + free.count + 8 + 50
    let record = UndoRecord(
        fileName: "a.m4b", sha256Before: shaBefore, sha256After: try SafeUpdate.sha256(of: url),
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "moov"), UndoBox(type: "free", stored: free), UndoBox(type: "mdat")],
        soundChanges: [SoundChange(offset: soundOffset, original: Data([50]))])
    try Undo.revert(url, with: record)
    #expect(try Data(contentsOf: url) == before)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func revertThrowsWhenACurrentBoxIsMissing() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let data = box("ftyp", Data(count: 8)) + box("mdat", Data(count: 20))
    let url = dir.appendingPathComponent("a.m4b")
    try data.write(to: url)
    let record = UndoRecord(fileName: "a.m4b", sha256Before: "x", sha256After: try SafeUpdate.sha256(of: url),
                            originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "moov")])
    #expect(throws: UndoError.didNotRestore) { try Undo.revert(url, with: record) }
    #expect(try Data(contentsOf: url) == data)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func recordRoundTripsThroughJSON() throws {
    let record = UndoRecord(
        fileName: "a.m4b", sha256Before: "aa", sha256After: "bb",
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "free", stored: Data([1, 2, 3]))],
        soundChanges: [SoundChange(offset: 12, original: Data([4, 5]))])
    let json = try JSONEncoder().encode(record)
    #expect(try JSONDecoder().decode(UndoRecord.self, from: json) == record)
    let mp3 = UndoRecord(fileName: "b.mp3", sha256Before: "c", sha256After: "d")
    #expect(try JSONDecoder().decode(UndoRecord.self, from: JSONEncoder().encode(mp3)) == mp3)
    #expect(record.version == 1)
}

@Test func revertCountsOccurrencesOverTheOriginalLayout() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ftyp = box("ftyp", Data(count: 8))
    let freeA = box("free", Data(count: 20))
    let freeB = box("free", Data((0..<12).map { UInt8($0 + 1) }))
    let before = ftyp + freeA + freeB
    let after = ftyp + box("free", Data(count: 4)) + freeB
    let url = dir.appendingPathComponent("a.m4b")
    try after.write(to: url)
    let record = UndoRecord(
        fileName: "a.m4b", sha256Before: try sha(before, in: dir), sha256After: try SafeUpdate.sha256(of: url),
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "free", stored: freeA), UndoBox(type: "free")])
    try Undo.revert(url, with: record)
    #expect(try Data(contentsOf: url) == before)
}

@Test func layoutRevertKeepsPermissionsAndAttributes() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ftyp = box("ftyp", Data(count: 8))
    let moov = box("moov", Data(count: 16))
    let mdat = box("mdat", Data(count: 20))
    let before = ftyp + moov + mdat
    let url = dir.appendingPathComponent("a.m4b")
    try (ftyp + mdat + moov).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    #expect(setxattr(url.path, "com.example.tag", "hello", 5, 0, 0) == 0)
    let record = UndoRecord(
        fileName: "a.m4b", sha256Before: try sha(before, in: dir), sha256After: try SafeUpdate.sha256(of: url),
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "moov"), UndoBox(type: "mdat")])
    try Undo.revert(url, with: record)
    #expect(try Data(contentsOf: url) == before)
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)
    var value = [UInt8](repeating: 0, count: 16)
    let n = getxattr(url.path, "com.example.tag", &value, 16, 0, 0)
    #expect(n == 5 && Array(value[0..<5]) == Array("hello".utf8))
}

/// The process's physical footprint, which counts what is held in memory and not the clean
/// pages of a mapped or cached file.
func physicalFootprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

@Test func hashingALargeFileKeepsMemoryFlat() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("large.m4b")
    // A sparse file: 1 GiB long, next to nothing on disk, read back as zeros.
    let size: UInt64 = 1 << 30
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: size)
    try handle.close()

    // Measured in the same synchronous stretch: nothing outside the hash can drain a pool here.
    let before = physicalFootprint()
    let hash = try SafeUpdate.sha256(of: url)
    let grew = physicalFootprint() - before
    #expect(hash == "49bc20df15e412a64472421e13fe86ff1c5165e18b2afccf160d4dc19fe68a14")
    #expect(grew < 128 << 20, "the footprint grew by \(grew >> 20) MB while hashing 1 GiB")
}

// MARK: The swap

private func realRename(_ a: URL, _ b: URL) -> Int32 { Darwin.rename(a.path, b.path) == 0 ? 0 : errno }
private func realClone(_ a: URL, _ b: URL) -> Int32 { clonefile(a.path, b.path, 0) == 0 ? 0 : errno }

@Test func aSwapThatFailsLeavesTheOriginalAndRemovesTheCopy() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Data([1, 2, 3]).write(to: url)
    #expect(throws: SafeUpdateError.swapFailed("a.m4b", reason: POSIXError(.EIO).localizedDescription)) {
        try SafeUpdate.update(url, change: { try Data([9, 9]).write(to: $0) }, verify: { _ in },
                              clone: realClone, swap: { _, _ in EIO })
    }
    #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func aSwapThatReportsAFailureButWasMadeCountsAsMade() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Data([1, 2, 3]).write(to: url)
    try SafeUpdate.update(url, change: { try Data([9, 9]).write(to: $0) }, verify: { _ in },
                          clone: realClone, swap: { a, b in _ = realRename(a, b); return EIO })
    #expect(try Data(contentsOf: url) == Data([9, 9]))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func aSwapThatTookTheOriginalAwayPutsTheNewFileAtItsName() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Data([1, 2, 3]).write(to: url)
    var calls = 0
    // The first try moves the original away and fails, as a replace that is not atomic can.
    try SafeUpdate.update(url, change: { try Data([9, 9]).write(to: $0) }, verify: { _ in }, clone: realClone,
                          swap: { a, b in
                              calls += 1
                              if calls == 1 { unlink(b.path); return EIO }
                              return realRename(a, b)
                          })
    #expect(calls == 2)
    #expect(try Data(contentsOf: url) == Data([9, 9]))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func aSwapThatCannotFinishLeavesTheNewFileAndSaysWhere() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Data([1, 2, 3]).write(to: url)
    do {
        try SafeUpdate.update(url, change: { try Data([9, 9]).write(to: $0) }, verify: { _ in }, clone: realClone,
                              swap: { _, b in unlink(b.path); return EIO })
        Issue.record("the swap was reported as made")
    } catch SafeUpdateError.swapUncertain(let path, _) {
        // Nothing uncertain is deleted: the new file, whole, is where the error says.
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data([9, 9]))
        #expect(URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    }
}

@Test func whereFilesCannotBeClonedAPlainCopyIsUsed() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    let original = Data((0..<10_000).map { UInt8($0 % 253) })
    try original.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
    #expect(setxattr(url.path, "com.example.tag", "hello", 5, 0, 0) == 0)
    var seen = Data()
    try SafeUpdate.update(url, change: { seen = try Data(contentsOf: $0) }, verify: { _ in },
                          clone: { _, _ in ENOTSUP }, swap: realRename)
    #expect(seen == original)
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o640)
    var value = [UInt8](repeating: 0, count: 16)
    #expect(getxattr(url.path, "com.example.tag", &value, 16, 0, 0) == 5)
    #expect(try hidden(in: dir).isEmpty)
}

// MARK: Proving an undo record before the swap

@Test func aRecordIsProvenOnlyWhenItRestoresTheOriginal() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ftyp = box("ftyp", Data(count: 8))
    let moov = box("moov", Data((0..<30).map { UInt8($0) }))
    var body = Data((0..<100).map { UInt8($0) })
    let before = ftyp + moov + box("mdat", body)
    body[10] = 0xEE
    let url = dir.appendingPathComponent("a.m4b")
    try (ftyp + box("mdat", body) + moov).write(to: url)
    var record = UndoRecord(
        fileName: "a.m4b", sha256Before: try sha(before, in: dir), sha256After: try SafeUpdate.sha256(of: url),
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "moov"), UndoBox(type: "mdat")],
        soundChanges: [SoundChange(offset: ftyp.count + moov.count + 8 + 10, original: Data([10]))])
    #expect(try Undo.restores(record, from: url))
    record.soundChanges = []
    #expect(try !Undo.restores(record, from: url))
    record.originalLayout = [UndoBox(type: "ftyp"), UndoBox(type: "mdat"), UndoBox(type: "moov")]
    #expect(try !Undo.restores(record, from: url))
    // A change past the end of what the record rebuilds is not a record that restores.
    record.originalLayout = [UndoBox(type: "ftyp"), UndoBox(type: "moov"), UndoBox(type: "mdat")]
    record.soundChanges = [SoundChange(offset: before.count, original: Data([1]))]
    #expect(try !Undo.restores(record, from: url))
}

@Test func aRecordWithoutALayoutIsProvenOverTheWholeFile() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    var data = Data((0..<20_000).map { UInt8($0 % 249) })
    let before = data
    data.replaceSubrange(5000..<5003, with: [0, 0, 0])
    data.replaceSubrange(9000..<9001, with: [0])
    let url = dir.appendingPathComponent("a.mp3")
    try data.write(to: url)
    let record = UndoRecord(
        fileName: "a.mp3", sha256Before: try sha(before, in: dir), sha256After: try SafeUpdate.sha256(of: url),
        soundChanges: [SoundChange(offset: 5000, original: before[5000..<5003]),
                       SoundChange(offset: 9000, original: before[9000..<9001])])
    #expect(try Undo.restores(record, from: url))
    var wrong = record
    wrong.soundChanges.removeLast()
    #expect(try !Undo.restores(wrong, from: url))
}

@Test func aBoxWhoseHeaderWasGivenItsSizeIsPutBackWithTheOldHeader() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ftyp = box("ftyp", Data(count: 8))
    let moov = box("moov", Data(count: 16))
    let sound = Data((0..<64).map { UInt8($0) })
    // Before: the last box says size 0, "to the end of the file".
    let zeroHeader = Data([0, 0, 0, 0]) + Data("mdat".utf8)
    let before = ftyp + moov + zeroHeader + sound
    let url = dir.appendingPathComponent("a.m4b")
    try (ftyp + moov + box("mdat", sound) + box("mdat", Data([1, 2, 3]))).write(to: url)
    let record = UndoRecord(
        fileName: "a.m4b", sha256Before: try sha(before, in: dir), sha256After: try SafeUpdate.sha256(of: url),
        originalLayout: [UndoBox(type: "ftyp"), UndoBox(type: "moov"), UndoBox(type: "mdat", header: zeroHeader)])
    #expect(try Undo.restores(record, from: url))
    try Undo.revert(url, with: record)
    #expect(try Data(contentsOf: url) == before)
}

// MARK: Attributes

@Test func aProtectedSystemAttributeThatCannotBeSetIsSkipped() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("a.m4b"), dest = dir.appendingPathComponent("b.m4b")
    try Data([1]).write(to: source)
    try Data([2]).write(to: dest)
    #expect(setxattr(source.path, "com.apple.macl.test", "x", 1, 0, 0) == 0)
    #expect(setxattr(source.path, "com.example.tag", "hello", 5, 0, 0) == 0)
    // As the system does for `com.apple.macl`: a protected attribute cannot be set.
    let protected: (String, String, [UInt8]) -> Int32 = { path, name, value in
        if name.hasPrefix("com.apple.macl") { errno = EPERM; return -1 }
        return setxattr(path, name, value, value.count, 0, 0)
    }
    try SafeUpdate.copyAttributes(from: source, to: dest, set: protected)
    var value = [UInt8](repeating: 0, count: 16)
    #expect(getxattr(dest.path, "com.example.tag", &value, 16, 0, 0) == 5)

    // Any other attribute that cannot be set still stops the copy.
    let failing: (String, String, [UInt8]) -> Int32 = { _, _, _ in errno = EPERM; return -1 }
    #expect(throws: (any Error).self) { try SafeUpdate.copyAttributes(from: source, to: dest, set: failing) }
}

@Test func provingARecordOnALargeFileKeepsMemoryFlat() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("large.mp3")
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: 1 << 30)
    try handle.close()
    let zeros = "49bc20df15e412a64472421e13fe86ff1c5165e18b2afccf160d4dc19fe68a14"
    let record = UndoRecord(fileName: "large.mp3", sha256Before: zeros, sha256After: zeros)

    let before = physicalFootprint()
    let proven = try Undo.restores(record, from: url)
    let grew = physicalFootprint() - before
    #expect(proven)
    #expect(grew < 128 << 20, "the footprint grew by \(grew >> 20) MB while proving over 1 GiB")
}
