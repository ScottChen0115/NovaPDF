import XCTest
@testable import NovaPDF

final class MarkdownReplyTests: XCTestCase {
    func testChineseTutorialWithInterleavedExamples() throws {
        let blocks = ReplyBlock.parse("""
        1. **默认索引**
        ```python
        s1 = pd.Series([10, 20])
        ```
        2. **自定义索引**
        ```python
        s2 = pd.Series([10, 20],
                       index=['first', 'second'])
        ```
        用 `s2['first']` 取值。

        ## 容易忽略的细节

        - 索引长度必须一致。
        """)
        XCTAssertEqual(blocks.map(\.marker), ["1.", nil, "2.", nil, nil, nil, "•"])
        XCTAssertEqual(blocks.map(\.style), [.paragraph, .code("python"), .paragraph, .code("python"), .paragraph, .heading(2), .paragraph])
        XCTAssertEqual(String(blocks[0].content.characters), "默认索引")
        XCTAssertTrue(blocks[0].content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(blocks[4].content.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertEqual(String(blocks[3].content.characters), "s2 = pd.Series([10, 20],\n               index=['first', 'second'])\n")
    }

    func testStreamingCodeBeforeAndAfterClosingFence() throws {
        let partial = "示例：\n\n```python\n    print('**原样**')"
        let open = try XCTUnwrap(ReplyBlock.parse(partial).last)
        let complete = ReplyBlock.parse(partial + "\n```\n\n下一段")
        XCTAssertEqual(open.style, .code("python"))
        XCTAssertEqual(open.content, complete[1].content)
        XCTAssertEqual(String(open.content.characters), "    print('**原样**')\n")
        XCTAssertEqual(complete.last.map { String($0.content.characters) }, "下一段")
    }
}
