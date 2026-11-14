// MARK: - MarkdownHTML.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Splits the HTML embedded in a Markdown note into tags and text.
//
// Markdown allows raw HTML, and Foundation's parser passes it through untouched: an
// inline tag arrives as a run of its own ("<b>", "</b>"), and a block of HTML as one run
// holding the whole block. Rendering a useful subset of that — see `NoteMarkdownRenderer`
// — starts with knowing where the tags are, which is all this file does.
//
// This is a TOKENIZER, not an HTML parser: it builds no tree and enforces no nesting. It
// recognizes comments, opening tags with their attributes, closing tags, and the text
// between them, and it decodes character references in text and attribute values. Input
// that is not well-formed is never an error — a "<" that does not begin a tag is text,
// and an unterminated tag or comment runs to the end of the input — because the input is
// whatever someone typed into a note.
//
// No dependency on the rest of the app.

import Foundation

// MARK: - NoteHTMLToken

enum NoteHTMLToken: Equatable, Sendable {
    /// Text between tags, with character references decoded. Whitespace is untouched.
    case text(String)
    /// `<name attr="value">`. The name and attribute names are lowercased.
    case open(name: String, attributes: [String: String])
    /// `</name>`, lowercased.
    case close(name: String)
    /// `<!-- … -->`, a doctype, or a processing instruction: nothing to show.
    case comment
}

// MARK: - NoteHTMLTokenizer

enum NoteHTMLTokenizer {

    static func tokenize(_ html: String) -> [NoteHTMLToken] {
        var tokens: [NoteHTMLToken] = []
        let scalars = Array(html.unicodeScalars)
        var index = 0
        var text = String.UnicodeScalarView()

        func flushText() {
            guard !text.isEmpty else { return }
            tokens.append(.text(decodeCharacterReferences(String(text))))
            text = String.UnicodeScalarView()
        }

        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar == "<", index + 1 < scalars.count else {
                text.append(scalar)
                index += 1
                continue
            }
            let next = scalars[index + 1]

            // <!-- comment -->, <!DOCTYPE …>, <?instruction?>
            if next == "!" || next == "?" {
                flushText()
                let isComment = index + 3 < scalars.count && scalars[index + 2] == "-" && scalars[index + 3] == "-"
                index += 2
                if isComment {
                    index += 2
                    while index < scalars.count {
                        if scalars[index] == "-", index + 2 < scalars.count,
                           scalars[index + 1] == "-", scalars[index + 2] == ">" {
                            index += 3
                            break
                        }
                        index += 1
                    }
                } else {
                    while index < scalars.count, scalars[index] != ">" { index += 1 }
                    index += 1
                }
                tokens.append(.comment)
                continue
            }

            // </name>
            if next == "/", index + 2 < scalars.count, isNameStart(scalars[index + 2]) {
                flushText()
                index += 2
                let name = readName(scalars, &index)
                while index < scalars.count, scalars[index] != ">" { index += 1 }
                index += 1
                tokens.append(.close(name: name))
                continue
            }

            // <name attributes>
            if isNameStart(next) {
                flushText()
                index += 1
                let name = readName(scalars, &index)
                let attributes = readAttributes(scalars, &index)
                tokens.append(.open(name: name, attributes: attributes))
                continue
            }

            // A "<" that begins nothing: "a < b".
            text.append(scalar)
            index += 1
        }
        flushText()
        return tokens
    }

    // MARK: Tags

    private static func isNameStart(_ scalar: Unicode.Scalar) -> Bool {
        (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
    }

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        isNameStart(scalar) || (scalar >= "0" && scalar <= "9") || scalar == "-" || scalar == "_" || scalar == ":"
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r" || scalar == "\u{0C}"
    }

    private static func readName(_ scalars: [Unicode.Scalar], _ index: inout Int) -> String {
        var name = String.UnicodeScalarView()
        while index < scalars.count, isNameScalar(scalars[index]) {
            name.append(scalars[index])
            index += 1
        }
        return String(name).lowercased()
    }

    /// Reads attributes up to and including the tag's closing ">". A later duplicate of
    /// an attribute is ignored, as in HTML.
    private static func readAttributes(_ scalars: [Unicode.Scalar], _ index: inout Int) -> [String: String] {
        var attributes: [String: String] = [:]
        while index < scalars.count {
            while index < scalars.count, isSpace(scalars[index]) || scalars[index] == "/" { index += 1 }
            guard index < scalars.count else { break }
            if scalars[index] == ">" { index += 1; break }

            var name = String.UnicodeScalarView()
            while index < scalars.count, !isSpace(scalars[index]),
                  scalars[index] != "=", scalars[index] != ">", scalars[index] != "/" {
                name.append(scalars[index])
                index += 1
            }
            while index < scalars.count, isSpace(scalars[index]) { index += 1 }

            var value = String.UnicodeScalarView()
            if index < scalars.count, scalars[index] == "=" {
                index += 1
                while index < scalars.count, isSpace(scalars[index]) { index += 1 }
                if index < scalars.count, scalars[index] == "\"" || scalars[index] == "'" {
                    let quote = scalars[index]
                    index += 1
                    while index < scalars.count, scalars[index] != quote {
                        value.append(scalars[index])
                        index += 1
                    }
                    index += 1
                } else {
                    // Up to a space or the tag's end — and not the "/" of a self-closing
                    // "/>", which is not part of the value.
                    while index < scalars.count, !isSpace(scalars[index]), scalars[index] != ">" {
                        if scalars[index] == "/", index + 1 < scalars.count, scalars[index + 1] == ">" { break }
                        value.append(scalars[index])
                        index += 1
                    }
                }
            }
            let key = String(name).lowercased()
            if !key.isEmpty, attributes[key] == nil {
                attributes[key] = decodeCharacterReferences(String(value))
            }
        }
        return attributes
    }

    // MARK: Character References

    /// The named references worth knowing in a note; anything else is left as written.
    private static let namedReferences: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "times": "×", "divide": "÷",
        "deg": "°", "plusmn": "±", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
        "sect": "§", "para": "¶", "laquo": "«", "raquo": "»", "check": "✓"
    ]

    /// Replaces `&name;`, `&#123;`, and `&#x1F600;` with what they stand for.
    static func decodeCharacterReferences(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = String()
        out.reserveCapacity(text.count)
        var rest = Substring(text)
        while let ampersand = rest.firstIndex(of: "&") {
            out += rest[..<ampersand]
            let after = rest[rest.index(after: ampersand)...]
            // A reference is short; a ";" far away belongs to something else.
            guard let semicolon = after.prefix(12).firstIndex(of: ";") else {
                out.append("&")
                rest = after
                continue
            }
            let body = after[..<semicolon]
            var replacement: String?
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                replacement = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map(String.init)
            } else if body.hasPrefix("#") {
                replacement = UInt32(body.dropFirst(), radix: 10).flatMap(Unicode.Scalar.init).map(String.init)
            } else {
                replacement = namedReferences[String(body)]
            }
            if let replacement {
                out += replacement
                rest = after[after.index(after: semicolon)...]
            } else {
                out.append("&")
                rest = after
            }
        }
        out += rest
        return out
    }
}
