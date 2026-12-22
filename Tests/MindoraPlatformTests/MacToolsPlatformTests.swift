import AppKit
import Foundation
import ImageIO
import MindoraCore
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import MindoraPlatform

// M4.2a: the Mac tools' conversions and file services on generated files in a temporary folder
// (never the user's files, and never the user's Trash).

struct ConverterFixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-convert-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func url(_ name: String) -> URL { folder.appending(path: name) }

    /// A white image with black text, as PNG.
    func image(_ name: String, text: String = "", width: Int = 1200, height: Int = 400) throws -> URL {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if !text.isEmpty {
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            (text as NSString).draw(at: NSPoint(x: 40, y: height / 2 - 40), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 72), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
        }
        let url = url(name)
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }
}

@Suite struct MacConverterTests {
    let convert = MacConverter()

    @Test func imagesBecomeAPDFAndPDFsMergeAndSplit() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let images = [try fixture.image("a.png"), try fixture.image("b.png")]
        try await convert.imagesToPDF(images, output: fixture.url("two.pdf"))
        #expect(try await convert.pageCount(of: fixture.url("two.pdf")) == 2)
        try await convert.mergePDFs([fixture.url("two.pdf"), fixture.url("two.pdf")], output: fixture.url("four.pdf"))
        #expect(try await convert.pageCount(of: fixture.url("four.pdf")) == 4)
        try await convert.splitPDF(fixture.url("four.pdf"), ranges: [1...3, 4...4], outputs: [fixture.url("p1.pdf"), fixture.url("p2.pdf")])
        #expect(try await convert.pageCount(of: fixture.url("p1.pdf")) == 3)
        #expect(try await convert.pageCount(of: fixture.url("p2.pdf")) == 1)
        try await convert.compressPDF(fixture.url("four.pdf"), output: fixture.url("small.pdf"))
        #expect(try await convert.pageCount(of: fixture.url("small.pdf")) == 4)
        // A page beyond the end: nothing half-written is left.
        await #expect(throws: (any Error).self) {
            try await convert.splitPDF(fixture.url("p2.pdf"), ranges: [1...1, 2...2], outputs: [fixture.url("x1.pdf"), fixture.url("x2.pdf")])
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.url("x1.pdf").path))
        await #expect(throws: (any Error).self) { try await convert.imagesToPDF([fixture.url("missing.png")], output: fixture.url("none.pdf")) }
    }

    @Test func imagesConvertAndShrink() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.image("big.png", width: 2000, height: 1000)
        try await convert.convertImage(image, format: "jpg", maxPixels: 500, output: fixture.url("small.jpg"))
        let source = try #require(CGImageSourceCreateWithURL(fixture.url("small.jpg") as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 500)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 250)
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    }

    @Test func textIsReadFromImagesAndDocuments() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let receipt = try fixture.image("receipt.png", text: "TOTAL 42")
        #expect(try await convert.recognizeText(in: receipt).contains("TOTAL 42"))
        let rtf = NSAttributedString(string: "Budget approved for Q1")
        try rtf.rtf(from: NSRange(location: 0, length: rtf.length))!.write(to: fixture.url("memo.rtf"))
        #expect(try await convert.extractText(from: fixture.url("memo.rtf")).contains("Budget approved"))
        try Data("<html><body><h1>Agenda</h1><p>Hiring plan</p></body></html>".utf8).write(to: fixture.url("page.html"))
        let html = try await convert.extractText(from: fixture.url("page.html"))
        #expect(html.contains("Agenda") && html.contains("Hiring plan"))
        try Data("x".utf8).write(to: fixture.url("deck.pptx"))
        await #expect(throws: (any Error).self) { try await convert.extractText(from: fixture.url("deck.pptx")) }
    }

    @Test func markdownBecomesAPDFWithItsText() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let markdown = "# Weekly plan\n\nShip **M4.2** this week.\n\n- Files\n- Convert\n\n```\ncode block\n```\n" + String(repeating: "More text. ", count: 600)
        try await convert.markdownToPDF(markdown, output: fixture.url("plan.pdf"))
        let document = try #require(PDFDocument(url: fixture.url("plan.pdf")))
        #expect(document.pageCount >= 2)
        let text = document.string ?? ""
        #expect(text.contains("Weekly plan") && text.contains("M4.2") && text.contains("code block"))
        #expect(!text.contains("**"))
    }
}

@Suite struct MacFileServicesTests {
    @Test func zipsOneFolderOrSeveralFiles() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let files = MacFileServices()
        let a = try fixture.image("a.png")
        let b = try fixture.image("b.png")
        try await files.zip([a, b], to: fixture.url("Pictures.zip"))
        #expect(FileManager.default.fileExists(atPath: fixture.url("Pictures.zip").path))
        try await files.zip([a], to: fixture.url("One.zip"))
        #expect((try FileManager.default.attributesOfItem(atPath: fixture.url("One.zip").path)[.size] as? NSNumber)?.intValue ?? 0 > 0)
    }

    @Test func tagsRoundTrip() throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let files = MacFileServices()
        let file = try fixture.image("tagged.png")
        try files.setTags(["Work", "Receipts"], on: file)
        #expect(Set(try files.tags(of: file)) == ["Work", "Receipts"])
        try files.setTags([], on: file)
        #expect(try files.tags(of: file).isEmpty)
    }
}

// M4.3: a document's text by page, slide or sheet.
@Suite struct DocumentPagesTests {
    /// A zip of `parts` (path → text), as an Office file is.
    func office(_ name: String, _ parts: [String: String], in fixture: ConverterFixture) throws -> URL {
        let staging = fixture.url("staging-\(UUID().uuidString)")
        for (path, text) in parts {
            let url = staging.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let output = fixture.url(name)
        let zip = Process()
        zip.executableURL = URL(filePath: "/usr/bin/zip")
        zip.currentDirectoryURL = staging
        zip.arguments = ["-q", "-r", output.path, "."]
        try zip.run()
        zip.waitUntilExit()
        return output
    }

    @Test func pdfPagesSlidesAndSheets() async throws {
        let fixture = try ConverterFixture()
        defer { fixture.cleanUp() }
        let convert = MacConverter()
        try await convert.markdownToPDF("# Terms\n\n" + String(repeating: "Payment is due in thirty days. ", count: 200), output: fixture.url("terms.pdf"))
        let pdf = try await convert.extractPages(from: fixture.url("terms.pdf"))
        #expect(pdf.unit == "page" && pdf.pages.count >= 2 && pdf.pages[0].contains("Terms"))

        let slides = try office("deck.pptx", [
            "ppt/slides/slide2.xml": "<p:sld><a:p><a:r><a:t>Second slide</a:t></a:r></a:p></p:sld>",
            "ppt/slides/slide1.xml": "<p:sld><a:p><a:r><a:t>Q1 plan</a:t></a:r></a:p><a:p><a:r><a:t>Hiring &amp; budget</a:t></a:r></a:p></p:sld>",
            "ppt/slides/_rels/slide1.xml.rels": "<x/>",
        ], in: fixture)
        let deck = try await convert.extractPages(from: slides)
        #expect(deck.unit == "slide" && deck.pages == ["Q1 plan\nHiring & budget", "Second slide"])

        // Slide 2's file shown first: the deck's own order counts, not the file numbers.
        let moved = try office("moved.pptx", [
            "ppt/slides/slide1.xml": "<p:sld><a:p><a:r><a:t>File one</a:t></a:r></a:p></p:sld>",
            "ppt/slides/slide2.xml": "<p:sld><a:p><a:r><a:t>File two</a:t></a:r></a:p></p:sld>",
            "ppt/presentation.xml": "<p:presentation><p:sldIdLst><p:sldId id=\"257\" r:id=\"rId3\"/><p:sldId id=\"256\" r:id=\"rId2\"/></p:sldIdLst></p:presentation>",
            "ppt/_rels/presentation.xml.rels": "<Relationships><Relationship Id=\"rId2\" Type=\"slide\" Target=\"slides/slide1.xml\"/><Relationship Id=\"rId3\" Type=\"slide\" Target=\"slides/slide2.xml\"/></Relationships>",
        ], in: fixture)
        #expect(try await convert.extractPages(from: moved).pages == ["File two", "File one"])

        let sheet = try office("numbers.xlsx", [
            "xl/sharedStrings.xml": "<sst><si><t>Item</t></si><si><t>Cost</t></si><si><t>Laptops</t></si></sst>",
            "xl/worksheets/sheet1.xml": "<worksheet><sheetData><row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"B1\" t=\"s\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\" t=\"s\"><v>2</v></c><c r=\"B2\"><v>4200</v></c></row></sheetData></worksheet>",
        ], in: fixture)
        let book = try await convert.extractPages(from: sheet)
        #expect(book.unit == "sheet" && book.pages == ["Item | Cost\nLaptops | 4200"])
    }
}
