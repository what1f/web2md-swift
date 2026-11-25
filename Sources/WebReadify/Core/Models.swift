import Foundation

/// High-level classification of a readified web document.
public enum DocumentKind: String, Sendable, Equatable, Codable {
    case article
    case paper
    case post
}

/// Preferred readable representation for rendering this document.
public enum ContentFormat: String, Sendable, Equatable, Codable {
    case markdown
    case cleanHTML = "clean_html"
}

/// The result of converting a web page into readable formats.
public struct WebReadifyDocument: Sendable, Equatable {
    public var url: URL
    public var title: String
    public var author: String
    public var site: String
    /// ISO 8601 date or date-time, empty when unknown.
    public var published: String
    public var description: String
    /// Cover or lead image URL, empty when there is none.
    public var image: String
    public var language: String
    public var favicon: String
    public var kind: DocumentKind
    public var preferredFormat: ContentFormat
    public var markdown: String
    /// Whitelist-cleaned semantic HTML suitable for direct reader rendering.
    public var cleanHTML: String?
    /// Original HTML fetched for this document when available and enabled.
    public var rawHTML: String?
    public var wordCount: Int
    /// Name of the parser that produced this document.
    public var parser: String
    /// Parser-specific values (e.g. `authorHandle` for X, `arxivID` / `pdfURL` for arXiv).
    public var extras: [String: String]

    public var hasReadableContent: Bool {
        !markdown.trimmed.isEmpty || !(cleanHTML?.trimmed.isEmpty ?? true)
    }

    public init(
        url: URL,
        title: String = "",
        author: String = "",
        site: String = "",
        published: String = "",
        description: String = "",
        image: String = "",
        language: String = "",
        favicon: String = "",
        kind: DocumentKind = .article,
        preferredFormat: ContentFormat = .markdown,
        markdown: String,
        cleanHTML: String? = nil,
        rawHTML: String? = nil,
        wordCount: Int? = nil,
        parser: String,
        extras: [String: String] = [:]
    ) {
        self.url = url
        self.title = title
        self.author = author
        self.site = site
        self.published = published
        self.description = description
        self.image = image
        self.language = language
        self.favicon = favicon
        self.kind = kind
        self.preferredFormat = preferredFormat
        self.markdown = markdown
        self.cleanHTML = cleanHTML
        self.rawHTML = rawHTML
        self.wordCount = wordCount ?? TextMetrics.countWords(markdown)
        self.parser = parser
        self.extras = extras
    }
}

public struct WebReadifyOptions: Sendable {
    /// Preferred content language (BCP 47), sent as `Accept-Language`.
    public var language: String?
    /// Include replies and comments from site-specific parsers.
    public var includeReplies: Bool
    /// Drop images from the generic pipeline output.
    public var removeImages: Bool
    /// Put the cover image at the top of the Markdown when a parser knows it.
    public var includeCoverImage: Bool
    /// Keep the fetched raw HTML on `WebReadifyDocument.rawHTML`.
    public var includeRawHTML: Bool
    /// Request timeout in seconds.
    public var timeout: TimeInterval
    /// Maximum page size in bytes.
    public var maxPageBytes: Int
    /// User agent for page requests; per-host overrides apply when nil.
    public var userAgent: String?

    public init(
        language: String? = nil,
        includeReplies: Bool = false,
        removeImages: Bool = false,
        includeCoverImage: Bool = true,
        includeRawHTML: Bool = true,
        timeout: TimeInterval = 20,
        maxPageBytes: Int = 10 * 1024 * 1024,
        userAgent: String? = nil
    ) {
        self.language = language
        self.includeReplies = includeReplies
        self.removeImages = removeImages
        self.includeCoverImage = includeCoverImage
        self.includeRawHTML = includeRawHTML
        self.timeout = timeout
        self.maxPageBytes = maxPageBytes
        self.userAgent = userAgent
    }
}

public enum WebReadifyError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case notHTML(String)
    case tooLarge
    case decodingFailed
    case noContent
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: "Invalid URL"
        case .httpStatus(let code): "Request failed with HTTP \(code)"
        case .notHTML(let type): "Not an HTML page (\(type))"
        case .tooLarge: "Page too large"
        case .decodingFailed: "Could not decode page"
        case .noContent: "No readable content"
        case .unavailable(let reason): reason
        }
    }
}
