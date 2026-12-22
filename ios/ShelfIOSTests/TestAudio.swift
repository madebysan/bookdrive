import XCTest

/// Small audio made on the spot, so no media has to live in the repository.
enum TestAudio {
    /// Silent mono 16-bit WAV at 8 kHz
    static func silence(seconds: Int) -> Data {
        let sampleRate: UInt32 = 8_000
        let byteCount = UInt32(seconds) * sampleRate * 2
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(36 + byteCount)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))               // PCM
        append(UInt16(1))               // mono
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(Data("data".utf8))
        append(byteCount)
        data.append(Data(count: Int(byteCount)))
        return data
    }
}

extension XCTestCase {
    /// Polls until `condition` holds, or fails after `timeout` seconds
    @MainActor
    func waitUntil(
        _ what: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
    }
}
