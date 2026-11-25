import Foundation

/// Parses arXiv / ar5iv / HuggingFace Papers URLs by fetching LaTeXML HTML
/// (`arxiv.org/html/{id}` with fallback to `ar5iv.labs.arxiv.org/html/{id}`),
/// preserving semantic `ltx_*` LaTeXML structure under strict whitelist sanitization
/// so downstream readers can render papers faithfully with `ar5iv-css`.
public struct ArxivParser: WebReadifyParser {
    public let name = "arxiv"

    public init() {}

    public static let hosts = [
        "arxiv.org",
        "ar5iv.labs.arxiv.org",
        "ar5iv.org",
        "huggingface.co",
    ]

    public static var rule: ParserRule {
        ParserRule(
            "arxiv",
            url: URLMatcher.hosts(hosts).and(URLMatcher { ArxivParser.paperID(from: $0) != nil }),
            exclusive: true,
            parser: ArxivParser()
        )
    }

    /// Extracts an arXiv paper identifier (with optional version, e.g. `2611.05306` or `hep-th/9901001v2`).
    public static func paperID(from url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path

        if host == "huggingface.co" || host.hasSuffix(".huggingface.co") {
            guard let m = path.jsMatch("^/papers/(\\d{4}\\.\\d{4,5}(?:v\\d+)?)(?:/.*)?$", "i"),
                  let id = m[1], !id.isEmpty else { return nil }
            return id
        }

        let isArxiv = host == "arxiv.org" || host.hasSuffix(".arxiv.org")
            || host == "ar5iv.org" || host.hasSuffix(".ar5iv.org")
        guard isArxiv else { return nil }

        // Modern IDs: /pdf/2611.05306(.pdf), /abs/2611.05306v1, /html/2611.05306v1(/...)
        if let m = path.jsMatch("^/(?:pdf|abs|html)/(\\d{4}\\.\\d{4,5}(?:v\\d+)?)(?:\\.pdf)?(?:/.*)?$", "i"),
           let id = m[1], !id.isEmpty {
            return id
        }
        // Legacy IDs: /pdf/hep-th/9901001(.pdf), /abs/cs/0102003v1, /html/math.GT/0309136
        if let m = path.jsMatch("^/(?:pdf|abs|html)/([a-z-]+(?:\\.[A-Za-z-]+)?/\\d{7}(?:v\\d+)?)(?:\\.pdf)?(?:/.*)?$", "i"),
           let id = m[1], !id.isEmpty {
            return id
        }
        return nil
    }

    public func parse(_ context: ParseContext) async throws -> WebReadifyDocument? {
        guard let id = Self.paperID(from: context.url) else { return nil }

        let fetched: FetchedPage
        if context.hasPage {
            fetched = try await context.page()
        } else {
            fetched = try await fetchLaTeXMLPage(id: id, context: context)
        }

        let rawHTML = context.options.includeRawHTML ? fetched.html : nil
        let options = context.options
        let originalURL = context.url

        return try await GenericParser.onLargeStack {
            Self.parseLaTeXML(
                html: fetched.html,
                pageURL: fetched.url,
                originalURL: originalURL,
                arxivID: id,
                rawHTML: rawHTML,
                options: options
            )
        }
    }

    private func fetchLaTeXMLPage(id: String, context: ParseContext) async throws -> FetchedPage {
        let candidates: [URL] = [
            URL(string: "https://arxiv.org/html/\(id)"),
            URL(string: "https://ar5iv.labs.arxiv.org/html/\(id)"),
        ].compactMap { $0 }

        var lastError: Error?
        for candidate in candidates {
            do {
                let page = try await context.fetchPage(candidate)
                if Self.looksLikeLaTeXML(page.html) {
                    return page
                }
            } catch {
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        throw WebReadifyError.unavailable(
            "No HTML version available for arXiv:\(id)\(lastError.map { " (\($0.localizedDescription))" } ?? "")"
        )
    }

    private static func looksLikeLaTeXML(_ html: String) -> Bool {
        html.contains("ltx_document") || html.contains("ltx_page_main")
    }

    // MARK: - LaTeXML Sanitizer (Preserve ltx_* Semantic DOM)

    static func parseLaTeXML(
        html: String,
        pageURL: URL,
        originalURL: URL,
        arxivID: String,
        rawHTML: String?,
        options: WebReadifyOptions
    ) -> WebReadifyDocument? {
        let doc = HTMLParser.parseDocument(html, url: pageURL.absoluteString)
        guard let root = doc.querySelector("article.ltx_document")
            ?? doc.querySelector(".ltx_page_content article")
            ?? doc.querySelector(".ltx_page_main")
            ?? doc.body else {
            return nil
        }

        let baseURL = doc.querySelector("base[href]")?.getAttribute("href")
            .flatMap { URL(string: $0, relativeTo: pageURL)?.absoluteURL }
            ?? pageURL

        // 1. Metadata extraction before stripping title/author header blocks.
        let titleText = extractTitle(root: root, doc: doc)
        let authorsText = extractAuthors(root: root, doc: doc)
        let publishedText = extractPublished(root: root, doc: doc)
        let abstractText = extractAbstractPlainText(root: root)

        let body = root.clone(deep: true)

        // 2. Remove page chrome, scripts, and reader-duplicated metadata blocks.
        let removeSelectors = [
            "script", "style", "noscript", "nav", "header", "footer",
            "iframe", "embed", "form", "input", "button", "select", "textarea",
            ".ltx_page_header", ".ltx_page_footer", ".ltx_page_navbar",
            ".ar5iv-footer", ".package-alerts", ".ltx_ERROR", ".ltx_listing_data",
            ".ltx_watermark",
            "h1.ltx_title_document", ".ltx_authors", ".ltx_dates", ".ltx_classification",
            ".ltx_keywords", ".ltx_role_dedicatory",
        ]
        for selector in removeSelectors {
            for el in body.all(selector) { el.remove() }
        }

        // 3. Minimal cross-platform fixes:
        //    - Convert <object type="image/svg+xml"> to <img class="ltx_graphics"> so WKWebView,
        //      dark-mode image filters, and lightbox zoom work uniformly.
        //    - Promote LaTeXML CSS-table spans (`span.ltx_tabular`, emitted inside \resizebox) to real
        //      `<table>` while preserving all `ltx_*` classes/styles, because CSS tables ignore colspan.
        //    - Resolve relative media/link URLs against <base>/pageURL.
        //    - Annotate <math> with data-latex and strip <annotation> so DOM textContent stays clean.
        convertSVGObjects(in: body, doc: doc, baseURL: baseURL, removeImages: options.removeImages)
        promoteSpanTabulars(in: body)
        deduplicateAbstractHeading(in: body)
        resolveMediaAndLinks(in: body, baseURL: baseURL, pageURL: pageURL, removeImages: options.removeImages)
        prepareMathElements(in: body)

        // 4. Strict whitelist sanitization while preserving ltx_* classes, MathML, and safe inline styles.
        sanitizeTree(body)

        let innerHTML = body.innerHTML.trimmed
        guard !innerHTML.isEmpty else { return nil }

        // Wrap in .ltx_document so all ar5iv-css `.ltx_document ...` selectors match natively.
        let cleanHTML = "<div class=\"ltx_document\">\(innerHTML)</div>"

        // 5. Build Markdown view from a clone with LaTeX placeholders for CLI / markdown consumers.
        let mdClone = body.clone(deep: true)
        replaceMathForMarkdown(in: mdClone, doc: doc)
        let markdown = MarkdownConverter.convert(mdClone.innerHTML).trimmed
        let plainWordCount = TextMetrics.countWords(body.textContent)

        let firstImage = body.querySelector("img")?.getAttribute("src") ?? ""
        let bareID = arxivID.jsReplace("v\\d+$", "i", "")
        var extras: [String: String] = [
            "arxivID": arxivID,
            "pdfURL": "https://arxiv.org/pdf/\(arxivID)",
            "absURL": "https://arxiv.org/abs/\(bareID)",
            "htmlURL": pageURL.absoluteString,
        ]
        if !abstractText.isEmpty {
            extras["abstract"] = abstractText
        }

        return WebReadifyDocument(
            url: originalURL,
            title: titleText,
            author: authorsText,
            site: "arXiv",
            published: publishedText,
            description: String(abstractText.prefix(400)),
            image: firstImage,
            language: doc.documentElement?.getAttribute("lang") ?? "en",
            favicon: "https://arxiv.org/favicon.ico",
            kind: .paper,
            preferredFormat: .cleanHTML,
            markdown: markdown,
            cleanHTML: cleanHTML,
            rawHTML: rawHTML,
            wordCount: plainWordCount,
            parser: "arxiv",
            extras: extras
        )
    }

    // MARK: - Metadata helpers

    private static func extractTitle(root: DOMElement, doc: DOMDocument) -> String {
        if let h1 = root.querySelector("h1.ltx_title_document") {
            let clone = h1.clone(deep: true)
            for note in clone.all(".ltx_note") { note.remove() }
            let text = cleanWhitespace(clone.textContent)
            if !text.isEmpty { return text }
        }
        if let meta = doc.querySelector("meta[name=\"citation_title\"]")?.getAttribute("content")?.trimmed, !meta.isEmpty {
            return meta
        }
        return cleanWhitespace(doc.querySelector("title")?.textContent ?? "")
    }

    private static func extractAuthors(root: DOMElement, doc: DOMDocument) -> String {
        let names = root.all(".ltx_authors .ltx_personname").compactMap { el -> String? in
            let clone = el.clone(deep: true)
            for drop in clone.all(".ltx_note, sup, .ltx_role_affiliationtext, .ltx_contact") { drop.remove() }
            let text = cleanWhitespace(clone.textContent)
                .trimmingCharacters(in: CharacterSet(charactersIn: ",;*†‡§¶"))
                .trimmed
            return text.isEmpty ? nil : text
        }
        if !names.isEmpty {
            var seen = Set<String>()
            let unique = names.filter { seen.insert($0).inserted }
            return unique.joined(separator: ", ")
        }
        let metaAuthors = doc.querySelectorAll("meta[name=\"citation_author\"]")
            .compactMap { $0.getAttribute("content")?.trimmed }
            .filter { !$0.isEmpty }
        return metaAuthors.joined(separator: ", ")
    }

    private static func extractPublished(root: DOMElement, doc: DOMDocument) -> String {
        if let meta = doc.querySelector("meta[name=\"citation_date\"]")?.getAttribute("content")?.trimmed, !meta.isEmpty {
            return meta.replacingOccurrences(of: "/", with: "-")
        }
        if let dates = root.querySelector(".ltx_dates")?.textContent {
            let cleaned = cleanWhitespace(dates)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    private static func extractAbstractPlainText(root: DOMElement) -> String {
        guard let abs = root.querySelector(".ltx_abstract") else { return "" }
        let clone = abs.clone(deep: true)
        for h in clone.all(".ltx_title_abstract") { h.remove() }
        var text = cleanWhitespace(clone.textContent)
        if text.lowercased().hasPrefix("abstract.") {
            text = String(text.dropFirst("abstract.".count)).trimmed
        } else if text.lowercased().hasPrefix("abstract:") {
            text = String(text.dropFirst("abstract:".count)).trimmed
        }
        return text
    }

    // MARK: - Media, Links & SVG Objects

    private static func convertSVGObjects(in body: DOMElement, doc: DOMDocument, baseURL: URL, removeImages: Bool) {
        for obj in body.all("object") {
            let type = (obj.getAttribute("type") ?? "").lowercased()
            let data = (obj.getAttribute("data") ?? "").trimmed
            let isSVG = type.contains("svg") || data.lowercased().hasSuffix(".svg")
            guard isSVG, !data.isEmpty, !removeImages,
                  let resolved = resolveURL(data, baseURL: baseURL) else {
                obj.remove()
                continue
            }
            let img = doc.createElement("img")
            img.setAttribute("src", resolved)
            let existingClasses = obj.classList.filter { $0.hasPrefix("ltx_") }
            let classes = existingClasses.contains("ltx_graphics") ? existingClasses : ["ltx_graphics"] + existingClasses
            img.setAttribute("class", classes.joined(separator: " "))
            let alt = cleanWhitespace(obj.textContent)
            img.setAttribute("alt", alt.isEmpty ? "Figure" : alt)
            if !obj.id.isEmpty { img.setAttribute("id", obj.id) }
            if let width = obj.getAttribute("width"), !width.isEmpty { img.setAttribute("width", width) }
            if let height = obj.getAttribute("height"), !height.isEmpty { img.setAttribute("height", height) }
            if let style = obj.getAttribute("style"), !style.isEmpty { img.setAttribute("style", style) }
            obj.replaceWith(img)
        }
    }

    private static func resolveMediaAndLinks(in body: DOMElement, baseURL: URL, pageURL: URL, removeImages: Bool) {
        for img in body.all("img") {
            if removeImages { img.remove(); continue }
            guard let src = img.getAttribute("src")?.trimmed, !src.isEmpty else {
                img.remove()
                continue
            }
            if src.lowercased().hasPrefix("data:image/") {
                continue
            }
            guard let resolved = resolveURL(src, baseURL: baseURL) else {
                img.remove()
                continue
            }
            img.setAttribute("src", resolved)
            if (img.getAttribute("alt") ?? "").trimmed == "Refer to caption" {
                img.setAttribute("alt", "")
            }
        }

        let pageBaseNoFragment = stripFragment(pageURL)
        for link in body.all("a") {
            guard let href = link.getAttribute("href")?.trimmed, !href.isEmpty else {
                unwrap(link)
                continue
            }
            if href.hasPrefix("#") {
                continue
            }
            if href.lowercased().hasPrefix("javascript:") || href.lowercased().hasPrefix("data:") {
                unwrap(link)
                continue
            }
            if let resolvedURL = URL(string: href, relativeTo: baseURL)?.absoluteURL {
                if let fragment = resolvedURL.fragment, !fragment.isEmpty,
                   stripFragment(resolvedURL) == pageBaseNoFragment {
                    link.setAttribute("href", "#\(fragment)")
                } else if ["http", "https", "mailto"].contains(resolvedURL.scheme?.lowercased() ?? "") {
                    link.setAttribute("href", resolvedURL.absoluteString)
                } else {
                    unwrap(link)
                }
            } else {
                unwrap(link)
            }
        }
    }

    private static func stripFragment(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        comps.fragment = nil
        return comps.string ?? url.absoluteString
    }

    private static func resolveURL(_ raw: String, baseURL: URL) -> String? {
        if Utils.isDangerousURL(raw, allowInlineImage: false) { return nil }
        guard let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url.absoluteString
    }

    /// Promotes LaTeXML CSS-table spans (`span.ltx_tabular`) into semantic `<table>` elements while
    /// keeping every `ltx_*` class and inline style intact, so browsers honor `colspan`/`rowspan`
    /// alongside `ar5iv-css` table styling.
    private static func promoteSpanTabulars(in body: DOMElement) {
        for tabular in body.all("span.ltx_tabular, div.ltx_tabular") {
            // Avoid invalid `<p><table>` nesting which causes HTML parsers to split the parent `<p>`.
            var ancestor = tabular.parentElement
            while let parent = ancestor {
                if parent.localName == "p" {
                    parent.setLocalName("div")
                }
                if parent.localName == "figure" || parent.localName == "section" || parent.localName == "article" {
                    break
                }
                ancestor = parent.parentElement
            }
            tabular.setLocalName("table")
            for el in tabular.all("span.ltx_thead, div.ltx_thead") { el.setLocalName("thead") }
            for el in tabular.all("span.ltx_tbody, div.ltx_tbody") { el.setLocalName("tbody") }
            for el in tabular.all("span.ltx_tfoot, div.ltx_tfoot") { el.setLocalName("tfoot") }
            for el in tabular.all("span.ltx_tr, div.ltx_tr") { el.setLocalName("tr") }
            for cell in tabular.all("span.ltx_th, div.ltx_th, span.ltx_td, div.ltx_td") {
                let classes = cell.classList
                cell.setLocalName(classes.contains("ltx_th") ? "th" : "td")
                for cls in classes {
                    if cls.hasPrefix("ltx_colspan_"), let n = Int(cls.dropFirst("ltx_colspan_".count)), n > 1 {
                        cell.setAttribute("colspan", String(n))
                    } else if cls.hasPrefix("ltx_rowspan_"), let n = Int(cls.dropFirst("ltx_rowspan_".count)), n > 1 {
                        cell.setAttribute("rowspan", String(n))
                    }
                }
            }
        }
    }

    private static func deduplicateAbstractHeading(in body: DOMElement) {
        guard let abs = body.querySelector(".ltx_abstract"),
              abs.querySelector(".ltx_title_abstract") != nil,
              let firstP = abs.querySelector("p.ltx_p"),
              let firstEl = firstP.firstElementChild else { return }
        let label = cleanWhitespace(firstEl.textContent).lowercased()
        if label == "abstract" || label == "abstract." || label == "abstract:" {
            firstEl.remove()
        }
    }

    // MARK: - MathML Preparation

    private static func extractLatex(from math: DOMElement) -> String {
        if let ann = math.querySelector("annotation[encoding=\"application/x-tex\"]")?.textContent.trimmed,
           !ann.isEmpty {
            return ann
        }
        if let alt = math.getAttribute("alttext")?.trimmed, !alt.isEmpty {
            return alt
        }
        let converted = MathMLToLaTeX.convert(math).trimmed
        if !converted.isEmpty { return converted }
        return cleanWhitespace(math.textContent)
    }

    /// Preserves native MathML for fallback rendering, attaches `data-latex` for KaTeX/translation,
    /// and removes `<annotation>` / `<annotation-xml>` so hidden TeX source does not pollute `textContent`.
    private static func prepareMathElements(in body: DOMElement) {
        for math in body.all("math") {
            let tex = extractLatex(from: math)
            if !tex.isEmpty {
                math.setAttribute("data-latex", tex)
            }
            for ann in math.all("annotation, annotation-xml") {
                ann.remove()
            }
            for sem in math.all("semantics") {
                unwrap(sem)
            }
        }
    }

    private static func replaceMathForMarkdown(in root: DOMElement, doc: DOMDocument) {
        for math in root.all("math") {
            let tex = math.getAttribute("data-latex")?.trimmed ?? cleanWhitespace(math.textContent)
            guard !tex.isEmpty else { math.remove(); continue }
            let isDisplay = math.getAttribute("display")?.lowercased() == "block"
                || math.closest("table.ltx_equation, table.ltx_equationgroup") != nil
            let el = doc.createElement(isDisplay ? "div" : "span")
            el.setAttribute("class", isDisplay ? "math math-display" : "math math-inline")
            el.setAttribute("data-latex", tex)
            el.appendChild(doc.createTextNode(tex))
            math.replaceWith(el)
        }
    }

    // MARK: - Strict Whitelist Sanitization

    private static let allowedHTMLTags: Set<String> = [
        "a", "abbr", "article", "aside", "b", "bdi", "bdo", "blockquote", "br",
        "caption", "cite", "code", "col", "colgroup", "dd", "del", "details", "dfn",
        "div", "dl", "dt", "em", "figcaption", "figure", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "i", "img", "ins", "kbd", "li", "mark", "ol", "p", "pre", "q", "s", "samp",
        "section", "small", "span", "strong", "sub", "summary", "sup", "table", "tbody",
        "td", "tfoot", "th", "thead", "time", "tr", "u", "ul", "var", "wbr",
    ]

    private static let allowedMathMLTags: Set<String> = [
        "math", "mi", "mn", "mo", "mtext", "mspace", "ms", "mrow", "mfrac", "msqrt",
        "mroot", "mstyle", "merror", "mpadded", "mphantom", "mfenced", "menclose",
        "msub", "msup", "msubsup", "munder", "mover", "munderover", "mmultiscripts",
        "mprescripts", "none", "mtable", "mtr", "mtd", "mlabeledtr", "maligngroup",
        "malignmark", "mstack", "mlongdiv", "msgroup", "msrow", "mscarries", "mscarry",
        "msline", "maction",
    ]

    private static let allowedMathMLAttrs: Set<String> = [
        "display", "mathvariant", "mathsize", "mathcolor", "mathbackground",
        "stretchy", "symmetric", "maxsize", "minsize", "largeop", "movablelimits",
        "accent", "accentunder", "lspace", "rspace", "fence", "separator", "form",
        "linethickness", "columnalign", "rowalign", "columnspacing", "rowspacing",
        "columnlines", "rowlines", "frame", "framespacing", "equalrows", "equalcolumns",
        "displaystyle", "scriptlevel", "columnspan", "rowspan", "notation",
        "width", "height", "depth", "voffset", "dir",
    ]

    private static let allowedStyleProperties: Set<String> = [
        "width", "min-width", "max-width", "height", "min-height", "max-height",
        "text-align", "vertical-align", "list-style-type", "white-space", "display",
        "color", "background-color",
        "border", "border-color", "border-width", "border-style",
        "border-top", "border-bottom", "border-left", "border-right",
        "border-top-color", "border-bottom-color", "border-left-color", "border-right-color",
        "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
        "margin", "margin-left", "margin-right", "margin-top", "margin-bottom",
        "font-size", "font-weight", "font-style", "line-height", "letter-spacing",
        "text-indent", "transform", "opacity", "visibility",
        "fill", "stroke", "stroke-width",
    ]

    private static let droppedTags: Set<String> = [
        "script", "style", "iframe", "object", "embed", "form", "input", "button",
        "textarea", "select", "option", "noscript", "template", "link", "meta",
        "base", "canvas", "audio", "video", "source", "annotation", "annotation-xml",
    ]

    private static func sanitizeTree(_ node: DOMElement) {
        let children = node.childNodes
        for child in children {
            if child.nodeType == .comment {
                child.remove()
                continue
            }
            guard let el = child as? DOMElement else { continue }
            sanitizeElement(el)
        }
    }

    private static func sanitizeElement(_ el: DOMElement) {
        let tag = el.localName

        if droppedTags.contains(tag) {
            el.remove()
            return
        }

        if tag == "svg" {
            // Keep figure/TikZ SVGs (`ltx_picture` or inside figure/table), drop stray UI icon SVGs.
            let isAcademicSVG = el.hasClass("ltx_picture")
                || el.closest("figure, table, .ltx_figure, .ltx_table") != nil
            guard isAcademicSVG else {
                el.remove()
                return
            }
            sanitizeSVG(el)
            return
        }

        sanitizeTree(el)

        let isMath = allowedMathMLTags.contains(tag)
        if !isMath && !allowedHTMLTags.contains(tag) {
            unwrap(el)
            return
        }

        var kept: [DOMAttribute] = []
        for attr in el.attributes {
            let name = attr.name.lowercased()
            let val = attr.value
            switch name {
            case "id":
                if !val.isEmpty,
                   val != "reader",
                   !val.hasPrefix("paper-"),
                   !val.hasPrefix("ar5iv-") {
                    kept.append(DOMAttribute(name: "id", value: val))
                }
            case "class":
                let filtered = val.split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                    .filter { $0.hasPrefix("ltx_") && $0.jsTest("^ltx_[A-Za-z0-9_-]+$") }
                if !filtered.isEmpty {
                    kept.append(DOMAttribute(name: "class", value: filtered.joined(separator: " ")))
                }
            case "style":
                if let safeStyle = sanitizeStyle(val) {
                    kept.append(DOMAttribute(name: "style", value: safeStyle))
                }
            case "href" where tag == "a":
                kept.append(DOMAttribute(name: "href", value: val))
            case "src" where tag == "img":
                kept.append(DOMAttribute(name: "src", value: val))
            case "alt" where tag == "img":
                kept.append(DOMAttribute(name: "alt", value: val))
            case "title":
                if !val.isEmpty { kept.append(DOMAttribute(name: "title", value: val)) }
            case "width", "height":
                if tag == "img" || isMath, val.jsTest("^[0-9.]+(?:px|em|rem|ex|pt|%)?$") {
                    kept.append(DOMAttribute(name: name, value: val))
                }
            case "colspan", "rowspan":
                if (tag == "td" || tag == "th" || isMath), let n = Int(val), n > 1 {
                    kept.append(DOMAttribute(name: name, value: String(n)))
                }
            case "headers", "scope":
                if tag == "td" || tag == "th", !val.isEmpty {
                    kept.append(DOMAttribute(name: name, value: val))
                }
            case "start", "value", "type":
                if (tag == "ol" || tag == "li"), !val.isEmpty {
                    kept.append(DOMAttribute(name: name, value: val))
                }
            case "dir", "lang":
                if !val.isEmpty { kept.append(DOMAttribute(name: name, value: val)) }
            case "data-latex" where tag == "math":
                if !val.isEmpty { kept.append(DOMAttribute(name: "data-latex", value: val)) }
            default:
                if isMath && allowedMathMLAttrs.contains(name), !val.isEmpty {
                    kept.append(DOMAttribute(name: name, value: val))
                }
            }
        }
        el.attributes = kept
    }

    private static func sanitizeSVG(_ svg: DOMElement) {
        for bad in svg.all("script, foreignObject, iframe, object, embed") { bad.remove() }
        func clean(_ el: DOMElement) {
            var kept: [DOMAttribute] = []
            for attr in el.attributes {
                let lower = attr.name.lowercased()
                if lower.hasPrefix("on") { continue }
                if (lower == "href" || lower == "xlink:href"),
                   attr.value.trimmed.lowercased().hasPrefix("javascript:") {
                    continue
                }
                if lower == "style" {
                    if let safe = sanitizeStyle(attr.value) {
                        kept.append(DOMAttribute(name: "style", value: safe))
                    }
                    continue
                }
                kept.append(attr)
            }
            el.attributes = kept
            for child in el.children { clean(child) }
        }
        clean(svg)
    }

    private static func sanitizeStyle(_ raw: String) -> String? {
        var safeParts: [String] = []
        for decl in raw.split(separator: ";") {
            let parts = decl.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let prop = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prop.isEmpty, !val.isEmpty else { continue }

            let lowerVal = val.lowercased()
            if lowerVal.contains("url(") || lowerVal.contains("expression(")
                || lowerVal.contains("@import") || lowerVal.contains("javascript:") {
                continue
            }

            let isSafeProp = prop.hasPrefix("--ltx-") || allowedStyleProperties.contains(prop)
            guard isSafeProp else { continue }
            safeParts.append("\(prop):\(val)")
        }
        return safeParts.isEmpty ? nil : safeParts.joined(separator: ";")
    }

    private static func unwrap(_ element: DOMElement) {
        guard let parent = element.parentNode else { return }
        while let first = element.firstChild {
            parent.insertBefore(first, element)
        }
        element.remove()
    }

    private static func cleanWhitespace(_ text: String) -> String {
        text.jsReplace("\\s+", "g", " ").trimmed
    }
}
