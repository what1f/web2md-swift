import Foundation
import WebReadify

let usage = """
Usage:
  webreadify <url>                      Convert a web page
  webreadify <file.html> --url <url>    Convert a saved page
Options:
  --format <fmt>  Output format: md (default), clean-html, raw-html, json
  --json          Shorthand for --format json
  --html          Shorthand for --format clean-html
  --raw-html      Shorthand for --format raw-html
  --no-cover      Leave the cover image out of the Markdown
  --lang <tag>    Preferred language
  --replay <f>    Answer requests from a JSON file of {"<url>": <response body>}
"""

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}
@MainActor func value(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

let formatArg = value("--format")
let asJSON = flag("--json")
let asCleanHTML = flag("--html")
let asRawHTML = flag("--raw-html")
let noCover = flag("--no-cover")
let language = value("--lang")
let pageURL = value("--url")
let replayFile = value("--replay")

let outputFormat: String = {
    if let formatArg { return formatArg.lowercased() }
    if asJSON { return "json" }
    if asRawHTML { return "raw-html" }
    if asCleanHTML { return "clean-html" }
    return "md"
}()

/// Serves saved responses; unknown URLs get a 404.
struct ReplayClient: HTTPClient {
    let responses: [String: Data]

    init(file: String) throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String: Any] ?? [:]
        var responses: [String: Data] = [:]
        for (url, body) in object {
            if let text = body as? String { responses[url] = Data(text.utf8) }
            else { responses[url] = try JSONSerialization.data(withJSONObject: body) }
        }
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let body = responses[url.absoluteString]
        let type = body.map { $0.first == UInt8(ascii: "{") ? "application/json" : "text/html" } ?? "text/plain"
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: ["Content-Type": type])!
        return (body ?? Data(), response)
    }
}

guard let input = arguments.first else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}

var options = WebReadifyOptions(language: language)
options.includeCoverImage = !noCover
let client: HTTPClient
if let replayFile {
    do { client = try ReplayClient(file: replayFile) } catch {
        FileHandle.standardError.write(Data("webreadify: cannot read \(replayFile)\n".utf8))
        exit(2)
    }
} else {
    client = URLSessionHTTPClient()
}
let engine = WebReadify(client: client, options: options)

@MainActor func run() async -> Int32 {
    do {
        let document: WebReadifyDocument
        if FileManager.default.fileExists(atPath: input) {
            let data = try Data(contentsOf: URL(fileURLWithPath: input))
            guard let html = HTMLDecoding.decode(data, contentType: "") else { throw WebReadifyError.decodingFailed }
            let url = URL(string: pageURL ?? "https://example.com/") ?? URL(string: "https://example.com/")!
            document = try await engine.convert(html: html, url: url)
        } else {
            document = try await engine.convert(input)
        }
        switch outputFormat {
        case "json":
            var object: [String: Any] = [
                "url": document.url.absoluteString, "title": document.title, "author": document.author,
                "site": document.site, "published": document.published, "description": document.description,
                "image": document.image, "language": document.language, "favicon": document.favicon,
                "kind": document.kind.rawValue, "preferredFormat": document.preferredFormat.rawValue,
                "wordCount": document.wordCount, "parser": document.parser, "markdown": document.markdown,
                "extras": document.extras,
            ]
            if let cleanHTML = document.cleanHTML { object["cleanHTML"] = cleanHTML }
            if let rawHTML = document.rawHTML { object["rawHTML"] = rawHTML }
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
        case "clean-html", "html":
            print(document.cleanHTML ?? "")
        case "raw-html", "raw":
            print(document.rawHTML ?? "")
        case "md", "markdown":
            print("---")
            for (key, value) in [("title", document.title), ("author", document.author), ("site", document.site),
                                 ("published", document.published), ("image", document.image),
                                 ("kind", document.kind.rawValue), ("parser", document.parser)]
                where !value.isEmpty {
                print("\(key): \(value)")
            }
            print("---\n")
            print(document.markdown)
        default:
            FileHandle.standardError.write(Data("webreadify: unknown format '\(outputFormat)'\n".utf8))
            return 2
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("webreadify: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

exit(await run())
