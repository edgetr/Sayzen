import XCTest
@testable import Sayzen

final class PinnedWebRequestTests: XCTestCase {
    func testIPLiteralRedirectsNeverReachTheResolverOrTransport() async throws {
        for location in ["https://8.8.8.8/", "https://134744072/", "https://010.010.010.010/", "https://0x08080808/", "https://[::ffff:8.8.8.8]/"] {
            do {
                _ = try await PublicWeb.read(URL(string: "https://page.example/")!, resolve: { host in
                    XCTAssertEqual(host, "page.example")
                    return ["8.8.8.8"]
                }, fetch: { url, _ in
                    XCTAssertEqual(url.host, "page.example")
                    return .init(status: 302, location: location, body: Data())
                })
                XCTFail("an IP literal redirect must fail")
            } catch {}
        }
    }

    func testRebindingCannotChangeTheConnectionAddress() async throws {
        let calls = Calls()
        let result = try await PublicWeb.read(URL(string: "https://page.example/path")!, resolve: { _ in
            await calls.resolve()
        }, fetch: { url, address in
            await calls.record(url, address)
            return .init(status: 200, location: nil, body: Data("safe".utf8))
        })
        XCTAssertEqual(result, "safe")
        let resolutions = await calls.resolutions
        let peers = await calls.peers
        XCTAssertEqual(resolutions, 1)
        XCTAssertEqual(peers, ["8.8.8.8"])
    }

    func testRedirectIsResolvedAndPinnedAgain() async throws {
        let calls = Calls()
        let result = try await PublicWeb.read(URL(string: "https://page.example/path")!, resolve: { host in
            host == "page.example" ? ["8.8.8.8"] : ["1.1.1.1"]
        }, fetch: { url, address in
            await calls.record(url, address)
            return url.host == "page.example" ? .init(status: 302, location: "https://next.example/", body: Data()) : .init(status: 200, location: nil, body: Data("next".utf8))
        })
        XCTAssertEqual(result, "next")
        let peers = await calls.peers
        XCTAssertEqual(peers, ["8.8.8.8", "1.1.1.1"])
    }

    func testPrivateMixedEmptyAndRedirectAddressesAreRefused() async throws {
        for addresses in [[], ["fec0::1"], ["64:ff9b:1::c0a8:101"], ["127.0.0.1"], ["8.8.8.8", "10.0.0.1"], ["::ffff:127.0.0.1"], ["invalid"]] {
            do {
                _ = try await PublicWeb.read(URL(string: "https://page.example/")!, resolve: { _ in addresses }, fetch: { _, _ in
                    XCTFail("A refused address must never reach the transport")
                    return .init(status: 200, location: nil, body: Data())
                })
                XCTFail("Expected refusal: \(addresses)")
            } catch { }
        }
        for target in ["http://next.example/", "https://127.0.0.1/", "https://next.example/"] {
            let calls = Calls()
            do {
                _ = try await PublicWeb.read(URL(string: "https://page.example/")!, resolve: { host in host == "page.example" ? ["8.8.8.8"] : ["192.168.1.1"] }, fetch: { url, address in
                    await calls.record(url, address)
                    return .init(status: 302, location: target, body: Data())
                })
                XCTFail("Expected redirect refusal")
            } catch { }
            let peers = await calls.peers
            XCTAssertEqual(peers.count, 1)
        }
    }

    func testTransportPreservesHostnameAndDisablesAlternateRoutes() throws {
        let url = URL(string: "https://page.example:8443/path")!
        let arguments = PinnedWebRequest.arguments(url, address: "2001:4860:4860::8888")
        XCTAssertEqual(arguments.first, "--disable")
        XCTAssertTrue(arguments.contains("::[2001:4860:4860::8888]:8443"))
        XCTAssertTrue(arguments.contains(url.absoluteString))
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--noproxy")! + 1], "*")
        XCTAssertFalse(arguments.contains("--location"))
        XCTAssertFalse(arguments.contains("--insecure"))
        let response = try PinnedWebRequest.parse(Data("HTTP/1.1 103 Early Hints\r\n\r\nHTTP/2 302\r\nLocation: /next\r\n\r\nbody".utf8))
        XCTAssertEqual(response.status, 302)
        XCTAssertEqual(response.location, "/next")
        XCTAssertEqual(response.body, Data("body".utf8))
    }

    func testRedirectLoopAndOversizedBodyAreBounded() async throws {
        do {
            _ = try await PublicWeb.read(URL(string: "https://page.example/")!, resolve: { _ in ["8.8.8.8"] }, fetch: { _, _ in .init(status: 302, location: "/again", body: Data()) })
            XCTFail("Expected redirect limit")
        } catch { }
        do {
            _ = try await PublicWeb.read(URL(string: "https://page.example/")!, resolve: { _ in ["8.8.8.8"] }, fetch: { _, _ in .init(status: 200, location: nil, body: Data(repeating: 65, count: 3_000_001)) })
            XCTFail("Expected size limit")
        } catch { }
    }

    private actor Calls {
        var resolutions = 0
        var peers: [String] = []
        func resolve() -> [String] { resolutions += 1; return resolutions == 1 ? ["8.8.8.8"] : ["127.0.0.1"] }
        func record(_ url: URL, _ peer: String) { peers.append(peer) }
    }
}
