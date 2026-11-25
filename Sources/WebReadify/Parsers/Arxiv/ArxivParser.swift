import Foundation

/// Parses arXiv / ar5iv / HuggingFace Papers URLs by fetching LaTeXML HTML
/// (`arxiv.org/html/{id}` with fallback to `ar5iv.labs.arxiv.org/html/{id}`)
/// and rebuilding clean, whitelist-sanitized semantic HTML + Markdown.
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

    // MARK: - LaTeXML Cleaner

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

        // 1. Metadata extraction (before stripping header elements from body).
        let titleText = extractTitle(root: root, doc: doc)
        let authorsText = extractAuthors(root: root, doc: doc)
        let publishedText = extractPublished(root: root, doc: doc)
        let abstractText = extractAbstractPlainText(root: root)

        let body = root.clone(deep: true)

        // 2. Remove page chrome & duplicated metadata blocks.
        let removeSelectors = [
            "script", "style", "noscript", "nav", "header", "footer",
            ".ltx_page_header", ".ltx_page_footer", ".ltx_page_navbar",
            ".ar5iv-footer", ".package-alerts", ".ltx_ERROR", ".ltx_listing_data",
            "h1.ltx_title_document", ".ltx_authors", ".ltx_dates", ".ltx_classification",
            ".ltx_keywords", ".ltx_role_dedicatory",
        ]
        for selector in removeSelectors {
            for el in body.all(selector) { el.remove() }
        }

        // Remove small UI icon SVGs that are not inside figures.
        for svg in body.all("svg") where svg.closest("figure") == nil {
            svg.remove()
        }

        // 3. Resolve relative URLs & convert <object type="image/svg+xml"> to <img>.
        convertSVGObjects(in: body, doc: doc, baseURL: baseURL, removeImages: options.removeImages)
        resolveMediaAndLinks(in: body, baseURL: baseURL, pageURL: pageURL, removeImages: options.removeImages)

        // 4. Extract inline footnotes into a dedicated footnotes section.
        let footnotes = extractFootnotes(in: body, doc: doc)

        // 5. Convert equation tables, listings, and remaining math nodes.
        convertEquationTables(in: body, doc: doc)
        convertMathElements(in: body, doc: doc)
        convertListings(in: body, doc: doc)

        // 6. Normalize structural academic elements (abstract, lists, figures, tables, callouts, bibliography, headings).
        normalizeAbstract(in: body, doc: doc)
        normalizeLists(in: body, doc: doc)
        convertSpanTabulars(in: body)
        normalizeFiguresAndTables(in: body, doc: doc)
        normalizeCallouts(in: body)
        normalizeBibliography(in: body, doc: doc)
        normalizeHeadings(in: body, doc: doc)

        // 7. Append footnotes section before references (or at end).
        if !footnotes.isEmpty {
            let section = doc.createElement("section")
            section.setAttribute("id", "footnotes")
            section.setAttribute("class", "paper-footnotes")
            let h2 = doc.createElement("h2")
            h2.appendChild(doc.createTextNode("Footnotes"))
            section.appendChild(h2)
            let ol = doc.createElement("ol")
            for note in footnotes { ol.appendChild(note) }
            section.appendChild(ol)
            if let refs = body.querySelector("section.paper-references") {
                refs.parentNode?.insertBefore(section, refs)
            } else {
                body.appendChild(section)
            }
        }

        // 8. Final strict whitelist sanitize pass (only keeping referenced or structural IDs).
        var referencedIDs = Set<String>()
        for link in body.all("a[href^=\"#\"]") {
            if let href = link.getAttribute("href"), href.count > 1 {
                referencedIDs.insert(String(href.dropFirst()))
            }
        }
        sanitizeTree(body, doc: doc, referencedIDs: referencedIDs)

        let cleanHTML = body.innerHTML.trimmed
        guard !cleanHTML.isEmpty else { return nil }

        // Produce clean Markdown from the same sanitized HTML (math-inline/math-display are natively handled).
        let markdown = MarkdownConverter.convert(cleanHTML).trimmed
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
            // Preserve order, deduplicate.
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
            let alt = cleanWhitespace(obj.textContent)
            img.setAttribute("alt", alt.isEmpty ? "Figure" : alt)
            if !obj.id.isEmpty { img.setAttribute("id", obj.id) }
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
                link.setAttribute("class", "paper-ref")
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
                    link.setAttribute("class", "paper-ref")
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

    // MARK: - Footnotes

    private static func extractFootnotes(in body: DOMElement, doc: DOMDocument) -> [DOMElement] {
        var collected: [DOMElement] = []
        var counter = 0
        for note in body.all(".ltx_note") {
            guard note.parentNode != nil else { continue }
            let content = note.querySelector(".ltx_note_content") ?? note
            let clone = content.clone(deep: true)
            for mark in clone.all(".ltx_note_mark, .ltx_tag_note") { mark.remove() }
            guard !cleanWhitespace(clone.textContent).isEmpty else {
                note.remove()
                continue
            }
            counter += 1
            let noteID = "fn-\(counter)"
            let li = doc.createElement("li")
            li.setAttribute("id", noteID)
            Utils.transferContent(clone, li)
            collected.append(li)

            let ref = doc.createElement("a")
            ref.setAttribute("href", "#\(noteID)")
            ref.setAttribute("class", "footnote-ref paper-ref")
            let sup = doc.createElement("sup")
            sup.appendChild(doc.createTextNode(String(counter)))
            ref.appendChild(sup)
            note.replaceWith(ref)
        }
        return collected
    }

    // MARK: - Equations & Math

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

    private static func convertEquationTables(in body: DOMElement, doc: DOMDocument) {
        let tables = body.all("table.ltx_equation, table.ltx_equationgroup")
        for table in tables {
            guard table.parentNode != nil else { continue }
            let container = doc.createElement("div")
            container.setAttribute("class", "math-block")
            if !table.id.isEmpty { container.setAttribute("id", table.id) }

            let rows = table.all("tr.ltx_eqn_row")
            let targetRows = rows.isEmpty ? table.all("tr") : rows
            var addedRow = false

            for tr in targetRows {
                let maths = tr.all("math")
                let texParts = maths.map(extractLatex).filter { !$0.isEmpty }
                guard !texParts.isEmpty else { continue }

                let rowDiv = doc.createElement("div")
                rowDiv.setAttribute("class", "math-row")
                if !tr.id.isEmpty, tr.id != table.id { rowDiv.setAttribute("id", tr.id) }

                let tex = texParts.count == 1 ? texParts[0] : texParts.joined(separator: " ")
                let mathSpan = doc.createElement("span")
                mathSpan.setAttribute("class", "math math-display")
                mathSpan.setAttribute("data-latex", tex)
                mathSpan.appendChild(doc.createTextNode(tex))
                rowDiv.appendChild(mathSpan)

                if let eqnoEl = tr.querySelector(".ltx_eqn_eqno") {
                    let eqnoText = cleanWhitespace(eqnoEl.textContent)
                    if !eqnoText.isEmpty {
                        let eqno = doc.createElement("span")
                        eqno.setAttribute("class", "math-eqno")
                        eqno.appendChild(doc.createTextNode(eqnoText))
                        rowDiv.appendChild(eqno)
                    }
                }
                container.appendChild(rowDiv)
                addedRow = true
            }

            if addedRow {
                table.replaceWith(container)
            }
        }
    }

    private static func convertMathElements(in body: DOMElement, doc: DOMDocument) {
        for math in body.all("math") {
            guard math.parentNode != nil else { continue }
            let tex = extractLatex(from: math)
            guard !tex.isEmpty else {
                math.remove()
                continue
            }
            let isDisplay = math.getAttribute("display")?.lowercased() == "block"
            let el = doc.createElement(isDisplay ? "div" : "span")
            el.setAttribute("class", isDisplay ? "math math-display" : "math math-inline")
            el.setAttribute("data-latex", tex)
            el.appendChild(doc.createTextNode(tex))
            if !math.id.isEmpty { el.setAttribute("id", math.id) }
            math.replaceWith(el)
        }
    }

    // MARK: - Code Listings

    private static func convertListings(in body: DOMElement, doc: DOMDocument) {
        for listing in body.all(".ltx_listing") {
            guard listing.parentNode != nil else { continue }
            let lines = listing.all(".ltx_listingline").map { $0.textContent }
            let rawText = lines.isEmpty ? listing.textContent : lines.joined(separator: "\n")
            let trimmed = rawText.trimmingCharacters(in: .newlines)
            guard !trimmed.trimmed.isEmpty else {
                listing.remove()
                continue
            }
            let pre = doc.createElement("pre")
            if !listing.id.isEmpty { pre.setAttribute("id", listing.id) }
            let code = doc.createElement("code")
            code.appendChild(doc.createTextNode(trimmed))
            pre.appendChild(code)
            listing.replaceWith(pre)
        }
    }

    // MARK: - Academic Sections, Figures, Tables, Callouts, Bibliography

    private static func normalizeAbstract(in body: DOMElement, doc: DOMDocument) {
        guard let abs = body.querySelector(".ltx_abstract") else { return }
        let section = doc.createElement("section")
        section.setAttribute("id", "abstract")
        section.setAttribute("class", "paper-abstract")

        for title in abs.all(".ltx_title_abstract") { title.remove() }
        // Strip leading bold "Abstract." prefix if repeated inside the first paragraph.
        if let firstP = abs.querySelector("p"),
           let firstChild = firstP.firstElementChild,
           firstChild.textContent.trimmed.lowercased().hasPrefix("abstract") {
            let label = firstChild.textContent.trimmed.lowercased()
            if label == "abstract" || label == "abstract." || label == "abstract:" {
                firstChild.remove()
            }
        }
        Utils.transferContent(abs, section)
        let heading = doc.createElement("h2")
        heading.appendChild(doc.createTextNode("Abstract"))
        section.insertBefore(heading, section.firstChild)
        abs.replaceWith(section)
    }

    /// Removes redundant LaTeXML bullet/number tags (`•`, `1.`) that cause double markers in HTML lists,
    /// and folds custom item labels (`RQ1`, `LCW1`) inline into the item's opening paragraph.
    private static func normalizeLists(in body: DOMElement, doc: DOMDocument) {
        let bulletMarkers: Set<String> = ["•", "◦", "▪", "▫", "‣", "⁃", "–", "—", "-", "*", "·"]
        for list in body.all("ul, ol") {
            if list.closest(".ltx_bibliography") != nil { continue }
            var customLabelCount = 0
            let items = list.children.filter { $0.localName == "li" }
            for item in items {
                guard let tag = item.children.first(where: { $0.hasClass("ltx_tag_item") }) else { continue }
                let label = cleanWhitespace(tag.textContent)
                let isRedundantBullet = list.localName == "ul" && (label.isEmpty || bulletMarkers.contains(label))
                let isRedundantNumber = list.localName == "ol" && label.jsTest("^\\(?\\d+[.)]?\\)?$")
                if isRedundantBullet || isRedundantNumber {
                    tag.remove()
                    continue
                }
                // Custom label (e.g. "RQ1", "LCW1"): move inline into the opening paragraph.
                customLabelCount += 1
                let strong = doc.createElement("strong")
                strong.setAttribute("class", "item-label")
                strong.appendChild(doc.createTextNode(label + " "))
                tag.remove()
                if let firstP = item.querySelector("p") {
                    firstP.insertBefore(strong, firstP.firstChild)
                } else {
                    item.insertBefore(strong, item.firstChild)
                }
            }
            if !items.isEmpty, customLabelCount == items.count {
                list.setAttribute("class", "paper-deflist")
            }
        }
    }

    /// Converts LaTeXML CSS-table spans (`span.ltx_tabular`, emitted inside `\resizebox`/`\scalebox`)
    /// into real semantic `<table>` elements with `colspan`/`rowspan`, alignment, and header promotion.
    private static func convertSpanTabulars(in body: DOMElement) {
        for tabular in body.all("span.ltx_tabular, div.ltx_tabular") {
            tabular.setLocalName("table")
            for el in tabular.all("span.ltx_thead, div.ltx_thead") { el.setLocalName("thead") }
            for el in tabular.all("span.ltx_tbody, div.ltx_tbody") { el.setLocalName("tbody") }
            for el in tabular.all("span.ltx_tfoot, div.ltx_tfoot") { el.setLocalName("tfoot") }
            for el in tabular.all("span.ltx_tr, div.ltx_tr") { el.setLocalName("tr") }

            let rows = tabular.all("tr")
            for (rowIndex, row) in rows.enumerated() {
                let cells = row.children.filter { $0.hasClass("ltx_th") || $0.hasClass("ltx_td") }
                let isTopRuleRow = rowIndex == 0 && cells.contains { $0.hasClass("ltx_border_tt") }
                let isSubHeaderRow = rowIndex == 1 && rows.first.map {
                    $0.children.contains { $0.hasClass("ltx_colspan") || $0.hasClass("ltx_border_tt") }
                } == true && cells.contains { $0.hasClass("ltx_border_t") || $0.hasClass("ltx_border_b") }

                for cell in cells {
                    let classes = cell.classList
                    let isHeader = classes.contains("ltx_th") || isTopRuleRow || isSubHeaderRow
                    cell.setLocalName(isHeader ? "th" : "td")
                    for cls in classes {
                        if cls.hasPrefix("ltx_colspan_"), let n = Int(cls.dropFirst("ltx_colspan_".count)), n > 1 {
                            cell.setAttribute("colspan", String(n))
                        } else if cls.hasPrefix("ltx_rowspan_"), let n = Int(cls.dropFirst("ltx_rowspan_".count)), n > 1 {
                            cell.setAttribute("rowspan", String(n))
                        } else if cls == "ltx_align_center" {
                            cell.setAttribute("style", "text-align:center")
                        } else if cls == "ltx_align_right" {
                            cell.setAttribute("style", "text-align:right")
                        }
                    }
                }
            }
        }
        // Also preserve alignment on native <table> cells.
        for cell in body.all("table th, table td") where cell.getAttribute("style") == nil {
            let classes = cell.classList
            if classes.contains("ltx_align_center") {
                cell.setAttribute("style", "text-align:center")
            } else if classes.contains("ltx_align_right") {
                cell.setAttribute("style", "text-align:right")
            }
        }
    }

    private static func normalizeFiguresAndTables(in body: DOMElement, doc: DOMDocument) {
        // Mark tables inside figure.ltx_table and figures with subfigures.
        for figure in body.all("figure") {
            let isTable = figure.hasClass("ltx_table") || (figure.querySelector("table") != nil && figure.querySelector("img, svg") == nil)
            let hasNestedFigures = figure.querySelector("figure") != nil
            if isTable {
                figure.setAttribute("class", "paper-table")
            } else if hasNestedFigures {
                figure.setAttribute("class", "paper-figure figure-group")
            } else {
                figure.setAttribute("class", "paper-figure")
            }
        }

        // Wrap data tables in a horizontal scroll container so wide tables never break mobile layout.
        for table in body.all("table") {
            guard table.parentNode != nil else { continue }
            if let parent = table.parentNode as? DOMElement, parent.hasClass("table-scroll") { continue }
            let wrapper = doc.createElement("div")
            wrapper.setAttribute("class", "table-scroll")
            table.parentNode?.insertBefore(wrapper, table)
            wrapper.appendChild(table)
        }
    }

    private static func normalizeCallouts(in body: DOMElement) {
        for el in body.all(".ltx_theorem, .ltx_proof, .ltx_remark") {
            el.setAttribute("class", "paper-callout")
        }
    }

    private static func normalizeBibliography(in body: DOMElement, doc: DOMDocument) {
        for bib in body.all("section.ltx_bibliography, .ltx_bibliography") {
            bib.setLocalName("section")
            bib.setAttribute("id", bib.id.isEmpty ? "references" : bib.id)
            bib.setAttribute("class", "paper-references")
            if let h = bib.querySelector("h1, h2, h3, h4, h5, h6") {
                h.setLocalName("h2")
            }
            for item in bib.all("li.ltx_bibitem") {
                if let tag = item.querySelector(".ltx_tag_bibitem") {
                    tag.setAttribute("class", "bib-tag")
                }
            }
            if let list = bib.querySelector("ul, ol") {
                list.setLocalName("ol")
                list.setAttribute("class", "paper-biblist")
            }
        }
    }

    private static func normalizeHeadings(in body: DOMElement, doc: DOMDocument) {
        for heading in body.all("h1, h2, h3, h4, h5, h6") {
            if heading.localName == "h1" {
                heading.setLocalName("h2")
            }
            // Ensure section tags like "1" and title text have a clean space between them.
            for tag in heading.all(".ltx_tag") {
                if let next = tag.nextSibling, next.nodeType == .text,
                   let text = next as? DOMText, !text.data.hasPrefix(" "), !tag.textContent.hasSuffix(" ") {
                    text.data = " " + text.data
                }
            }
        }
        // Promote semantic section IDs onto headings if missing on the section itself.
        _ = doc
    }

    // MARK: - Strict Whitelist Sanitizer

    private static let allowedTags: Set<String> = [
        "section", "div", "p", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "dl", "dt", "dd",
        "blockquote", "pre", "code", "hr", "br",
        "figure", "figcaption", "img", "svg",
        "table", "caption", "thead", "tbody", "tfoot", "tr", "th", "td",
        "a", "strong", "b", "em", "i", "u", "s", "del", "mark", "small", "sub", "sup", "abbr", "span", "cite",
    ]

    private static let allowedClasses: Set<String> = [
        "paper-abstract", "paper-figure", "figure-group", "paper-table", "table-scroll",
        "paper-callout", "paper-references", "paper-biblist", "paper-footnotes",
        "paper-deflist", "item-label",
        "paper-ref", "footnote-ref", "bib-tag",
        "math", "math-inline", "math-display", "math-block", "math-row", "math-eqno",
    ]

    private static let dropEntirelyTags: Set<String> = [
        "script", "style", "iframe", "object", "embed", "form", "input",
        "button", "textarea", "select", "option", "noscript", "template", "canvas", "audio", "video",
    ]

    private static let structuralIDTags: Set<String> = [
        "section", "figure", "li", "h2", "h3", "h4", "h5",
    ]

    private static func sanitizeTree(_ root: DOMElement, doc: DOMDocument, referencedIDs: Set<String>) {
        let children = Array(root.childNodes)
        for child in children {
            switch child.nodeType {
            case .comment:
                child.remove()
            case .element:
                let el = child as! DOMElement
                sanitizeElement(el, doc: doc, referencedIDs: referencedIDs)
            default:
                break
            }
        }
    }

    private static func sanitizeElement(_ el: DOMElement, doc: DOMDocument, referencedIDs: Set<String>) {
        let tag = el.localName

        if dropEntirelyTags.contains(tag) {
            el.remove()
            return
        }

        // Preserve inline SVGs inside figures (already filtered out non-figure UI icons).
        if tag == "svg" {
            // Strip event handlers & scripts inside SVG.
            for bad in el.all("script, foreignObject") { bad.remove() }
            el.attributes = el.attributes.filter { !$0.name.lowercased().hasPrefix("on") }
            return
        }

        // Normalize LaTeXML bold/italic spans before stripping classes.
        if tag == "span" {
            let classes = el.classList
            if classes.contains("ltx_font_bold") {
                el.setLocalName("strong")
            } else if classes.contains("ltx_font_italic") || classes.contains("ltx_font_slant") {
                el.setLocalName("em")
            } else if classes.contains("ltx_font_typewriter") {
                el.setLocalName("code")
            }
        }

        // Recurse children first.
        sanitizeTree(el, doc: doc, referencedIDs: referencedIDs)

        let currentTag = el.localName
        if !allowedTags.contains(currentTag) {
            unwrap(el)
            return
        }

        // Filter attributes strictly by whitelist.
        let isMathBlock = el.hasClass("math-block")
        var kept: [DOMAttribute] = []
        for attr in el.attributes {
            let name = attr.name.lowercased()
            let val = attr.value
            switch name {
            case "id":
                if !val.isEmpty,
                   referencedIDs.contains(val) || structuralIDTags.contains(currentTag) || isMathBlock {
                    kept.append(DOMAttribute(name: "id", value: val))
                }
            case "class":
                let filtered = val.split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                    .filter { allowedClasses.contains($0) }
                if !filtered.isEmpty {
                    kept.append(DOMAttribute(name: "class", value: filtered.joined(separator: " ")))
                }
            case "href" where currentTag == "a":
                kept.append(DOMAttribute(name: "href", value: val))
            case "src" where currentTag == "img":
                kept.append(DOMAttribute(name: "src", value: val))
            case "alt" where currentTag == "img":
                kept.append(DOMAttribute(name: "alt", value: val))
            case "colspan", "rowspan":
                if (currentTag == "td" || currentTag == "th"), let n = Int(val), n > 1 {
                    kept.append(DOMAttribute(name: name, value: String(n)))
                }
            case "style":
                if (currentTag == "td" || currentTag == "th"),
                   val == "text-align:center" || val == "text-align:right" || val == "text-align:left" {
                    kept.append(DOMAttribute(name: "style", value: val))
                }
            case "data-latex":
                if !val.isEmpty { kept.append(DOMAttribute(name: "data-latex", value: val)) }
            default:
                break
            }
        }
        el.attributes = kept

        // Unwrap bare attribute-less spans/divs/cites to keep HTML compact and clean.
        if el.attributes.isEmpty {
            if currentTag == "span" || currentTag == "cite" {
                unwrap(el)
                return
            }
            if currentTag == "div" {
                // Only unwrap div when it has no direct meaningful text mixed with blocks, or just wraps block elements.
                let hasOnlyElementChildren = el.childNodes.allSatisfy {
                    $0.nodeType == .element || ($0.nodeType == .text && ($0 as! DOMText).data.trimmed.isEmpty)
                }
                if hasOnlyElementChildren {
                    unwrap(el)
                    return
                }
            }
        }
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
