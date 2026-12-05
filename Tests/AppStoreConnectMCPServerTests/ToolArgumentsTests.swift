import AppStoreConnectMCPSDK
import Foundation
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectMCPServer

/// Covers how tool arguments are read: the coercions a model commonly needs are
/// accepted, and any other present-but-wrong-typed value is refused by name rather
/// than read as absent.
@Suite("ToolArguments (MCP)")
struct ToolArgumentsTests {
    private func message(_ body: () throws -> Void) -> String {
        do {
            try body()
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    @Test("null and an empty string mean 'not provided' for every accessor")
    func nullAndEmptyAreAbsent() throws {
        for value in [Value.null, .string("")] {
            let arguments = ToolArguments(["x": value])
            #expect(try arguments.string("x") == nil)
            #expect(try arguments.int("x", default: 9) == 9)
            #expect(try arguments.bool("x") == false)
            #expect(try arguments.queryParameters("x").isEmpty)
            #expect(throws: ASCError.self) { _ = try arguments.require("x") }
        }
        let absent = ToolArguments([:])
        #expect(try absent.string("x") == nil)
        #expect(try absent.int("x", default: 9) == 9)
        #expect(try absent.bool("x") == false)
        #expect(message { _ = try absent.require("x") }.contains("Missing required argument 'x'"))
    }

    @Test("A string argument accepts a string and an integral number")
    func stringCoercions() throws {
        let arguments = ToolArguments([
            "s": .string("abc"), "i": .int(1_234_567_890), "d": .double(42), "neg": .int(-3),
        ])
        #expect(try arguments.string("s") == "abc")
        #expect(try arguments.string("i") == "1234567890")
        #expect(try arguments.string("d") == "42")
        #expect(try arguments.string("neg") == "-3")
        #expect(try arguments.require("i") == "1234567890")
    }

    @Test(
        "A string argument refuses a boolean, a fractional number, an array and an object",
        arguments: [Value.bool(true), .double(1.5), .array([.string("a")]), .object(["a": .string("b")])]
    )
    func stringRefusals(value: Value) {
        let arguments = ToolArguments(["app_id": value])
        let refusal = message { _ = try arguments.string("app_id") }
        #expect(refusal.contains("Argument 'app_id' must be a string"), "\(refusal)")
        #expect(message { _ = try arguments.require("app_id") }.contains("must be a string"))
    }

    @Test("An integer argument accepts an integer, an integral double and a numeric string")
    func integerCoercions() throws {
        let arguments = ToolArguments([
            "i": .int(5), "d": .double(7), "s": .string("12"), "padded": .string(" 3 "), "big": .string("900"),
        ])
        #expect(try arguments.int("i", default: 1) == 5)
        #expect(try arguments.int("d", default: 1) == 7)
        #expect(try arguments.int("s", default: 1) == 12)
        #expect(try arguments.int("padded", default: 1) == 3)
        #expect(try arguments.int("big", default: 1) == 200, "a numeric string is clamped like a number")
    }

    @Test(
        "An integer argument refuses a fraction, a word, a boolean, an array and an object",
        arguments: [
            Value.double(2.5), .string("five"), .string("5.0"), .bool(true), .array([.int(1)]), .object([:]),
        ]
    )
    func integerRefusals(value: Value) {
        let refusal = message { _ = try ToolArguments(["limit": value]).int("limit", default: 20) }
        #expect(refusal.contains("Argument 'limit' must be an integer"), "\(refusal)")
    }

    @Test("A boolean argument accepts a boolean and the strings true and false in any case")
    func booleanCoercions() throws {
        let arguments = ToolArguments([
            "t": .bool(true), "f": .bool(false), "ts": .string("true"), "fs": .string("FALSE"), "mixed": .string("True"),
        ])
        #expect(try arguments.bool("t"))
        #expect(try !arguments.bool("f"))
        #expect(try arguments.bool("ts"))
        #expect(try !arguments.bool("fs"))
        #expect(try arguments.bool("mixed"))
    }

    @Test(
        "A boolean argument refuses a number, any other string, an array and an object",
        arguments: [Value.int(1), .int(0), .double(1), .string("yes"), .string("1"), .array([]), .object([:])]
    )
    func booleanRefusals(value: Value) {
        let refusal = message { _ = try ToolArguments(["failed_only": value]).bool("failed_only") }
        #expect(refusal.contains("Argument 'failed_only' must be a boolean"), "\(refusal)")
    }

    @Test("A refusal says what was received, without echoing a long value in full")
    func refusalDescribesTheValue() {
        let long = String(repeating: "x", count: 100)
        let refusal = message { _ = try ToolArguments(["limit": .string(long)]).int("limit", default: 1) }
        #expect(refusal.contains("got the string \"\(String(repeating: "x", count: 40))…\""))
        #expect(message { _ = try ToolArguments(["s": .bool(false)]).string("s") }.contains("got the boolean false"))
        #expect(message { _ = try ToolArguments(["s": .double(0.5)]).string("s") }.contains("got the number 0.5"))
        #expect(message { _ = try ToolArguments(["s": .array([])]).string("s") }.contains("got an array"))
        #expect(message { _ = try ToolArguments(["s": .object([:])]).string("s") }.contains("got an object"))
    }

    @Test("Query parameters render numbers, booleans and arrays as a query string expects")
    func queryParameterRendering() throws {
        let arguments = ToolArguments([
            "query": .object([
                "limit": .int(5),
                "whole": .double(2),
                "ratio": .double(0.25),
                "flag": .bool(true),
                "fields[apps]": .array([.string("name"), .int(1), .bool(false)]),
                "empty": .array([]),
                "gone": .null,
            ])
        ])
        let query = try arguments.queryParameters("query")
        #expect(
            query == [
                "limit": "5", "whole": "2", "ratio": "0.25", "flag": "true", "fields[apps]": "name,1,false",
            ]
        )
    }

    @Test("A query string with no name on a pair, or no pairs at all, is refused")
    func queryStringRefusals() {
        for raw in ["=5", "?", "&&", "limit"] {
            let refusal = message { _ = try ToolArguments(["query": .string(raw)]).queryParameters("query") }
            #expect(refusal.contains("Argument 'query' must be a JSON object"), "\(raw): \(refusal)")
        }
        let parsed = try? ToolArguments(["query": .string("a=1&b=&c=x%20y")]).queryParameters("query")
        #expect(parsed == ["a": "1", "b": "", "c": "x y"])
    }
}
