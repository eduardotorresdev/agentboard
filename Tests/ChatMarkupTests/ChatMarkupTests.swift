@testable import ChatMarkup
import SwiftUI
import Testing

struct ChatMarkupTests {
    private let style = ChatMarkup.Style(muted: .gray, code: .white, codeFill: .black, tagFill: .blue, size: 15, codeSize: 13)


    @Test func typingAnAtOffersTheNamesThatFit() {
        #expect(ChatMention.query(in: "hi @Cl") == "Cl")
        #expect(ChatMention.query(in: "@") == "")
        #expect(ChatMention.query(in: "me@cl") == nil)
        #expect(ChatMention.query(in: "@Claude done\nnext") == nil)
        #expect(ChatMention.matches("cl", in: ["Claude", "Claude 2", "Codex"]) == ["Claude", "Claude 2"])
        #expect(ChatMention.matches("Codex", in: ["Codex"]).isEmpty)
        #expect(ChatMention.complete("hi @Cl", with: "Claude 2") == "hi @Claude 2 ")
    }

    /// `@` and a whole agent name, then a space, makes a tag; messages show each mention as one.
    @Test func mentionsBecomeTags() {
        let names = ["Claude", "Claude 2", "Codex"]
        #expect(ChatMention.finished("hi @claude", names: names)?.name == "Claude")
        #expect(ChatMention.finished("hi @Claude 2", names: names)?.name == "Claude 2")
        #expect(ChatMention.finished("hi@Claude", names: names) == nil)
        #expect(ChatMention.finished("hi @Cla", names: names) == nil)
        let parts = ChatMention.segments("@codex and @CLAUDE 2, not me@Claude or @Claudette", names: names)
        #expect(parts.map(\.text) == ["@codex", " and ", "@CLAUDE 2", ", not me@Claude or @Claudette"])
        #expect(parts.map(\.name) == ["Codex", nil, "Claude 2", nil])
    }

    @Test func aReplyCarriesTheQuoteAndSplitsBackApart() {
        let sent = ChatQuote.compose("yes, do it", quoting: "Shall I run\nthe tests?")
        #expect(sent == "> Shall I run\n> the tests?\n\nyes, do it")
        let parts = ChatQuote.split(sent)
        #expect(parts.quote == "Shall I run\nthe tests?")
        #expect(parts.body == "yes, do it")
        #expect(ChatQuote.split("> just a quote").quote == nil)
    }

    @Test func blocksSplitHeadingsListsQuotesAndCode() {
        let text = "# Done\nFixed the **bug**\nin two places.\n\n- one\n2. two\n> note\n```\nlet x = 1\n\n```"
        #expect(ChatMarkup.blocks(text) == [
            .heading("Done"), .paragraph("Fixed the **bug**\nin two places."),
            .bullet("one", marker: "•"), .bullet("two", marker: "2."), .quote("note"), .code("let x = 1\n"),
        ])
    }

    @Test func blocksReadTablesChecklistsNestingAndRules() {
        let text = "| a | b |\n|---|:-:|\n| 1 | 2 |\n---\n- [ ] todo\n  - [x] done\n  - sub"
        #expect(ChatMarkup.blocks(text) == [
            .table([["a", "b"], ["1", "2"]]),
            .bullet("todo", marker: "☐"), .bullet("done", marker: "☑", depth: 1), .bullet("sub", marker: "◦", depth: 1),
        ])
        #expect(String(ChatMarkup.table([["a", "bb"], ["ccc", "d"]], style: style).characters) == "a     bb\nccc   d ")
    }

    /// An agent's HTML reads as the same blocks its markdown would.
    @Test func htmlReadsAsTheSameBlocksAsMarkdown() {
        let html = """
        <!DOCTYPE html>
        <html><head><title>x</title><style>p { color: red }</style></head><body>
          <h2>Done</h2>
          <p>Fixed the <b>bug</b> in
             <a href="https://example.com/a">two places</a>.<br>See <code>a &lt; b</code>.</p>
          <ul>
            <li>one</li>
            <li><p>two</p>
              <ol><li>first</li><li>second</li></ol>
            </li>
          </ul>
          <blockquote>a <em>note</em></blockquote>
          <pre><code class="swift">let x = a &amp;&amp; b
        let y = 2</code></pre>
          <table>
            <thead><tr><th>a</th><th>b</th></tr></thead>
            <tbody><tr><td>1</td><td></td></tr></tbody>
          </table>
        </body></html>
        """
        #expect(ChatMarkup.blocks(html) == [
            .heading("Done"), .paragraph("Fixed the **bug** in [two places](https://example.com/a).\nSee `a < b`."),
            .bullet("one", marker: "•"), .bullet("two", marker: "•"),
            .bullet("first", marker: "1.", depth: 1), .bullet("second", marker: "2.", depth: 1),
            .quote("a *note*"), .code("let x = a && b\nlet y = 2"), .table([["a", "b"], ["1", ""]]),
        ])
    }

    /// HTML inside markdown is read too; code, tags that aren't HTML's and tags that never close stay as written.
    @Test func htmlMixesWithMarkdownAndLeavesTheRestAlone() {
        #expect(ChatMarkup.markdown(html: "**Done**: <i>two</i> files<br>and `<b>code</b>`") == "**Done**: *two* files\nand `<b>code</b>`")
        #expect(ChatMarkup.markdown(html: "```\n<p>kept</p>\n```\n<p>read</p>") == "```\n<p>kept</p>\n```\n\nread\n\n")
        for plain in ["Array<String> and a<b and c>d", "press <b> or see <https://example.com>", "x < y > z"] {
            #expect(ChatMarkup.markdown(html: plain) == plain)
        }
        #expect(ChatMarkup.markdown(html: #"<img src="/tmp/a.png" alt='shot'> <s>old</s> <span style="x">new</span> <!-- gone -->"#)
            == "[shot](/tmp/a.png) ~~old~~ new ")
        #expect(ChatMarkup.unescaped("&lt;a&gt; &#39;b&#x27; &amp;amp; &nope;") == "<a> 'b' &amp; &nope;")
    }

    /// A quote shows its few lines tight, with the markdown read: what a reply carries.
    @Test func textReadsMarkdownAndAQuoteKeepsItsLinesTight() {
        let text = "# Title\n\nSome **bold** and <i>html</i>\n\n- item"
        #expect(String(ChatMarkup.attributed(text, style: style).characters) == "Title\n\nSome bold and html\n\n• item")
        var tight = style
        tight.compact = true
        #expect(String(ChatMarkup.attributed(text, style: tight).characters) == "Title\nSome bold and html\n• item")
    }
}
