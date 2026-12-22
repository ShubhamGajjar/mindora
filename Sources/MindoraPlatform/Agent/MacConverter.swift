import AVFoundation
import AppKit
import CoreText
import Foundation
import ImageIO
import MindoraCore
import PDFKit
import UniformTypeIdentifiers

/// The agent's conversions on macOS (M4.2): PDFKit, ImageIO, Vision (through `SlideOCR`),
/// AppKit's document readers, Core Text and AVFoundation. Everything stays on this Mac.
public struct MacConverter: AgentConverting {
    public init() {}

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: PDF

    public func imagesToPDF(_ images: [URL], output: URL) async throws {
        let document = PDFDocument()
        for (index, url) in images.enumerated() {
            guard let image = Self.image(at: url) else { throw Failure("\(url.lastPathComponent) isn't an image Mindora can read") }
            let picture = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            guard let page = PDFPage(image: picture) else { throw Failure("\(url.lastPathComponent) couldn't become a page") }
            document.insert(page, at: index)
        }
        try write(document, to: output)
    }

    public func mergePDFs(_ pdfs: [URL], output: URL) async throws {
        let merged = PDFDocument()
        for url in pdfs {
            let document = try Self.pdf(url)
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index)?.copy() as? PDFPage else { continue }
                merged.insert(page, at: merged.pageCount)
            }
        }
        try write(merged, to: output)
    }

    public func splitPDF(_ pdf: URL, ranges: [ClosedRange<Int>], outputs: [URL]) async throws {
        let document = try Self.pdf(pdf)
        var written: [URL] = []
        do {
            for (range, output) in zip(ranges, outputs) {
                let part = PDFDocument()
                for number in range {
                    guard let page = document.page(at: number - 1)?.copy() as? PDFPage else { throw Failure("page \(number) isn't there") }
                    part.insert(page, at: part.pageCount)
                }
                try write(part, to: output)
                written.append(output)
            }
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    public func pageCount(of pdf: URL) async throws -> Int { try Self.pdf(pdf).pageCount }

    public func compressPDF(_ pdf: URL, output: URL) async throws {
        let document = try Self.pdf(pdf)
        guard document.write(to: output, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]) else {
            throw Failure("the smaller PDF couldn't be written")
        }
    }

    private func write(_ document: PDFDocument, to output: URL) throws {
        guard document.pageCount > 0 else { throw Failure("there are no pages to write") }
        guard document.write(to: output) else { throw Failure("\(output.lastPathComponent) couldn't be written") }
    }

    static func pdf(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url) else { throw Failure("\(url.lastPathComponent) isn't a PDF Mindora can read") }
        guard !document.isLocked else { throw Failure("\(url.lastPathComponent) is locked with a password") }
        return document
    }

    // MARK: Images

    /// The image, turned upright as its EXIF orientation says.
    static func image(at url: URL, maxPixels: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longest = max(width, height, 1)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels ?? longest, longest),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    public func convertImage(_ image: URL, format: String, maxPixels: Int?, output: URL) async throws {
        guard let picture = Self.image(at: image, maxPixels: maxPixels) else { throw Failure("\(image.lastPathComponent) isn't an image Mindora can read") }
        let type = format == "png" ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, type.identifier as CFString, 1, nil) else {
            throw Failure("\(output.lastPathComponent) couldn't be made")
        }
        CGImageDestinationAddImage(destination, picture, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure("\(output.lastPathComponent) couldn't be written") }
    }

    public func recognizeText(in image: URL) async throws -> String {
        if image.pathExtension.lowercased() == "pdf" {
            let document = try Self.pdf(image)
            if let text = document.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
            // A scan: each page drawn and read, the first 20.
            var pages: [String] = []
            for index in 0..<min(document.pageCount, 20) {
                guard let page = document.page(at: index) else { continue }
                let picture = page.thumbnail(of: NSSize(width: 2000, height: 2000), for: .mediaBox)
                guard let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
                pages.append(await SlideOCR.read(image).text)
            }
            return pages.joined(separator: "\n\n")
        }
        guard let picture = Self.image(at: image, maxPixels: 4_000) else { throw Failure("\(image.lastPathComponent) isn't an image Mindora can read") }
        return await SlideOCR.read(picture).text
    }

    // MARK: Text

    public func extractText(from file: URL) async throws -> String {
        let ext = file.pathExtension.lowercased()
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        // A limit, so a huge file can't take minutes (review fix).
        guard size <= (ext == "pdf" ? 200 << 20 : 20 << 20) else { throw Failure("\(file.lastPathComponent) is too big to read") }
        if ext == "pdf" { return try Self.pdf(file).string ?? "" }
        if ["pptx", "xlsx", "key", "numbers", "pages"].contains(ext) {
            throw Failure("Mindora can't read .\(ext) files yet (documents come in M4.3)")
        }
        let readable: Set<String> = ["docx", "doc", "rtf", "rtfd", "html", "htm", "odt", "webarchive", "txt", "md"]
        guard readable.contains(ext) else {
            // Any other file: read as UTF-8 text when it is text.
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count <= 8 << 20,
                let text = String(data: data, encoding: .utf8)
            else { throw Failure("\(file.lastPathComponent) isn't a kind of file Mindora can read") }
            return text
        }
        if ["txt", "md"].contains(ext) {
            return String(decoding: try Data(contentsOf: file, options: .mappedIfSafe), as: UTF8.self)
        }
        // Only HTML goes through WebKit, which wants the main thread, and only a modest page; the
        // rest is read here (review fix: "Nothing blocks the main actor").
        if ["html", "htm", "webarchive"].contains(ext) {
            guard size <= 4 << 20 else { throw Failure("\(file.lastPathComponent) is too big a web page to read") }
            return try await MainActor.run { try NSAttributedString(url: file, options: [:], documentAttributes: nil).string }
        }
        return try NSAttributedString(url: file, options: [:], documentAttributes: nil).string
    }

    // MARK: Pages (M4.3)

    public func extractPages(from file: URL) async throws -> (pages: [String], unit: String) {
        let ext = file.pathExtension.lowercased()
        switch ext {
        case "pdf":
            let document = try Self.pdf(file)
            var pages = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
            // A scan has no text layer: its pages are read (OCR), the first 50.
            if pages.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                pages = []
                for index in 0..<min(document.pageCount, 50) {
                    guard let page = document.page(at: index),
                        let image = page.thumbnail(of: NSSize(width: 2000, height: 2000), for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
                    else { continue }
                    pages.append(await SlideOCR.read(image).text)
                }
            }
            return (pages, "page")
        case "pptx":
            let order = try await Self.orderedParts(file, list: "ppt/presentation.xml", rels: "ppt/_rels/presentation.xml.rels", entry: "p:sldId", base: "ppt/")
            return (try await Self.zipParts(file, folder: "ppt/slides/", prefix: "slide", order: order).map(Self.slideText), "slide")
        case "xlsx":
            let shared = Self.sharedStrings(try await Self.zipPart(file, "xl/sharedStrings.xml"))
            let order = try await Self.orderedParts(file, list: "xl/workbook.xml", rels: "xl/_rels/workbook.xml.rels", entry: "sheet", base: "xl/")
            return (try await Self.zipParts(file, folder: "xl/worksheets/", prefix: "sheet", order: order).map { Self.sheetText($0, shared: shared) }, "sheet")
        case "heic", "heif", "jpg", "jpeg", "png", "tiff", "tif", "gif", "bmp", "webp":
            return ([try await recognizeText(in: file)], "page")
        default:
            return ([try await extractText(from: file)], "page")
        }
    }

    /// One file inside a zip (Office files are zips of XML); "" when it isn't there.
    static func zipPart(_ file: URL, _ part: String) async throws -> String {
        let outcome = try await ProcessRunner.run("/usr/bin/unzip", ["-p", file.path, part], timeout: 30, maxBytes: 32 << 20)
        return outcome.status == 0 ? outcome.output : ""
    }

    /// The slides or sheets in the order you see them: the deck's or workbook's own list
    /// (`p:sldId` / `sheet` entries and their relationships), never the file names' numbers, which
    /// stay put when slides move or sheets go (review fix). Nil when it can't be read.
    static func orderedParts(_ file: URL, list: String, rels: String, entry: String, base: String) async throws -> [String]? {
        let listing = try await zipPart(file, list)
        let relations = try await zipPart(file, rels)
        guard !listing.isEmpty, !relations.isEmpty else { return nil }
        var targets: [String: String] = [:]
        for relation in matchesAll(of: "<Relationship [^>]*>", in: relations) {
            guard let id = attribute("Id", in: relation), let target = attribute("Target", in: relation) else { continue }
            targets[id] = target.hasPrefix("/") ? String(target.dropFirst()) : base + target
        }
        let order = matchesAll(of: "<\(entry) [^>]*>", in: listing).compactMap { element in attribute("r:id", in: element).flatMap { targets[$0] } }
        return order.isEmpty ? nil : order
    }

    static func attribute(_ name: String, in element: String) -> String? {
        matches(of: "\\s\(NSRegularExpression.escapedPattern(for: name))=\"([^\"]*)\"", in: element).first
    }

    /// Every whole match.
    static func matchesAll(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// The numbered parts in a zip's folder ("slide1.xml", "slide2.xml"…): in `order` when given,
    /// in number order otherwise.
    static func zipParts(_ file: URL, folder: String, prefix: String, order: [String]? = nil) async throws -> [String] {
        let listing = try await ProcessRunner.output("/usr/bin/unzip", ["-Z1", file.path], timeout: 30)
        let numbered = listing.split(separator: "\n").map(String.init).compactMap { name -> (Int, String)? in
            guard name.hasPrefix(folder + prefix), name.hasSuffix(".xml"), !name.dropFirst(folder.count).contains("/") else { return nil }
            return Int(name.dropFirst(folder.count + prefix.count).dropLast(4)).map { ($0, name) }
        }.sorted { $0.0 < $1.0 }.map(\.1)
        let present = Set(numbered)
        let names = order.map { $0.filter(present.contains) }.flatMap { $0.isEmpty ? nil : $0 } ?? numbered
        var parts: [String] = []
        for name in names.prefix(500) { parts.append(try await zipPart(file, name)) }
        return parts
    }

    /// A slide's text: its runs (`<a:t>`), a line per paragraph.
    static func slideText(_ xml: String) -> String {
        xml.components(separatedBy: "</a:p>").map { paragraph in
            matches(of: "<a:t>([^<]*)</a:t>", in: paragraph).joined()
        }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    static func sharedStrings(_ xml: String) -> [String] {
        xml.components(separatedBy: "</si>").dropLast().map { item in matches(of: "<t[^>]*>([^<]*)</t>", in: item).joined() }
    }

    /// A sheet's rows, cells joined with " | ": shared strings looked up, numbers and inline text as is.
    static func sheetText(_ xml: String, shared: [String]) -> String {
        xml.components(separatedBy: "</row>").map { row in
            row.components(separatedBy: "</c>").compactMap { cell -> String? in
                guard let open = cell.range(of: "<c ") else { return nil }
                let body = cell[open.lowerBound...]
                if let inline = matches(of: "<t[^>]*>([^<]*)</t>", in: String(body)).first { return inline }
                guard let value = matches(of: "<v>([^<]*)</v>", in: String(body)).first else { return nil }
                if body.contains("t=\"s\""), let index = Int(value), shared.indices.contains(index) { return shared[index] }
                return value
            }.joined(separator: " | ")
        }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The first group of every match, XML entities decoded.
    static func matches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { decoded(String(text[$0])) }
        }
    }

    static func decoded(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: Markdown to PDF

    public func markdownToPDF(_ markdown: String, output: URL) async throws {
        let text = Self.attributed(markdown)
        let pageSize = CGSize(width: 595, height: 842)  // A4
        let margin: CGFloat = 56
        var box = CGRect(origin: .zero, size: pageSize)
        guard let context = CGContext(output as CFURL, mediaBox: &box, nil) else { throw Failure("\(output.lastPathComponent) couldn't be made") }
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        var start = 0
        repeat {
            context.beginPDFPage(nil)
            let path = CGPath(rect: CGRect(x: margin, y: margin, width: pageSize.width - 2 * margin, height: pageSize.height - 2 * margin), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: start, length: 0), path, nil)
            CTFrameDraw(frame, context)
            let visible = CTFrameGetVisibleStringRange(frame)
            context.endPDFPage()
            guard visible.length > 0 else { break }
            start += visible.length
        } while start < text.length
        context.closePDF()
    }

    /// Markdown as styled text: headings, lists, quotes and code blocks by line; bold, italic, code
    /// and links within lines.
    static func attributed(_ markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 11)
        var inCode = false
        for line in markdown.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inCode.toggle()
                continue
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 4
            var font = body
            var content = line
            if inCode {
                font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
                result.append(NSAttributedString(string: line + "\n", attributes: [.font: font, .paragraphStyle: paragraph]))
                continue
            }
            if let heading = line.prefix(while: { $0 == "#" }).count as Int?, heading > 0, heading <= 6, line.dropFirst(heading).hasPrefix(" ") {
                font = NSFont.boldSystemFont(ofSize: [22, 18, 15, 13, 12, 11][heading - 1])
                content = String(line.dropFirst(heading + 1))
                paragraph.paragraphSpacingBefore = 8
            } else if let marker = ["- ", "* ", "+ "].first(where: { line.trimmingCharacters(in: .whitespaces).hasPrefix($0) }) {
                let indent = CGFloat(line.prefix { $0 == " " }.count / 2) * 14
                content = "•\t" + line.trimmingCharacters(in: .whitespaces).dropFirst(marker.count)
                paragraph.headIndent = indent + 14
                paragraph.firstLineHeadIndent = indent
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent + 14)]
            } else if line.hasPrefix("> ") {
                content = String(line.dropFirst(2))
                paragraph.headIndent = 14
                paragraph.firstLineHeadIndent = 14
                font = NSFontManager.shared.convert(body, toHaveTrait: .italicFontMask)
            }
            result.append(inline(content, font: font, paragraph: paragraph))
            result.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: paragraph]))
        }
        return result
    }

    static func inline(_ text: String, font: NSFont, paragraph: NSParagraphStyle) -> NSAttributedString {
        let parsed = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            if intent.contains(.code) { runFont = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular) }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .paragraphStyle: paragraph]
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return result
    }

    // MARK: Media

    public func transcode(_ media: URL, format: String, output: URL) async throws {
        let asset = AVURLAsset(url: media)
        let preset = format == "m4a" ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw Failure("\(media.lastPathComponent) can't be converted to \(format)")
        }
        try await session.export(to: output, as: format == "m4a" ? .m4a : .mp4)
    }
}
