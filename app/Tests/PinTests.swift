import XCTest
@testable import Viewer

/// A server's pin is the SHA-256 of its certificate's SubjectPublicKeyInfo, whatever its key, as
/// OpenSSL computes it. The two certificates are public, for example.org, with their keys thrown away.
final class PinTests: XCTestCase {
    private let rsa = "MIICpzCCAY8CCDwrx2U0F0hHMA0GCSqGSIb3DQEBCwUAMBYxFDASBgNVBAMMC2V4YW1wbGUub3JnMB4XDTI2MTIxMzE1NTIzN1oXDTM2MTIxMDE2NTIzN1owFjEUMBIGA1UEAwwLZXhhbXBsZS5vcmcwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDM4OS+b+d19meOcO7GWWToqq7unRV3+wF5/YXNKvTX/jtBZcvQ13uYYwPHxzm0/8K1wWfmR0/4m7FSWegrpVBoecPmZqhS6qdNGxAgV1X2DZrLo8sTABxoBEYeJWKpVZlTqRmxi0vcUUuaAhbDXoXqsK4i3UZqM2ZEBlQvUCqioP9Tt98SuB/6Bj+a6s5DFM8XqkQvRsfl1+uIg/R3COjTHozkxnakpSmHEv3n38kp3g48qLW7IU1zvWFdSEFf5yOXiixUicrIlg8woNPc+eZlhuXvCRc65BFcrTWz05iQzLSvjSydNHQYRedEHZa0bafGzf+EHrU5EhwIVnoe/OrlAgMBAAEwDQYJKoZIhvcNAQELBQADggEBACjSheQn76tmBWFbeuX/7YFY3Kr7ygYNLImhxWP9WhjYsoGQPUKkg0LBpTongpxqGO/Qa+5PcCM/Y/uav9c3CRXg91+wHgmswPmVFvWdzIIOVNQzEPu9+SdS1UeTZ/G4W92mQkfVFKbvT4mAkxDWIgvr8c8YVNzF4Im6O3/5512XdtMQqNBjC9s/qCpyR+TXNsigIiTINpQ1eJUYHOwwBtk302QYFEl5EzEn0z1wR+WYt+JJhRgdu6RMVGY+7pBhgtzuJN1Q2qg1/B/yMMbwGp7gl21WjFJGK/GQTLoAZfclu1P2F7Qk1NkC1HYsaBiKJCJGRaYEtxClYXlcamGRK4g="
    private let rsaPin = "0bac969630830df3f4e2eaba1f863dd2cc01c4f61053c53a8192325f6231b0da"
    private let ec = "MIIBgTCCASegAwIBAgIUU4MATG1mKqvfvdPaWbIGVQlyO4wwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLZXhhbXBsZS5vcmcwHhcNMjYxMjEzMTY1MjM3WhcNMzYxMjEwMTY1MjM3WjAWMRQwEgYDVQQDDAtleGFtcGxlLm9yZzBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABAQSoydKJuvgZ2DPDKZk5ryQZ4DwtHOgSeuTFKpu31dJipn6nU0RQHQaW36WFXXCinH74ydEMEgJJ76GtjDZKNajUzBRMB0GA1UdDgQWBBSIWbqiwjR6uFQLBGJ+QHn+Be01STAfBgNVHSMEGDAWgBSIWbqiwjR6uFQLBGJ+QHn+Be01STAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIFt6vQIWbk302nojbmCrGJolp2j9FOAqONUxT3m88TqkAiEApHiIr1ecNjHyq0aT61v/+g/FKWG7WPjlvhf67hUT35s="
    private let ecPin = "5d011bf6996cdacae02038f6c6343cc8c3d355bb79984559dedc1ef54281c6a3"

    func testAnRsaKeysPin() throws {
        let der = try XCTUnwrap(Data(base64Encoded: rsa))
        XCTAssertEqual(Pin.of(certificate: der), rsaPin)
    }

    func testAnEcKeysPin() throws {
        let der = try XCTUnwrap(Data(base64Encoded: ec))
        XCTAssertEqual(Pin.of(certificate: der), ecPin)
    }

    func testWhatIsntACertificateHasNoPin() {
        XCTAssertNil(Pin.of(certificate: Data([0x30, 0x03, 0x02, 0x01, 0x00])))
        XCTAssertNil(Pin.of(certificate: Data()))
        XCTAssertNil(Pin.of(certificate: Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF])))
    }

    func testTheAppsOwnRequestsGoOverHttpsOnly() {
        XCTAssertTrue(Pin.secure(URL(string: "https://example.org:8443/a")))
        XCTAssertTrue(Pin.secure(URL(string: "HTTPS://example.org/")))
        XCTAssertFalse(Pin.secure(URL(string: "http://example.org:8443/a")))
        XCTAssertFalse(Pin.secure(URL(string: "HTTP://example.org/")))
        XCTAssertFalse(Pin.secure(URL(string: "wss://example.org/live")))
        XCTAssertFalse(Pin.secure(URL(string: "ftp://example.org/a")))
        XCTAssertFalse(Pin.secure(URL(string: "example.org/a")))
        XCTAssertFalse(Pin.secure(nil))
    }

    func testARedirectIsFollowedOnlyOverHttps() async throws {
        let delegate = PinnedDelegate(pin: rsaPin)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let from = try XCTUnwrap(URL(string: "https://example.org:8443/a"))
        let task = session.dataTask(with: from)
        let moved = try XCTUnwrap(HTTPURLResponse(url: from, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil))
        let cases: [(String, Bool)] = [
            ("https://example.org:8443/b", true),
            ("https://example.net/b", true),
            ("http://example.org:8443/b", false),
            ("HTTP://example.net/", false),
            ("ftp://example.org/b", false),
        ]
        for (to, followed) in cases {
            let next = URLRequest(url: try XCTUnwrap(URL(string: to)))
            let got = await delegate.urlSession(session, task: task, willPerformHTTPRedirection: moved, newRequest: next)
            XCTAssertEqual(got?.url?.absoluteString, followed ? to : nil, to)
        }
    }
}
