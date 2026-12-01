//
//  APIJSONCoderTests.swift
//  ProvidersTests
//
//  Offline coverage of API's per-provider coders and concurrent first use.
//

import Foundation
import Providers
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private struct PreservedCoderKeys: Codable, Equatable, Sendable {
    let camelCase: String
    let mappedValue: String

    enum CodingKeys: String, CodingKey {
        case camelCase
        case mappedValue = "snake_case"
    }
}

private struct CoderFixture: Codable, Equatable, Sendable {
    let requestNumber: Int
    let createdAt: Date
    let imageData: Data
    let schema: PreservedCoderKeys
    let tools: [PreservedCoderKeys]
    let indexedValues: [Int: String]

    init(requestNumber: Int) {
        self.requestNumber = requestNumber
        createdAt = Date(timeIntervalSince1970: 1_700_000_000 + Double(requestNumber))
        imageData = Data([0, 1, 2, UInt8(requestNumber)])
        schema = PreservedCoderKeys(camelCase: "schema", mappedValue: "property")
        tools = [PreservedCoderKeys(camelCase: "tool", mappedValue: "argument")]
        indexedValues = [7: "seven", 42: "forty-two"]
    }
}

private struct MutableCoderFixture: Codable, Equatable {
    let camelCase: String
}

private enum CoderRendezvousError: Error {
    case timedOut
}

/// Parks tasks without blocking cooperative threads. Cancellation or the
/// caller's timeout releases every parked continuation, including late arrivals.
private actor CoderRendezvous {
    let participantCount: Int
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var outcome: Result<Void, Error>?

    init(participantCount: Int) {
        self.participantCount = participantCount
    }

    func arrive() async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if let outcome {
                    continuation.resume(with: outcome)
                    return
                }
                waiters.append(continuation)
                if waiters.count == participantCount {
                    finish(.success(()))
                }
            }
        } onCancel: {
            Task { await self.finish(.failure(CancellationError())) }
        }
    }

    func timeOut() {
        finish(.failure(CoderRendezvousError.timedOut))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard outcome == nil else { return }
        outcome = result
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(with: result)
        }
    }
}

@Suite("API JSON coders")
struct APIJSONCoderTests {
    @Test("both coders exist before the first property access")
    func initializedBeforeFirstAccess() throws {
        let provider = API()

        // Reflection reads stored values without invoking a lazy getter. A
        // lazy coder starts as nil here, so this catches the initialization
        // regression deterministically rather than relying on a crash.
        let storage = Array(Mirror(reflecting: provider).children)
        let encoder = try #require(storage.compactMap { $0.value as? JSONEncoder }.first)
        let decoder = try #require(storage.compactMap { $0.value as? JSONDecoder }.first)
        #expect(encoder === provider.encoder)
        #expect(decoder === provider.decoder)
    }

    @Test("each provider owns its own coders")
    func distinctCoders() {
        let first = API()
        let second = API()
        #expect(first.encoder !== second.encoder)
        #expect(first.decoder !== second.decoder)
    }

    @Test("concurrent first requests retain the configured JSON wire format")
    func concurrentFirstEncoding() async throws {
        for _ in 0..<12 {
            let provider = API()
            let requestCount = 8
            let rendezvous = CoderRendezvous(participantCount: requestCount)
            let bodies = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    await rendezvous.timeOut()
                    throw CoderRendezvousError.timedOut
                }
                for requestNumber in 0..<requestCount {
                    group.addTask {
                        try await rendezvous.arrive()
                        let request = try provider.createUrlRequest(
                            httpMethod: "POST",
                            path: "/test",
                            body: CoderFixture(requestNumber: requestNumber)
                        )
                        #expect(request.httpMethod == "POST")
                        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                        return try #require(request.httpBody)
                    }
                }
                var bodies: [Data] = []
                for _ in 0..<requestCount {
                    bodies.append(try #require(try await group.next()))
                }
                group.cancelAll()
                return bodies
            }

            var requestNumbers: [Int] = []
            for body in bodies {
                let fixture = try assertWireFormat(body, provider: provider)
                requestNumbers.append(fixture.requestNumber)
            }
            #expect(requestNumbers.sorted() == Array(0..<requestCount))
        }
    }

    private func assertWireFormat(_ body: Data, provider: API) throws -> CoderFixture {
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object.keys.sorted() == [
            "created_at", "image_data", "indexed_values", "request_number", "schema", "tools"
        ])
        let requestNumber = try #require(object["request_number"] as? Int)
        let fixture = CoderFixture(requestNumber: requestNumber)
        #expect(object["created_at"] as? Double == fixture.createdAt.timeIntervalSince1970)
        #expect(object["image_data"] as? String == fixture.imageData.base64EncodedString())
        #expect(object["indexed_values"] as? [String: String] == ["7": "seven", "42": "forty-two"])

        let schema = try #require(object["schema"] as? [String: String])
        #expect(schema == ["camelCase": "schema", "snake_case": "property"])
        let tools = try #require(object["tools"] as? [[String: String]])
        #expect(tools == [["camelCase": "tool", "snake_case": "argument"]])
        #expect(String(data: body, encoding: .utf8)?.contains("\n") == true)
        #expect(try provider.decoder.decode(CoderFixture.self, from: body) == fixture)
        return fixture
    }

    @Test("public coders remain configurable and replaceable")
    func configurableAndReplaceable() throws {
        let provider = API()
        let fixture = MutableCoderFixture(camelCase: "configured")
        provider.encoder.keyEncodingStrategy = .useDefaultKeys
        provider.encoder.outputFormatting = []
        provider.decoder.keyDecodingStrategy = .useDefaultKeys

        let configuredRequest = try provider.createUrlRequest(httpMethod: "POST", path: "/test", body: fixture)
        let configuredBody = try #require(configuredRequest.httpBody)
        #expect(String(data: configuredBody, encoding: .utf8) == #"{"camelCase":"configured"}"#)
        #expect(try provider.decoder.decode(MutableCoderFixture.self, from: configuredBody) == fixture)

        let replacementEncoder = JSONEncoder()
        replacementEncoder.keyEncodingStrategy = .convertToSnakeCase
        let replacementDecoder = JSONDecoder()
        replacementDecoder.keyDecodingStrategy = .convertFromSnakeCase
        provider.encoder = replacementEncoder
        provider.decoder = replacementDecoder
        #expect(provider.encoder === replacementEncoder)
        #expect(provider.decoder === replacementDecoder)

        let replacementRequest = try provider.createUrlRequest(httpMethod: "POST", path: "/test", body: fixture)
        let replacementBody = try #require(replacementRequest.httpBody)
        #expect(String(data: replacementBody, encoding: .utf8) == #"{"camel_case":"configured"}"#)
        #expect(try provider.decoder.decode(MutableCoderFixture.self, from: replacementBody) == fixture)
    }
}
