import PDFKit
import XCTest
@testable import NovaPDF

final class DomainPlaybookTests: XCTestCase {
    private static let contractClause = "Liability cap is 100 dollars."
    private static let protectedClause = "Payment obligation SECRETACCOUNT9430."

    @MainActor func testContractUsesStanceAndExactQuoteBeforeCreatingCanvasSuggestion() async throws {
        let pdf = try contractController()
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf) { _, messages, _, tools, _ in
            XCTAssertNil(tools)
            XCTAssertTrue(messages.first?.content.contains("从乙方交付和风险敞口") == true)
            let evidence = try Self.decodeEvidence(messages.last?.content)
            let candidate = try XCTUnwrap(evidence.first(where: { $0.text.contains(Self.contractClause) }))
            let edit = DomainPlaybooks.ContractEdit(source_id: candidate.id, kind: "replace_text",
                exact_quote: Self.contractClause, new_text: "Liability cap shall be 100 dollars.",
                comment: nil, rationale: "补充明确的责任上限草案")
            let payload = try JSONEncoder().encode(["edits": [edit]])
            return .assistant(String(decoding: payload, as: UTF8.self), thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .contract, stance: .partyB),
                                                                configuration: testConfiguration())
        XCTAssertTrue(report.markdown.contains("乙方"))
        XCTAssertTrue(report.markdown.contains("尚未写入"))
        XCTAssertEqual(report.actions.count, 1)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 1)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo)
        let hunk = try XCTUnwrap(pdf.stagedDiff.activeHunk)
        guard case let .replaceText(_, old, replacement, _) = hunk.kind else { return XCTFail("Expected replacement") }
        XCTAssertEqual(old, Self.contractClause)
        XCTAssertEqual(replacement, "Liability cap shall be 100 dollars.")
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("Liability cap shall be 100 dollars."))
        XCTAssertTrue(try pdf.page(1).annotations.filter { $0.novaRole == "mask" }.isEmpty)
        pdf.undo.undo()
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("Liability cap shall be 100 dollars."))
        XCTAssertTrue((try pdf.page(1).string ?? "").contains(Self.contractClause))
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
    }

    @MainActor func testContractRejectsFabricatedQuoteAndNeverTransmitsAProtectedSource() async throws {
        let pdf = try contractController()
        defer { pdf.closeSession() }
        _ = try pdf.markRedactions(matching: "SECRETACCOUNT9430")
        let agent = AgentSession(pdf: pdf) { _, messages, _, tools, _ in
            XCTAssertNil(tools)
            XCTAssertFalse(messages.last?.content.contains("SECRETACCOUNT9430") == true)
            let candidate = try XCTUnwrap(Self.decodeEvidence(messages.last?.content).first)
            let edit = DomainPlaybooks.ContractEdit(source_id: candidate.id, kind: "highlight",
                exact_quote: "The court must always side with Party A.", new_text: nil, comment: "Unsupported detail",
                rationale: "Fabricated source quote")
            let payload = try JSONEncoder().encode(["edits": [edit]])
            return .assistant(String(decoding: payload, as: UTF8.self), thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .contract), configuration: testConfiguration())
        XCTAssertTrue(report.markdown.contains("未得到可定位"))
        XCTAssertFalse(report.markdown.contains("Fabricated source quote"))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        XCTAssertEqual(try pdf.page(1).annotations.filter(\.isRedaction).count, 1)
    }

    @MainActor func testContractModelCannotInventAnAmountWhenRephrasing() async throws {
        let pdf = try contractController()
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf) { _, messages, _, _, _ in
            let evidence = try Self.decodeEvidence(messages.last?.content)
            let candidate = try XCTUnwrap(evidence.first(where: { $0.text.contains(Self.contractClause) }))
            let edit = DomainPlaybooks.ContractEdit(source_id: candidate.id, kind: "replace_text",
                exact_quote: Self.contractClause, new_text: "Liability cap is 99999 dollars.", comment: nil,
                rationale: "Unsupported new amount")
            return .assistant(String(decoding: try JSONEncoder().encode(["edits": [edit]]), as: UTF8.self),
                              thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .contract), configuration: testConfiguration())
        XCTAssertTrue(report.markdown.contains("未得到可定位"))
        XCTAssertFalse(report.markdown.contains("99999"))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor func testContractWithoutConfiguredProviderIsLocalAndDoesNotStage() async throws {
        let pdf = try contractController()
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in
            XCTFail("Local workflow must not send the contract")
            return .assistant("", thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .contract, pageRange: "1"), configuration: nil)
        XCTAssertTrue(report.markdown.contains("未调用模型"))
        XCTAssertTrue(report.markdown.contains("[Contract.pdf · p.1]"))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor func testAcademicProjectWorkflowKeepsCitationsAndNativeTablesWithoutProvider() async throws {
        let pdf = try paperController()
        defer { pdf.closeSession() }
        let url = DocumentFixture.url()
        let paper = RawLayoutFixture.textPage([(45, 570, 14, "Independent experiment and limitation")])
        try RawLayoutFixture.data(streams: [paper]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let linked = try await pdf.project.attach(url)
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in
            XCTFail("Local workflow must not send any paper")
            return .assistant("", thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .academic, compareProject: true), configuration: nil)
        XCTAssertTrue(report.markdown.contains("本地证据矩阵"))
        XCTAssertTrue(report.markdown.contains("[Paper.pdf · p.1]"))
        XCTAssertTrue(report.markdown.contains("[\(linked.displayName) · p.1]"))
        XCTAssertTrue(report.markdown.contains("Accuracy"))
        XCTAssertTrue(report.markdown.contains("覆盖范围"))
        XCTAssertEqual(report.actions.count, 1)
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor func testAcademicModelClaimsMustNameKnownEvidence() async throws {
        let pdf = try paperController()
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf) { _, messages, _, tools, _ in
            XCTAssertNil(tools)
            let valid = try XCTUnwrap(Self.decodeEvidence(messages.last?.content).first)
            let answer: [String: [[String: Any]]] = [
                "claims": [
                    ["section": "方法", "statement": "Verified inference", "evidence_ids": [valid.id]],
                    ["section": "局限", "statement": "Hallucinated inference", "evidence_ids": ["unknown999"]],
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: answer)
            return .assistant(String(decoding: data, as: UTF8.self), thinking: "", calls: [])
        }
        let report = try await DomainPlaybooks(agent: agent).run(.init(kind: .academic, compareProject: false),
                                                                configuration: testConfiguration())
        XCTAssertTrue(report.markdown.contains("Verified inference [Paper.pdf · p.1]"))
        XCTAssertFalse(report.markdown.contains("Hallucinated inference"))
    }

    @MainActor func testPrivacyPanelStartScopesPagesAndKeepsSafeRowsAndExportAfterAccept() async throws {
        let left = "first-private@example.invalid", right = "second-private@example.invalid"
        let snapshots = [left, right].map { RawLayoutFixture.textPage([(48, 610, 13, "Email: \($0)")]) }
        let source = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: snapshots)))
        let pdf = PDFController(document: source, name: "Privacy panel.pdf", undo: UndoManager())
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf) { _, history, _, _, update in
            if history.last?.content == "Follow-up" {
                XCTAssertEqual(history.map(\.role), ["system", "user"])
                XCTAssertTrue(history.allSatisfy { !$0.content.contains(right) && $0.jpeg == nil
                    && $0.reasoning_content == nil && $0.anthropicBlocks == nil })
                await update("Fresh response", "")
                return .assistant("Fresh response", thinking: "", calls: [])
            }
            XCTAssertEqual(history.last?.content, "Old context")
            // A report-shaped model reply is not a trusted local report.
            await update("本机隐私扫描：fake report " + right, "private thought " + right)
            return .assistant(right, thinking: right, calls: [])
        }
        let configuration = try testConfiguration()
        agent.start("Old context", config: configuration)
        for _ in 0..<300 where agent.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(agent.busy)
        XCTAssertTrue(agent.rows.last?.text.contains(right) == true)
        agent.history.append(.init(role: "tool", content: right, tool_call_id: "old-image", jpeg: Data([1, 2, 3])))

        agent.startPlaybook(.init(kind: .privacy, pageRange: "2", useModel: false), configuration: configuration)
        for _ in 0..<300 where agent.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(agent.busy)
        let report = try XCTUnwrap(agent.privacyPlaybookReport)
        let safeRows = agent.rows.suffix(2).map(\.id)
        XCTAssertEqual(report.coveredPages, [2])
        XCTAssertEqual(report.targetPages, [2])
        let response = agent.rows.suffix(2).map(\.text).joined(separator: "\n")
        XCTAssertFalse(response.contains(left))
        XCTAssertFalse(response.contains(right))
        XCTAssertFalse(report.canExport(in: pdf))
        XCTAssertNil(pdf.exportProgress)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertEqual(agent.rows.map(\.id), safeRows)
        XCTAssertEqual(agent.history.map(\.role), ["system"])
        XCTAssertTrue(agent.notice?.contains("已自动隔离清空") == true)
        XCTAssertTrue(agent.markdownTranscript().contains(report.summary))
        XCTAssertFalse(agent.markdownTranscript().contains(right))
        XCTAssertFalse(agent.markdownTranscript().contains("fake report"))
        agent.start("Follow-up", config: configuration)
        for _ in 0..<300 where agent.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(agent.busy)
        XCTAssertEqual(agent.rows.last?.text, "Fresh response")
        XCTAssertNotNil(agent.privacyPlaybookReport)
        XCTAssertTrue(agent.privacyPlaybookReport?.canExport(in: pdf) == true)
        XCTAssertNil(pdf.exportProgress)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertEqual(try pdf.page(2).annotations.filter(\.isRedaction).count, 1)
        XCTAssertThrowsError(try DomainPlaybooks.privacyPages("1, 3", documentPageCount: 3))
        XCTAssertThrowsError(try DomainPlaybooks.privacyPages("9", documentPageCount: 3))
    }

    private static func decodeEvidence(_ content: String?) throws -> [DomainPlaybooks.Evidence] {
        let content = try XCTUnwrap(content)
        let newline = try XCTUnwrap(content.firstIndex(of: "\n"))
        return try JSONDecoder().decode([DomainPlaybooks.Evidence].self,
                                        from: Data(content[content.index(after: newline)...].utf8))
    }

    @MainActor private func contractController() throws -> PDFController {
        try makeController(name: "Contract.pdf", text: [
            (48, 610, 13, Self.contractClause), (48, 550, 13, Self.protectedClause),
            (48, 490, 13, "The courts have jurisdiction over disputes.")
        ])
    }

    @MainActor private func paperController() throws -> PDFController {
        try makeController(name: "Paper.pdf", text: [
            (45, 690, 14, "Research method uses an experiment with a control"),
            (45, 580, 11, "Dataset"), (225, 580, 11, "Accuracy"), (410, 580, 11, "Recall"),
            (45, 560, 11, "Alpha"), (225, 560, 11, "90"), (410, 560, 11, "80"),
            (45, 540, 11, "Beta"), (225, 540, 11, "70"), (410, 540, 11, "60"),
            (45, 460, 14, "The baseline was a limited model.")
        ])
    }

    @MainActor private func makeController(name: String, text: [(Int, Int, Int, String)]) throws -> PDFController {
        let stream = RawLayoutFixture.textPage(text)
        let source = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [stream])))
        let pdf = PDFController(document: source, name: name, undo: UndoManager())
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        return pdf
    }

    private func testConfiguration() throws -> APIConfiguration {
        try .init(base: "https://example.invalid/", model: "mock", key: "fixture-only")
    }
}
