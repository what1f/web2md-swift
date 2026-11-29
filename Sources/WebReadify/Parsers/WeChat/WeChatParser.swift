import Foundation
import SwiftSoup

/// Server-rendered articles from WeChat Official Accounts.
public struct WeChatParser: WebReadifyParser {
    public let name = "wechat"

    public init() {}

    public static var rule: ParserRule {
        ParserRule(url: URLMatcher { url in
            url.host?.lowercased() == "mp.weixin.qq.com" && (url.path == "/s" || url.path.hasPrefix("/s/"))
        }, exclusive: true, parser: WeChatParser())
    }

    public func parse(_ context: ParseContext) async throws -> WebReadifyDocument? {
        let page = try await context.page()
        let doc = try SwiftSoup.parse(page.html, page.url.absoluteString)
        doc.outputSettings().prettyPrint(pretty: false)
        guard let body = try doc.getElementById("js_content") else { return nil }

        func text(_ id: String) throws -> String {
            try doc.getElementById(id)?.text().trimmed ?? ""
        }
        func meta(_ key: String) throws -> String {
            try doc.select("meta[property=\"\(key)\"], meta[name=\"\(key)\"]").first()?.attr("content").trimmed ?? ""
        }

        let title = try text("activity-name")
        let account = try text("js_name")
        let author = try meta("author")
        let cover = try meta("og:image")
        let published = try Self.publicationDate(doc)
        try body.select("script, style, template, noscript, [hidden]").remove()
        for element in try body.select("[style]") where element !== body {
            if try element.attr("style").jsTest(#"(?:^|;)\s*display\s*:\s*none\s*(?:!important\s*)?(?:;|$)"#, "i") {
                try element.remove()
            }
        }
        for audio in try body.select("mp-common-mpaudio[name]") {
            try audio.tagName("p").text(audio.attr("name"))
        }
        for span in try body.select("span[style]") {
            if try span.attr("style").jsTest(#"(?:^|;)\s*font-weight\s*:\s*(?:bold|[7-9]00)\s*(?:;|$)"#, "i") {
                try span.tagName("strong")
            }
        }
        for img in try body.select("img") {
            if context.options.removeImages {
                try img.remove()
            } else if let source = try img.attr("data-src").nonEmpty {
                try img.attr("src", source)
            }
        }
        // The editor uses empty paragraphs and sections for vertical spacing.
        for block in try body.select("p, section").reversed() {
            if try block.text().trimmed.isEmpty, try block.select("img, hr, table").isEmpty() {
                try block.remove()
            }
        }
        let allowed = try Whitelist.relaxed().addTags("section", "figure", "figcaption", "hr", "del", "s")
            .removeTags("span")
        let html = try SwiftSoup.clean(body.html(), page.url.absoluteString, allowed, doc.outputSettings()) ?? ""
        var markdown = MarkdownConverter.convert(html)
        guard !markdown.trimmed.isEmpty else { return nil }
        if context.options.includeCoverImage, !context.options.removeImages,
           let image = WebURL.parse(cover, base: nil), ["https", "http"].contains(image.scheme),
           try !body.select("img").contains(where: { try $0.absUrl("src") == image.href }) {
            markdown = MarkdownText.image(image.href) + "\n\n" + markdown
        }
        return try WebReadifyDocument(
            url: page.url, title: title.nonEmpty ?? meta("og:title"),
            author: author.nonEmpty ?? text("js_author_name").nonEmpty ?? account,
            site: account.nonEmpty ?? meta("og:site_name"), published: published,
            description: meta("og:description"), image: cover,
            language: doc.select("html").first()?.attr("lang") ?? "",
            markdown: markdown, cleanHTML: html, rawHTML: context.options.includeRawHTML ? page.html : nil,
            parser: name
        )
    }

    private static func publicationDate(_ doc: Document) throws -> String {
        for script in try doc.select("script:not([src])") {
            let source = script.data()
            if let timestamp = source.jsMatch(#"(?m)^\s*var\s+ct\s*=\s*["'](\d{10})["']\s*;"#)?[1],
               let seconds = Double(timestamp) {
                return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
            }
        }
        return try doc.select("meta[property=\"article:published_time\"]").first()?.attr("content") ?? ""
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
