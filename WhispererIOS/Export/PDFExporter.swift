//
//  PDFExporter.swift
//  WhispererIOS
//
//  US Letter PDF via UIGraphicsPDFRenderer + Core Text pagination. Each paragraph gets its
//  own writing direction from its first strong character, so a Hebrew line is laid out
//  right-to-left and right-aligned while an English line next to it stays left-to-right.
//  System fonts cascade to cover Hebrew, Cyrillic and every other script iOS ships.
//

import CoreText
import Foundation
import UIKit

nonisolated enum PDFExporter {
    static let pageSize = CGSize(width: 612, height: 792)
    static let margin: CGFloat = 54

    static func render(_ doc: ExportDocument, options: ExportOptions, to url: URL) throws {
        let text = attributedDocument(doc, options: options)
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let bounds = CGRect(origin: .zero, size: pageSize)
        let box = bounds.insetBy(dx: margin, dy: margin)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: doc.recording.title,
                               kCGPDFContextCreator as String: "Whisperer"]
        let renderer = UIGraphicsPDFRenderer(bounds: bounds, format: format)

        try renderer.writePDF(to: url) { context in
            var location = 0
            let length = text.length
            repeat {
                context.beginPage()
                let cg = context.cgContext
                // Core Text draws in a flipped (bottom-left origin) space.
                cg.saveGState()
                cg.textMatrix = .identity
                cg.translateBy(x: 0, y: pageSize.height)
                cg.scaleBy(x: 1, y: -1)
                let path = CGPath(rect: CGRect(x: box.minX, y: margin, width: box.width, height: box.height), transform: nil)
                var frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), path, nil)
                var consumed = CTFrameGetVisibleStringRange(frame).length
                if consumed == 0 {
                    // Nothing fits (a line taller than the page). Lay the rest out on a very tall
                    // canvas and take exactly its first line, so every character is still
                    // emitted and pagination always advances.
                    let tall = CGPath(rect: CGRect(x: box.minX, y: margin - box.height * 50, width: box.width, height: box.height * 51), transform: nil)
                    let tallFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), tall, nil)
                    let lines = CTFrameGetLines(tallFrame) as? [CTLine] ?? []
                    consumed = max(1, lines.first.map { CTLineGetStringRange($0).length } ?? (length - location))
                    frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: consumed), tall, nil)
                }
                CTFrameDraw(frame, cg)
                cg.restoreGState()
                location += consumed
            } while location < length
        }
    }

    static func attributedDocument(_ doc: ExportDocument, options: ExportOptions) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let titleFont = UIFont.systemFont(ofSize: 20, weight: .bold)
        let headingFont = UIFont.systemFont(ofSize: 14, weight: .semibold)
        let bodyFont = UIFont.systemFont(ofSize: 11)
        let metaFont = UIFont.systemFont(ofSize: 10)

        func add(_ text: String, font: UIFont, color: UIColor = .black, spacingAfter: CGFloat = 6) {
            out.append(NSAttributedString(string: text + "\n", attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraphStyle(for: text, spacingAfter: spacingAfter),
            ]))
        }

        add(doc.recording.title, font: titleFont, spacingAfter: 2)
        add(doc.recording.createdAt.formatted(date: .abbreviated, time: .shortened) + " · " + ExportFormatters.clock(doc.recording.duration),
            font: metaFont, color: .darkGray, spacingAfter: 14)

        if let a = doc.artifact?.artifact {
            for section in ExportFormatters.notesSections(a, options) {
                add(section.title, font: headingFont)
                switch section.body {
                case .paragraph(let text): add(text, font: bodyFont, spacingAfter: 12)
                case .bullets(let lines):
                    lines.forEach { add("• " + $0, font: bodyFont, spacingAfter: 3) }
                    add("", font: bodyFont, spacingAfter: 6)
                }
            }
        }

        add(String(localized: "Transcript"), font: headingFont)
        for line in ExportFormatters.transcriptLines(doc, options: options, bold: false) {
            add(line, font: bodyFont, spacingAfter: 5)
        }
        return out
    }

    /// Writing direction from the first strong character of the paragraph, ignoring the
    /// "[00:12] Speaker:" prefix's digits and punctuation (they are weak or neutral).
    static func paragraphStyle(for text: String, spacingAfter: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let rtl = isRightToLeft(text)
        style.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        style.alignment = rtl ? .right : .left
        style.paragraphSpacing = spacingAfter
        style.lineBreakMode = .byWordWrapping
        return style
    }

    /// RTL when most strong letters are Hebrew/Arabic-family, so a Latin speaker label in
    /// front of Hebrew speech ("S1: שלום לכולם") does not flip it, nor one Hebrew word in
    /// an English sentence.
    static func isRightToLeft(_ text: String) -> Bool {
        var rtl = 0, ltr = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: rtl += 1
            default: ltr += 1
            }
        }
        return rtl > ltr
    }
}
