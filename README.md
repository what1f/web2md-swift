# WebReadify

Turn web pages into clean, readable documents (Markdown, clean semantic HTML, and raw HTML), on device, in Swift.

- **Multi-format output** — every conversion exposes `markdown`, `cleanHTML` (whitelist-cleaned semantic HTML), `rawHTML`, `kind` (`article`, `paper`, `post`), and `preferredFormat`.
- **Generic extractor** — a port of [Defuddle](https://github.com/kepano/defuddle): finds the main content, strips clutter, standardizes footnotes, code, math, callouts and images, then converts to Markdown with Turndown's semantics.
- **Site parsers through rules** — requests are routed by URL or page content to dedicated parsers, with the generic extractor as the fallback.
- **arXiv papers** — `/pdf/`, `/abs/`, `/html/` and `ar5iv` URLs resolved to LaTeXML HTML, preserving equations (LaTeX), multi-panel SVG/PNG figures, complex tables (`colspan`/`rowspan`), footnotes, and internal citation/figure anchors.
- **X (Twitter)** — posts, threads, quotes, media and long-form Articles with their cover image, headings, lists, quotes, code, embedded media and links.
- **WeChat Official Accounts** — article text, inline images, author, account name, and publication time from public article links.

Requires iOS 17 / macOS 14, Swift 6.

## Install

```swift
.package(url: "https://github.com/what1f/webreadify.git", from: "0.2.0")
```

## Use

```swift
import WebReadify

let readify = WebReadify()
let doc = try await readify.convert("https://arxiv.org/pdf/2611.05306")
print(doc.title, doc.author, doc.kind, doc.preferredFormat)
print(doc.cleanHTML ?? doc.markdown)

// HTML you already have
let saved = try await readify.convert(html: html, url: pageURL)
```

## CLI

```sh
swift run webreadify https://example.com/post
swift run webreadify https://arxiv.org/pdf/2611.05306 --format clean-html
swift run webreadify https://example.com/post --format raw-html
swift run webreadify saved.html --url https://example.com/post --format json
```

Options: `--format md|clean-html|raw-html|json`, `--json`, `--html`, `--raw-html`, `--no-cover`, `--lang <tag>`, `--replay <file>`.

## License

MIT. The generic extractor and Markdown conversion are derived from Defuddle by Steph Ango.
