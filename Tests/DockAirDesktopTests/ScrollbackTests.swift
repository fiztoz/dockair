import Foundation
import Testing

@testable import DockAirDesktop

@Suite struct ScrollbackTests {
    @Test func exactLimitDoesNotTruncate() {
        var buffer = Scrollback(limit: 5)
        buffer.append(Data("hello".utf8))
        #expect(buffer.text == "hello")
        #expect(!buffer.truncated)
    }

    @Test func asciiSuffixUnderManyAppends() {
        var buffer = Scrollback(limit: 5)
        for chunk in ["ab", "cd", "ef", "g"] {
            buffer.append(Data(chunk.utf8))
        }
        #expect(buffer.text == "cdefg")
        #expect(buffer.truncated)
    }

    @Test func asciiSuffixUnderSingleHugeAppend() {
        let input = String(repeating: "0123456789", count: 100) + "TAIL!"
        var buffer = Scrollback(limit: 5)
        buffer.append(Data(input.utf8))
        #expect(buffer.text == "TAIL!")
        #expect(buffer.truncated)
    }

    @Test func validUTF8SplitAcrossChunks() {
        let sample = "a€😀z"
        let bytes = Array(sample.utf8)
        var buffer = Scrollback(limit: 32)
        for byte in bytes {
            buffer.append(Data([byte]))
        }
        #expect(buffer.text == sample)
        #expect(!buffer.truncated)
    }

    @Test func trimsPartialLeadingUnicodeCharacterAtCap() {
        let limit = 4
        var buffer = Scrollback(limit: limit)
        buffer.append(Data("a€€".utf8))  // 1 + 3 + 3 = 7 bytes; trailing 4 bytes split the first '€'
        #expect(buffer.truncated)
        #expect(buffer.text.utf8.count <= limit)
        #expect(!buffer.text.contains("\u{FFFD}"))
        #expect(buffer.text == "€")
    }

    @Test func trimsAllBytesWhenTailIsOnlyContinuationBytes() {
        let limit = 3
        var buffer = Scrollback(limit: limit)
        buffer.append(Data("a😀".utf8))  // 1 + 4 = 5 bytes; trailing 3 bytes are continuation bytes of '😀'
        #expect(buffer.truncated)
        #expect(buffer.text.utf8.count <= limit)
        #expect(!buffer.text.contains("\u{FFFD}"))
        #expect(buffer.text.isEmpty)
    }
}
