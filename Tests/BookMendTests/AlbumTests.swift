import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempFile(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

@Test func readsMP4Album() throws {
    let url = tempFile("a.m4b"); try Fixtures.makeAAC(at: url, seconds: 2)
    try Fixtures.setMP4Album(url, "  Dracula ")
    #expect(Album.read(url) == "Dracula")
}

@Test func readsID3AlbumInBothVersions() throws {
    for v in [3, 4] {
        let url = tempFile("a\(v).mp3"); try Fixtures.makeMP3(frames: 40).write(to: url)
        try Fixtures.setID3Album(url, "Walden", version: v)
        #expect(Album.read(url) == "Walden")
    }
}

@Test func noAlbumIsNil() throws {
    let url = tempFile("b.m4b"); try Fixtures.makeAAC(at: url, seconds: 2)
    #expect(Album.read(url) == nil)
}
