import Foundation

/// Rewrites alpha masks (`<mask style="mask-type:alpha">`) into equivalent
/// luminance masks before a document is handed to CoreSVG.
///
/// CoreSVG ignores `mask-type` and always masks by luminance × alpha. Design
/// tools (Figma in particular) export alpha masks whose content is black at
/// partial opacity: its luminance is zero, so whatever the mask applies to
/// disappears. Painting the mask content white while keeping every opacity
/// makes luminance × alpha equal to alpha, which renders the same whether or
/// not the renderer understands `mask-type`.
///
/// What is rewritten inside each alpha mask:
/// - `fill`, `stroke` and `stop-color`, as attributes or inline `style`
///   declarations, keeping any alpha a color carries (`#0008`, `rgba()`, …);
/// - direct children get the fill/stroke they would inherit, made explicit,
///   because fill defaults to black;
/// - gradients and patterns referenced with `url(#…)`, and elements referenced
///   by `<use>`, are cloned (white) into a `<defs>` at the end of the document,
///   so other users of the originals are unaffected.
///
/// The rewrite is textual and conservative: documents without `mask-type` are
/// returned untouched, and anything the scanner doesn't understand (DTD
/// internal subsets, malformed markup, non-UTF-8 bytes) leaves the document
/// as it was. Rules in `<style>` sheets are not rewritten.
///
/// Keep in sync with `NitroSvgAlphaMasks.kt`: both platforms must produce the
/// same output for the same input.
enum NitroSvgAlphaMasks {
  private static let marker = Data("mask-type".utf8)

  static func rewrite(_ data: Data) -> Data {
    guard data.range(of: marker) != nil,
          String(data: data, encoding: .utf8) != nil,
          let document = SvgMarkup(bytes: [UInt8](data)),
          let output = AlphaMaskRewriter(document).run() else {
      return data
    }
    return Data(output)
  }
}

// MARK: - Markup scanner

private struct SvgAttribute {
  let name: String
  let value: String
  let quote: UInt8
}

private struct SvgElement {
  let qname: String
  let localName: String
  let attributes: [SvgAttribute]
  /// Byte range of the start tag.
  let tagStart: Int
  let tagEnd: Int
  let selfClosing: Bool
  let parent: Int?
  var children: [Int] = []
  /// Start of the end tag (`tagEnd` when self-closing).
  var endTagStart: Int
  /// End of the whole element, end tag included.
  var end: Int

  func attribute(_ name: String) -> String? {
    attributes.first { $0.name == name }?.value
  }
}

/// A flat, document-ordered list of the elements of an XML document with the
/// byte ranges of their tags, so parts can be replaced without reserializing.
private struct SvgMarkup {
  let bytes: [UInt8]
  let elements: [SvgElement]

  init?(bytes: [UInt8]) {
    var elements: [SvgElement] = []
    var stack: [Int] = []
    let n = bytes.count
    var i = 0

    func startsWith(_ literal: String, at index: Int) -> Bool {
      let utf8 = Array(literal.utf8)
      guard index + utf8.count <= n else { return false }
      for k in 0..<utf8.count where bytes[index + k] != utf8[k] {
        return false
      }
      return true
    }
    func find(_ literal: String, from index: Int) -> Int? {
      var k = index
      while k < n {
        if startsWith(literal, at: k) { return k }
        k += 1
      }
      return nil
    }
    func text(_ start: Int, _ end: Int) -> String {
      String(decoding: bytes[start..<end], as: UTF8.self)
    }
    func isSpace(_ byte: UInt8) -> Bool {
      byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
    func isNameEnd(_ byte: UInt8) -> Bool {
      isSpace(byte) || byte == Ascii.gt || byte == Ascii.slash
    }

    while i < n {
      guard bytes[i] == Ascii.lt else {
        i += 1
        continue
      }
      if startsWith("<!--", at: i) {
        guard let close = find("-->", from: i + 4) else { return nil }
        i = close + 3
        continue
      }
      if startsWith("<![CDATA[", at: i) {
        guard let close = find("]]>", from: i + 9) else { return nil }
        i = close + 3
        continue
      }
      if startsWith("<?", at: i) {
        guard let close = find("?>", from: i + 2) else { return nil }
        i = close + 2
        continue
      }
      if startsWith("<!", at: i) {
        // DOCTYPE. An internal subset can declare entities that expand into
        // markup, which this scanner can't follow: leave such documents alone.
        var j = i + 2
        var quote: UInt8 = 0
        while j < n {
          let byte = bytes[j]
          if quote != 0 {
            if byte == quote { quote = 0 }
          } else if byte == Ascii.doubleQuote || byte == Ascii.singleQuote {
            quote = byte
          } else if byte == Ascii.openBracket {
            return nil
          } else if byte == Ascii.gt {
            break
          }
          j += 1
        }
        guard j < n else { return nil }
        i = j + 1
        continue
      }
      if i + 1 < n && bytes[i + 1] == Ascii.slash {
        var j = i + 2
        let nameStart = j
        while j < n && !isNameEnd(bytes[j]) { j += 1 }
        let name = text(nameStart, j)
        while j < n && isSpace(bytes[j]) { j += 1 }
        guard j < n, bytes[j] == Ascii.gt,
              let open = stack.popLast(), elements[open].qname == name else {
          return nil
        }
        elements[open].endTagStart = i
        elements[open].end = j + 1
        i = j + 1
        continue
      }

      // Start tag.
      var j = i + 1
      let nameStart = j
      while j < n && !isNameEnd(bytes[j]) { j += 1 }
      guard j > nameStart else { return nil }
      let qname = text(nameStart, j)
      var attributes: [SvgAttribute] = []
      var selfClosing = false
      while true {
        while j < n && isSpace(bytes[j]) { j += 1 }
        guard j < n else { return nil }
        if bytes[j] == Ascii.gt {
          j += 1
          break
        }
        if bytes[j] == Ascii.slash {
          guard j + 1 < n, bytes[j + 1] == Ascii.gt else { return nil }
          selfClosing = true
          j += 2
          break
        }
        let attributeStart = j
        while j < n && !isSpace(bytes[j]) && bytes[j] != Ascii.equals && bytes[j] != Ascii.gt && bytes[j] != Ascii.slash {
          j += 1
        }
        guard j > attributeStart else { return nil }
        let attributeName = text(attributeStart, j)
        while j < n && isSpace(bytes[j]) { j += 1 }
        guard j < n, bytes[j] == Ascii.equals else { return nil }
        j += 1
        while j < n && isSpace(bytes[j]) { j += 1 }
        guard j < n, bytes[j] == Ascii.doubleQuote || bytes[j] == Ascii.singleQuote else { return nil }
        let quote = bytes[j]
        let valueStart = j + 1
        j = valueStart
        while j < n && bytes[j] != quote { j += 1 }
        guard j < n else { return nil }
        attributes.append(SvgAttribute(name: attributeName, value: text(valueStart, j), quote: quote))
        j += 1
      }

      let parent = stack.last
      // A second top-level element isn't XML.
      guard parent != nil || elements.isEmpty else { return nil }
      let index = elements.count
      let localName = qname.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? qname
      elements.append(SvgElement(
        qname: qname,
        localName: localName,
        attributes: attributes,
        tagStart: i,
        tagEnd: j,
        selfClosing: selfClosing,
        parent: parent,
        endTagStart: j,
        end: j
      ))
      if let parent {
        elements[parent].children.append(index)
      }
      if !selfClosing {
        stack.append(index)
      }
      i = j
    }

    guard stack.isEmpty, let root = elements.first, !root.selfClosing else { return nil }
    self.bytes = bytes
    self.elements = elements
  }
}

// MARK: - Rewriter

private final class AlphaMaskRewriter {
  private enum IdAction {
    case keep
    case rename(String)
    case remove
  }

  private typealias Declarations = [(property: String, value: String)]

  private static let gradients: Set<String> = ["linearGradient", "radialGradient"]
  private static let paintServers: Set<String> = ["linearGradient", "radialGradient", "pattern"]
  /// Elements whose content isn't rendered where it appears. Inside an alpha
  /// mask they are left alone; whatever the mask content references gets a
  /// white clone instead.
  private static let unrendered: Set<String> = [
    "defs", "linearGradient", "radialGradient", "pattern", "symbol", "clipPath",
    "mask", "marker", "filter", "style", "script", "title", "desc", "metadata",
  ]
  private static let cloneSuffix = "__nitro-alpha"

  private let markup: SvgMarkup
  private var elements: [SvgElement] { markup.elements }
  private var idIndex: [String: Int] = [:]
  private var usedIds: Set<String> = []
  private var cloneIds: [String: String] = [:]
  private var pendingClones: [String] = []

  init(_ markup: SvgMarkup) {
    self.markup = markup
    for (index, element) in markup.elements.enumerated() {
      guard let id = element.attribute("id") else { continue }
      if idIndex[id] == nil {
        idIndex[id] = index
      }
      usedIds.insert(id)
    }
  }

  /// The rewritten document, or `nil` when there is nothing to change.
  func run() -> [UInt8]? {
    let masks = elements.indices.filter { index in
      elements[index].localName == "mask" && declared("mask-type", on: index)?.lowercased() == "alpha"
    }
    guard !masks.isEmpty else { return nil }

    var replacements: [Int: String] = [:]
    for mask in masks {
      let inherited = inheritedPaint(of: mask)
      for child in elements[mask].children {
        rewriteInPlace(child, inherited: inherited, into: &replacements)
      }
    }

    // Cloning can discover more references, so drain a worklist.
    var clones: [UInt8] = []
    var next = 0
    while next < pendingClones.count {
      emitClone(of: pendingClones[next], into: &clones)
      next += 1
    }
    guard !replacements.isEmpty || !clones.isEmpty else { return nil }

    let bytes = markup.bytes
    var output: [UInt8] = []
    output.reserveCapacity(bytes.count + clones.count + 32)
    var cursor = 0
    for index in replacements.keys.sorted() {
      let element = elements[index]
      output.append(contentsOf: bytes[cursor..<element.tagStart])
      output.append(contentsOf: Array(replacements[index]!.utf8))
      cursor = element.tagEnd
    }
    let root = elements[0]
    output.append(contentsOf: bytes[cursor..<root.endTagStart])
    if !clones.isEmpty {
      let prefix = root.qname.dropLast(root.localName.count)
      output.append(contentsOf: Array("<\(prefix)defs>".utf8))
      output.append(contentsOf: clones)
      output.append(contentsOf: Array("</\(prefix)defs>".utf8))
    }
    output.append(contentsOf: bytes[root.endTagStart...])
    return output
  }

  // MARK: Traversal

  private func rewriteInPlace(_ index: Int, inherited: Declarations, into replacements: inout [Int: String]) {
    let element = elements[index]
    guard !Self.unrendered.contains(element.localName) else { return }
    let tag = rewrittenTag(index, id: .keep, inherited: inherited, forceOpen: false)
    if tag.changed {
      replacements[index] = tag.text
    }
    for child in element.children {
      rewriteInPlace(child, inherited: [], into: &replacements)
    }
  }

  private func emitClone(of id: String, into output: inout [UInt8]) {
    guard let index = idIndex[id], let cloneId = cloneIds[id] else { return }
    let element = elements[index]
    var stops: [UInt8] = []
    if Self.gradients.contains(element.localName),
       !element.children.contains(where: { elements[$0].localName == "stop" }) {
      // The stops come through `href`; the clone needs white copies of its own.
      for stop in inheritedStops(of: index) {
        emitSubtree(stop, rootId: .remove, childInherited: [], extra: [], into: &stops)
      }
    }
    let childInherited = element.localName == "pattern" ? inheritedPaint(of: index) : []
    emitSubtree(index, rootId: .rename(cloneId), childInherited: childInherited, extra: stops, into: &output)
  }

  /// Copies the element at `root` with its content, rewriting every start tag
  /// white and dropping the ids of descendants so they stay unique.
  private func emitSubtree(
    _ root: Int,
    rootId: IdAction,
    childInherited: Declarations,
    extra: [UInt8],
    into output: inout [UInt8]
  ) {
    let bytes = markup.bytes
    let rootElement = elements[root]
    var last = root
    while last + 1 < elements.count && elements[last + 1].tagStart < rootElement.end {
      last += 1
    }
    var cursor = rootElement.tagStart
    for index in root...last {
      let element = elements[index]
      output.append(contentsOf: bytes[cursor..<element.tagStart])
      let isRoot = index == root
      let tag = rewrittenTag(
        index,
        id: isRoot ? rootId : .remove,
        inherited: element.parent == root ? childInherited : [],
        forceOpen: isRoot && !extra.isEmpty
      )
      output.append(contentsOf: Array(tag.text.utf8))
      if isRoot {
        output.append(contentsOf: extra)
      }
      cursor = element.tagEnd
    }
    output.append(contentsOf: bytes[cursor..<rootElement.end])
    if !extra.isEmpty && rootElement.selfClosing {
      output.append(contentsOf: Array("</\(rootElement.qname)>".utf8))
    }
  }

  // MARK: Tags

  private func rewrittenTag(
    _ index: Int,
    id idAction: IdAction,
    inherited: Declarations,
    forceOpen: Bool
  ) -> (text: String, changed: Bool) {
    let element = elements[index]
    var inherited = inherited
    if element.localName == "stop" && !inherited.contains(where: { $0.property == "stop-color" }) {
      // stop-color defaults to black.
      inherited.append((property: "stop-color", value: "white"))
    }

    var changed = forceOpen
    var declaredProperties: Set<String> = []
    var attributes: [(name: String, value: String, quote: UInt8)] = []
    for attribute in element.attributes {
      var value = attribute.value
      switch attribute.name {
      case "id":
        switch idAction {
        case .keep:
          break
        case .rename(let newId):
          if newId != value {
            value = newId
            changed = true
          }
        case .remove:
          changed = true
          continue
        }
      case "fill", "stroke", "stop-color":
        declaredProperties.insert(attribute.name)
        if let whitened = whiten(attribute.name, value, inherited: inherited) {
          value = whitened
          changed = true
        }
      case "style":
        let style = rewriteStyle(value, inherited: inherited)
        declaredProperties.formUnion(style.declared)
        if let rewritten = style.value {
          value = rewritten
          changed = true
        }
      case "href", "xlink:href":
        if element.localName == "use" {
          let reference = trim(value)
          if reference.hasPrefix("#"), idIndex[String(reference.dropFirst())] != nil {
            value = "#" + cloneId(for: String(reference.dropFirst()))
            changed = true
          }
        }
      default:
        break
      }
      attributes.append((name: attribute.name, value: value, quote: attribute.quote))
    }
    for declaration in inherited where !declaredProperties.contains(declaration.property) {
      attributes.append((name: declaration.property, value: declaration.value, quote: Ascii.doubleQuote))
      changed = true
    }

    var text = "<" + element.qname
    for attribute in attributes {
      text += " " + attribute.name + "=" + quoted(attribute.value, preferring: attribute.quote)
    }
    text += element.selfClosing && !forceOpen ? "/>" : ">"
    return (text, changed)
  }

  private func rewriteStyle(_ style: String, inherited: Declarations) -> (value: String?, declared: Set<String>) {
    var declaredProperties: Set<String> = []
    var changed = false
    var declarations: [String] = []
    for declaration in style.split(separator: ";", omittingEmptySubsequences: false) {
      guard let colon = declaration.firstIndex(of: ":") else {
        declarations.append(String(declaration))
        continue
      }
      let property = trim(declaration[..<colon]).lowercased()
      guard property == "fill" || property == "stroke" || property == "stop-color" else {
        declarations.append(String(declaration))
        continue
      }
      declaredProperties.insert(property)
      var value = String(declaration[declaration.index(after: colon)...])
      if let bang = value.firstIndex(of: "!") {
        value = String(value[..<bang])
      }
      guard let whitened = whiten(property, value, inherited: inherited) else {
        declarations.append(String(declaration))
        continue
      }
      changed = true
      // `!important` is dropped: CoreSVG rejects declarations that carry it.
      declarations.append(String(declaration[..<colon]) + ":" + whitened)
    }
    return (changed ? declarations.joined(separator: ";") : nil, declaredProperties)
  }

  // MARK: Colors

  private func whiten(_ property: String, _ value: String, inherited: Declarations) -> String? {
    if trim(value).lowercased() == "inherit",
       let replacement = inherited.first(where: { $0.property == property }) {
      return replacement.value
    }
    return property == "stop-color" ? whitenColor(value) : whitenPaint(value)
  }

  /// A paint (color, `url(#…)` with optional fallback, `none`) whose color
  /// channels are white, or `nil` when it needs no change.
  private func whitenPaint(_ value: String) -> String? {
    let paint = trim(value)
    guard paint.lowercased().hasPrefix("url("), let close = paint.firstIndex(of: ")") else {
      return whitenColor(paint)
    }
    var reference = trim(paint[paint.index(paint.startIndex, offsetBy: 4)..<close])
    if reference.count >= 2, let first = reference.first, first == "\"" || first == "'", reference.last == first {
      reference = String(reference.dropFirst().dropLast())
    }
    var result = String(paint[...close])
    if reference.hasPrefix("#") {
      let id = String(reference.dropFirst())
      if let target = idIndex[id], Self.paintServers.contains(elements[target].localName) {
        result = "url(#\(cloneId(for: id)))"
      }
    }
    let fallback = trim(paint[paint.index(after: close)...])
    if !fallback.isEmpty {
      result += " " + (whitenColor(fallback) ?? fallback)
    }
    return result == paint ? nil : result
  }

  /// `value` with its color channels set to white and its alpha (if any)
  /// kept in the same syntax, or `nil` when it needs no change.
  private func whitenColor(_ value: String) -> String? {
    let color = trim(value).lowercased()
    switch color {
    case "", "none", "inherit", "transparent", "white":
      return nil
    default:
      break
    }
    if color.hasPrefix("#") {
      let hex = color.dropFirst()
      guard hex.allSatisfy(isAsciiHexDigit) else { return nil }
      let result: String
      switch hex.count {
      case 3: result = "#fff"
      case 4: result = "#fff" + hex.suffix(1)
      case 6: result = "#ffffff"
      case 8: result = "#ffffff" + hex.suffix(2)
      default: return nil
      }
      return result == color ? nil : result
    }
    if let open = color.firstIndex(of: "("), color.hasSuffix(")") {
      let function = trim(color[..<open])
      guard ["rgb", "rgba", "hsl", "hsla"].contains(function) else { return "white" }
      let arguments = color[color.index(after: open)..<color.index(before: color.endIndex)]
      let white = function.hasPrefix("rgb") ? ["255", "255", "255"] : ["0", "0%", "100%"]
      if let slash = arguments.firstIndex(of: "/") {
        let alpha = trim(arguments[arguments.index(after: slash)...])
        return "\(function)(\(white.joined(separator: " ")) / \(alpha))"
      }
      let parts = arguments.split(separator: ",", omittingEmptySubsequences: false)
      if parts.count == 4 {
        return "\(function)(\(white.joined(separator: ",")),\(trim(parts[3])))"
      }
      return "white"
    }
    // Named colors and currentColor.
    return "white"
  }

  // MARK: Lookups

  private func cloneId(for id: String) -> String {
    if let existing = cloneIds[id] {
      return existing
    }
    var candidate = id + Self.cloneSuffix
    var counter = 2
    while usedIds.contains(candidate) {
      candidate = id + Self.cloneSuffix + "-\(counter)"
      counter += 1
    }
    usedIds.insert(candidate)
    cloneIds[id] = candidate
    pendingClones.append(id)
    return candidate
  }

  /// The value of `property` set on the element itself (inline style first,
  /// then the presentation attribute), trimmed and without `!important`.
  private func declared(_ property: String, on index: Int) -> String? {
    let element = elements[index]
    if let style = element.attribute("style") {
      var found: String?
      for declaration in style.split(separator: ";") {
        guard let colon = declaration.firstIndex(of: ":"),
              trim(declaration[..<colon]).lowercased() == property else { continue }
        var value = declaration[declaration.index(after: colon)...]
        if let bang = value.firstIndex(of: "!") {
          value = value[..<bang]
        }
        found = trim(value)
      }
      if let found {
        return found
      }
    }
    return element.attribute(property).map { trim($0) }
  }

  /// The white fill/stroke that the children of a mask or pattern inherit.
  /// Their content inherits from the container's ancestors, so walk up.
  private func inheritedPaint(of container: Int) -> Declarations {
    var result: Declarations = []
    for property in ["fill", "stroke"] {
      var value: String?
      var current: Int? = container
      while let index = current {
        if let declaredValue = declared(property, on: index), declaredValue.lowercased() != "inherit" {
          value = declaredValue
          break
        }
        current = elements[index].parent
      }
      let resolved = value ?? (property == "fill" ? "black" : "none")
      let whitened = whitenPaint(resolved) ?? resolved
      if property == "stroke" && whitened.lowercased() == "none" {
        continue
      }
      result.append((property: property, value: whitened))
    }
    return result
  }

  /// The stops a gradient without its own inherits through `href`.
  private func inheritedStops(of gradient: Int) -> [Int] {
    var visited: Set<Int> = [gradient]
    var current = gradient
    while let reference = elements[current].attribute("href") ?? elements[current].attribute("xlink:href") {
      let trimmed = trim(reference)
      guard trimmed.hasPrefix("#"),
            let target = idIndex[String(trimmed.dropFirst())],
            Self.gradients.contains(elements[target].localName),
            visited.insert(target).inserted else {
        return []
      }
      let stops = elements[target].children.filter { elements[$0].localName == "stop" }
      if !stops.isEmpty {
        return stops
      }
      current = target
    }
    return []
  }
}

// MARK: - Helpers

private enum Ascii {
  static let lt = UInt8(ascii: "<")
  static let gt = UInt8(ascii: ">")
  static let slash = UInt8(ascii: "/")
  static let equals = UInt8(ascii: "=")
  static let doubleQuote = UInt8(ascii: "\"")
  static let singleQuote = UInt8(ascii: "'")
  static let openBracket = UInt8(ascii: "[")
}

/// Trims XML whitespace (not Unicode whitespace, to match the Kotlin port).
private func trim<S: StringProtocol>(_ value: S) -> String {
  let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
  var start = value.startIndex
  var end = value.endIndex
  while start < end && isSpace(value[start]) {
    start = value.index(after: start)
  }
  while end > start && isSpace(value[value.index(before: end)]) {
    end = value.index(before: end)
  }
  return String(value[start..<end])
}

private func isAsciiHexDigit(_ character: Character) -> Bool {
  guard let ascii = character.asciiValue else { return false }
  return (ascii >= 0x30 && ascii <= 0x39) || (ascii >= 0x61 && ascii <= 0x66) || (ascii >= 0x41 && ascii <= 0x46)
}

private func quoted(_ value: String, preferring quote: UInt8) -> String {
  let preferred = quote == Ascii.singleQuote ? "'" : "\""
  let other = preferred == "'" ? "\"" : "'"
  if !value.contains(preferred) {
    return preferred + value + preferred
  }
  if !value.contains(other) {
    return other + value + other
  }
  return "\"" + value.replacingOccurrences(of: "\"", with: "&quot;") + "\""
}
