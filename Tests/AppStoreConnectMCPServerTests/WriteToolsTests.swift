import Foundation
import MCP
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectMCPServer

/// Covers the opt-in write tools: the gate itself, and the request bodies the
/// handlers put on the wire.
@Suite("WriteTools (MCP)", .serialized)
struct WriteToolsTests {
    private func text(_ result: CallTool.Result) -> String {
        for content in result.content {
            if case .text(let value, _, _) = content { return value }
        }
        return ""
    }

    /// Invokes a write handler directly. Dispatch consults the catalog, which is built
    /// from the process environment, so a test cannot enable writes through it.
    private func callWrite(
        _ name: String,
        _ arguments: [String: Value],
        _ responses: [MCPMockURLProtocol.Canned]
    ) async throws -> CallTool.Result {
        let spec = try #require(WriteTools.specsByName[name])
        let client = makeMockMCPClient(responses)
        return try await spec.handler(ToolArguments(arguments), { client })
    }

    // MARK: - The gate

    @Test("Writes are off unless the environment opts in, and only for a truthy value")
    func gateReadsEnvironment() {
        #expect(!WriteTools.isEnabled([:]))
        #expect(!WriteTools.isEnabled(["ASC_ENABLE_WRITES": "0"]))
        #expect(!WriteTools.isEnabled(["ASC_ENABLE_WRITES": "false"]))
        #expect(!WriteTools.isEnabled(["ASC_ENABLE_WRITES": ""]))
        for truthy in ["1", "true", "TRUE", "yes"] {
            #expect(WriteTools.isEnabled(["ASC_ENABLE_WRITES": truthy]), "\(truthy) should enable writes")
        }
    }

    @Test("The default catalog is entirely read-only; enabling writes adds them")
    func catalogDependsOnTheGate() {
        let readOnly = CITools.specs(writesEnabled: false)
        let everySpecIsReadOnly = readOnly.allSatisfy(\.isReadOnly)
        #expect(everySpecIsReadOnly, "a default deployment advertises no write tools")
        #expect(!readOnly.map(\.name).contains("asc_submit_for_review"))

        let withWrites = CITools.specs(writesEnabled: true)
        #expect(withWrites.count == readOnly.count + WriteTools.specs.count)
        let writeNames = Set(WriteTools.specs.map(\.name))
        for spec in withWrites where writeNames.contains(spec.name) {
            #expect(!spec.isReadOnly)
            #expect(spec.tool.annotations.readOnlyHint == false)
            #expect(spec.tool.annotations.destructiveHint == true)
        }
        // Names must stay unique once both halves are concatenated.
        #expect(Set(withWrites.map(\.name)).count == withWrites.count)
    }

    @Test("Calling a disabled write tool explains how to enable it, not 'unknown tool'")
    func disabledWriteToolExplainsItself() async throws {
        // The suite runs without ASC_ENABLE_WRITES, so this is the real dispatch path.
        let result = try await CITools.dispatch(name: "asc_submit_for_review", arguments: [:]) {
            throw ASCError.invalidConfiguration(reason: "no client in this test")
        }
        #expect(result.isError == true)
        #expect(text(result).contains("ASC_ENABLE_WRITES"))
        #expect(!text(result).contains("Unknown tool"))

        let unknown = try await CITools.dispatch(name: "asc_not_a_tool", arguments: [:]) {
            throw ASCError.invalidConfiguration(reason: "no client in this test")
        }
        #expect(text(unknown).contains("Unknown tool"))
    }

    // MARK: - Handlers

    @Test("asc_ci_start_build posts the workflow relationship, and the git ref when given")
    func startBuild() async throws {
        let result = try await callWrite(
            "asc_ci_start_build",
            ["workflow_id": .string("wf-1"), "git_reference_id": .string("ref-1"), "clean": .bool(true)],
            [jsonCanned(["data": ["id": "run-1", "attributes": ["number": 42]]])]
        )
        #expect(text(result).contains("run-1"))

        let body = try #require(MCPMockURLProtocol.lastRequestBody())
        let data = try #require(body["data"] as? [String: Any])
        #expect(data["type"] as? String == "ciBuildRuns")
        #expect((data["attributes"] as? [String: Any])?["clean"] as? Bool == true)
        let relationships = try #require(data["relationships"] as? [String: Any])
        let workflow = (relationships["workflow"] as? [String: Any])?["data"] as? [String: Any]
        #expect(workflow?["id"] as? String == "wf-1")
        let reference = (relationships["sourceBranchOrTag"] as? [String: Any])?["data"] as? [String: Any]
        #expect(reference?["type"] as? String == "scmGitReferences")
        // Apple rejects a null relationship rather than ignoring it.
        #expect(relationships["buildRun"] == nil)
    }

    @Test("asc_ci_rerun_build points at the previous run so the same commit is built")
    func rerunBuild() async throws {
        _ = try await callWrite(
            "asc_ci_rerun_build",
            ["build_run_id": .string("run-9")],
            [jsonCanned(["data": ["id": "run-10"]])]
        )

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        let relationships = try #require(data["relationships"] as? [String: Any])
        let buildRun = (relationships["buildRun"] as? [String: Any])?["data"] as? [String: Any]
        #expect(buildRun?["id"] as? String == "run-9")
        #expect(relationships["workflow"] == nil)
        // `clean` was not asked for, so it must not be sent at all.
        #expect(data["attributes"] == nil)
    }

    @Test("asc_update_whats_new patches the existing localization for the locale")
    func updateWhatsNew() async throws {
        let result = try await callWrite(
            "asc_update_whats_new",
            ["bundle_id": .string("com.example.app"), "locale": .string("en-US"), "text": .string("Bug fixes.")],
            [
                jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                jsonCanned(
                    ["data": [["id": "v1", "attributes": ["versionString": "1.4.0", "appVersionState": "PREPARE_FOR_SUBMISSION"]]]],
                    pathContains: "appStoreVersions"),
                jsonCanned(["data": [["id": "loc-1", "attributes": ["locale": "en-US"]]]], pathContains: "appStoreVersionLocalizations?"),
                jsonCanned(["data": ["id": "loc-1"]], pathContains: "appStoreVersionLocalizations/loc-1"),
            ]
        )
        #expect(text(result).contains("v1"))

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        // camelCase on the wire, in both directions.
        #expect((data["attributes"] as? [String: Any])?["whatsNew"] as? String == "Bug fixes.")
    }

    @Test("asc_update_version_localization patches only the fields it was given")
    func updateVersionLocalization() async throws {
        let result = try await callWrite(
            "asc_update_version_localization",
            [
                "bundle_id": .string("com.example.app"), "locale": .string("en-US"),
                "keywords": .string("goals,journal,sleep"),
            ],
            [
                jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                jsonCanned(
                    ["data": [["id": "v1", "attributes": ["versionString": "1.4.0", "appVersionState": "PREPARE_FOR_SUBMISSION"]]]],
                    pathContains: "appStoreVersions"),
                jsonCanned(["data": [["id": "loc-1", "attributes": ["locale": "en-US"]]]], pathContains: "appStoreVersionLocalizations?"),
                jsonCanned(["data": ["id": "loc-1"]], pathContains: "appStoreVersionLocalizations/loc-1"),
            ]
        )
        #expect(text(result).contains("v1"))

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        let attributes = try #require(data["attributes"] as? [String: Any])
        #expect(attributes["keywords"] as? String == "goals,journal,sleep")
        #expect(attributes["description"] == nil)
        #expect(attributes["promotionalText"] == nil)
    }

    @Test("asc_update_version_localization rejects a call with no fields to change")
    func updateVersionLocalizationRequiresAField() async throws {
        do {
            _ = try await callWrite(
                "asc_update_version_localization",
                ["bundle_id": .string("com.example.app"), "locale": .string("en-US")],
                []
            )
            Issue.record("expected a configuration error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("description"))
        }
    }

    @Test("asc_update_app_info_localization patches the subtitle at the app-info level")
    func updateAppInfoLocalization() async throws {
        let result = try await callWrite(
            "asc_update_app_info_localization",
            ["bundle_id": .string("com.example.app"), "locale": .string("en-US"), "subtitle": .string("New Subtitle")],
            [
                jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                jsonCanned(["data": [["id": "info-1", "attributes": ["state": "PREPARE_FOR_SUBMISSION"]]]], pathContains: "appInfos"),
                jsonCanned(["data": [["id": "ail-1", "attributes": ["locale": "en-US"]]]], pathContains: "appInfoLocalizations?"),
                jsonCanned(["data": ["id": "ail-1"]], pathContains: "appInfoLocalizations/ail-1"),
            ]
        )
        #expect(text(result).contains("info-1"))

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        let attributes = try #require(data["attributes"] as? [String: Any])
        #expect(attributes["subtitle"] as? String == "New Subtitle")
        #expect(attributes["name"] == nil)
    }

    @Test("asc_submit_for_review explains itself when there is no version and none was named")
    func submitWithoutVersion() async throws {
        do {
            _ = try await callWrite(
                "asc_submit_for_review",
                ["bundle_id": .string("com.example.app"), "use_attached_build": .bool(true)],
                [
                    jsonCanned(
                        ["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                    jsonCanned(["data": []], pathContains: "appStoreVersions"),
                ]
            )
            Issue.record("expected a configuration error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("version_string"))
        }
    }

    @Test("asc_submit_for_review sends nothing until it is told which build to submit")
    func submitNeedsBuildChoice() async throws {
        let choices: [[String: Value]] = [
            [:], ["use_attached_build": .bool(false)], ["build_id": .string("")],
            ["build_id": .string("b-1"), "use_attached_build": .bool(true)],
        ]
        for choice in choices {
            do {
                _ = try await callWrite(
                    "asc_submit_for_review", choice.merging(["bundle_id": .string("com.example.app")]) { $1 }, [])
                Issue.record("expected \(choice) to be refused")
            } catch let error as ASCError {
                #expect(error.localizedDescription.contains("build_id"))
                #expect(error.localizedDescription.contains("use_attached_build"))
            }
            #expect(MCPMockURLProtocol.observedRequests().isEmpty)
        }
    }

    @Test("asc_submit_for_review attaches 'build_id', and leaves an attached build alone", arguments: [true, false])
    func submitBuildChoice(attaches: Bool) async throws {
        let choice: [String: Value] = attaches ? ["build_id": .string("b-1")] : ["use_attached_build": .bool(true)]
        _ = try await callWrite(
            "asc_submit_for_review", choice.merging(["bundle_id": .string("com.example.app")]) { $1 },
            [
                jsonCanned(["data": [String: String]()], pathContains: "/relationships/build"),
                jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                jsonCanned(
                    ["data": [["id": "v-1", "attributes": ["appVersionState": "PREPARE_FOR_SUBMISSION"]]]],
                    pathContains: "/v1/apps/app-1/appStoreVersions"),
                jsonCanned(["data": ["id": "v-1"]], pathContains: "/v1/appStoreVersions/v-1"),
                jsonCanned(["data": [String]()], pathContains: "/v1/reviewSubmissions?"),
                jsonCanned(["data": ["id": "s-1"]]), jsonCanned(["data": ["id": "i-1"]]), jsonCanned(["data": ["id": "s-1"]]),
            ])

        let urls = MCPMockURLProtocol.observedRequests().map(\.url)
        #expect(urls.contains { $0.hasSuffix("/v1/appStoreVersions/v-1/relationships/build") } == attaches)
        #expect(urls.last?.hasSuffix("/v1/reviewSubmissions/s-1") == true)
    }

    @Test("asc_create_analytics_report_request defaults to an ongoing subscription")
    func createAnalyticsRequest() async throws {
        _ = try await callWrite(
            "asc_create_analytics_report_request",
            ["app_id": .string("123")],
            [jsonCanned(["data": ["id": "req-1", "attributes": ["accessType": "ONGOING"]]])]
        )
        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        #expect((data["attributes"] as? [String: Any])?["accessType"] as? String == "ONGOING")
    }

    @Test("asc_respond_to_review posts the reply text against the review")
    func respondToReview() async throws {
        let result = try await callWrite(
            "asc_respond_to_review",
            ["review_id": .string("rev-1"), "text": .string("Thanks, fixed in 2.1!")],
            [
                jsonCanned(
                    [
                        "data": [
                            "id": "resp-1",
                            "attributes": ["responseBody": "Thanks, fixed in 2.1!", "state": "PENDING_PUBLISH"],
                        ]
                    ],
                    statusCode: 201
                )
            ]
        )
        #expect(text(result).contains("PENDING_PUBLISH"))

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        #expect(data["type"] as? String == "customerReviewResponses")
        #expect((data["attributes"] as? [String: Any])?["responseBody"] as? String == "Thanks, fixed in 2.1!")
        let review = (data["relationships"] as? [String: Any])?["review"] as? [String: Any]
        let identifier = review?["data"] as? [String: Any]
        #expect(identifier?["type"] as? String == "customerReviews")
        #expect(identifier?["id"] as? String == "rev-1")
    }

    @Test("asc_add_build_to_beta_group links the build and survives Apple's empty 204")
    func addBuildToBetaGroup() async throws {
        let result = try await callWrite(
            "asc_add_build_to_beta_group",
            ["beta_group_id": .string("grp-1"), "build_id": .string("bld-7")],
            [.init(statusCode: 204, body: Data(), pathContains: "/v1/betaGroups/grp-1/relationships/builds")]
        )
        #expect(result.isError != true)
        #expect(text(result).contains("\"buildID\":\"bld-7\""))

        let linkages = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [[String: Any]])
        #expect(linkages.count == 1)
        #expect(linkages.first?["type"] as? String == "builds")
        #expect(linkages.first?["id"] as? String == "bld-7")
    }

    @Test("asc_invite_beta_tester creates the tester in the group and omits names not given")
    func inviteBetaTester() async throws {
        let result = try await callWrite(
            "asc_invite_beta_tester",
            ["email": .string("tester@example.com"), "beta_group_id": .string("grp-1")],
            [
                jsonCanned(
                    ["data": ["id": "tst-1", "attributes": ["email": "tester@example.com", "state": "INVITED"]]],
                    statusCode: 201
                )
            ]
        )
        #expect(text(result).contains("INVITED"))

        let data = try #require(MCPMockURLProtocol.lastRequestBody()?["data"] as? [String: Any])
        #expect(data["type"] as? String == "betaTesters")
        let attributes = try #require(data["attributes"] as? [String: Any])
        #expect(attributes["email"] as? String == "tester@example.com")
        #expect(attributes["firstName"] == nil)
        #expect(attributes["first_name"] == nil)
        let groups = ((data["relationships"] as? [String: Any])?["betaGroups"] as? [String: Any])?["data"]
        let group = (groups as? [[String: Any]])?.first
        #expect(group?["type"] as? String == "betaGroups")
        #expect(group?["id"] as? String == "grp-1")
    }
}

@Test("Confirmations bind the exact arguments and reject replay")
func writeConfirmation() async throws {
    let gate = WriteConfirmation()
    var call = CallTool.Parameters(name: "asc_submit_for_review", arguments: ["version_id": "one"])
    #expect(try await gate.check(call, supported: false)?.isError == true)
    let prompt = try await gate.check(call, supported: true)
    guard case .requests(_, let token) = prompt?.inputRequirement else {
        Issue.record("Missing approval challenge")
        return
    }
    call.requestState = token
    call.inputResponses = ["approval": .elicitation(.init(action: .accept, content: ["confirm": true]))]
    #expect(try await gate.check(call, supported: true) == nil)
    #expect(try await gate.check(call, supported: true)?.isError == true)
    call.requestState = nil
    call.inputResponses = nil
    guard case .requests(_, let next) = try await gate.check(call, supported: true)?.inputRequirement else {
        Issue.record("Missing second challenge")
        return
    }
    call.requestState = next
    call.arguments = ["version_id": "two"]
    call.inputResponses = ["approval": .elicitation(.init(action: .accept, content: ["confirm": true]))]
    #expect(try await gate.check(call, supported: true)?.isError == true)
}

private func challenge(_ gate: WriteConfirmation, _ call: CallTool.Parameters) async throws -> String? {
    guard case .requests(_, let token) = try await gate.check(call, supported: true)?.inputRequirement else {
        Issue.record("Missing approval challenge")
        return nil
    }
    return token
}

@Test(
    "A declined, cancelled, unticked or missing answer cancels the write",
    arguments: [
        CreateElicitation.Result(action: .decline), CreateElicitation.Result(action: .cancel),
        CreateElicitation.Result(action: .accept, content: ["confirm": false]), CreateElicitation.Result(action: .accept, content: [:]),
    ])
func confirmationRefusals(answer: CreateElicitation.Result) async throws {
    let gate = WriteConfirmation()
    var call = CallTool.Parameters(name: "asc_submit_for_review", arguments: ["version_id": "one"])
    call.requestState = try await challenge(gate, call)
    call.inputResponses = ["approval": .elicitation(answer)]
    let result = try await gate.check(call, supported: true)
    #expect(result?.isError == true)
    #expect(result?.content.first?.text?.contains("Write cancelled") == true)
}

@Test("An expired confirmation, or one for another tool, cannot be redeemed")
func confirmationExpiryAndTool() async throws {
    let expired = WriteConfirmation(lifetime: .zero)
    var call = CallTool.Parameters(name: "asc_submit_for_review", arguments: ["version_id": "one"])
    call.requestState = try await challenge(expired, call)
    call.inputResponses = ["approval": .elicitation(.init(action: .accept, content: ["confirm": true]))]
    #expect(try await expired.check(call, supported: true)?.isError == true)

    let gate = WriteConfirmation()
    var other = CallTool.Parameters(name: "asc_submit_for_review", arguments: ["version_id": "one"])
    other.requestState = try await challenge(gate, other)
    other.name = "asc_ci_start_build"
    other.inputResponses = ["approval": .elicitation(.init(action: .accept, content: ["confirm": true]))]
    #expect(try await gate.check(other, supported: true)?.isError == true)
}

@Test("ASC_CONFIRM_WRITES reads the write switch's spellings and refuses anything else")
func confirmationSwitch() throws {
    for value in ["1", "true", "YES", " yes "] {
        #expect(try WriteTools.confirmationRequired(["ASC_CONFIRM_WRITES": value]))
    }
    for value in ["0", "false", "No", "", "  "] {
        #expect(try !WriteTools.confirmationRequired(["ASC_CONFIRM_WRITES": value]))
    }
    #expect(try !WriteTools.confirmationRequired([:]))
    for value in ["on", "2", "enabled"] {
        #expect(throws: ASCError.self) { try WriteTools.confirmationRequired(["ASC_CONFIRM_WRITES": value]) }
    }
}
