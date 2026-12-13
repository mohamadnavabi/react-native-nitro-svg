package com.margelo.nitro.nitrosvg

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.TreeMap

/**
 * Rewrites alpha masks (`<mask style="mask-type:alpha">`) into equivalent
 * luminance masks before a document is handed to AndroidSVG.
 *
 * AndroidSVG ignores `mask-type` and always masks by luminance × alpha. Design
 * tools (Figma in particular) export alpha masks whose content is black at
 * partial opacity: its luminance is zero, so whatever the mask applies to
 * disappears. Painting the mask content white while keeping every opacity
 * makes luminance × alpha equal to alpha, which renders the same whether or
 * not the renderer understands `mask-type`.
 *
 * What is rewritten inside each alpha mask:
 * - `fill`, `stroke` and `stop-color`, as attributes or inline `style`
 *   declarations, keeping any alpha a color carries (`#0008`, `rgba()`, …);
 * - direct children get the fill/stroke they would inherit, made explicit,
 *   because fill defaults to black (and AndroidSVG doesn't apply the
 *   `<mask>` element's own presentation attributes to its content);
 * - gradients and patterns referenced with `url(#…)`, and elements referenced
 *   by `<use>`, are cloned (white) into a `<defs>` at the end of the document,
 *   so other users of the originals are unaffected.
 *
 * The rewrite is textual and conservative: documents without `mask-type` are
 * returned untouched, and anything the scanner doesn't understand (DTD
 * internal subsets, malformed markup, non-UTF-8 bytes) leaves the document as
 * it was. Rules in `<style>` sheets are not rewritten.
 *
 * Keep in sync with `NitroSvgAlphaMasks.swift`: both platforms must produce
 * the same output for the same input.
 */
internal object NitroSvgAlphaMasks {
  private val marker = "mask-type".toByteArray(Charsets.US_ASCII)

  fun rewrite(bytes: ByteArray): ByteArray {
    if (indexOf(bytes, marker) < 0) return bytes
    val text = try {
      Charsets.UTF_8.newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(bytes))
        .toString()
    } catch (e: CharacterCodingException) {
      return bytes
    }
    return try {
      val markup = SvgMarkup.parse(text) ?: return bytes
      val output = AlphaMaskRewriter(markup).run() ?: return bytes
      output.toByteArray(Charsets.UTF_8)
    } catch (e: RuntimeException) {
      // A bug here must never cost the image: render the original instead.
      bytes
    }
  }

  private fun indexOf(haystack: ByteArray, needle: ByteArray): Int {
    outer@ for (i in 0..haystack.size - needle.size) {
      for (k in needle.indices) {
        if (haystack[i + k] != needle[k]) continue@outer
      }
      return i
    }
    return -1
  }
}

// region Markup scanner

private class SvgAttribute(val name: String, val value: String, val quote: Char)

private class SvgElement(
  val qname: String,
  val localName: String,
  val attributes: List<SvgAttribute>,
  /** Character range of the start tag. */
  val tagStart: Int,
  val tagEnd: Int,
  val selfClosing: Boolean,
  val parent: Int?,
) {
  val children = ArrayList<Int>()

  /** Start of the end tag (`tagEnd` when self-closing). */
  var endTagStart = tagEnd

  /** End of the whole element, end tag included. */
  var end = tagEnd

  fun attribute(name: String): String? = attributes.firstOrNull { it.name == name }?.value
}

/**
 * A flat, document-ordered list of the elements of an XML document with the
 * ranges of their tags, so parts can be replaced without reserializing.
 */
private class SvgMarkup(val text: String, val elements: List<SvgElement>) {
  companion object {
    private fun isSpace(c: Char) = c == ' ' || c == '\t' || c == '\n' || c == '\r'

    private fun isNameEnd(c: Char) = isSpace(c) || c == '>' || c == '/'

    fun parse(text: String): SvgMarkup? {
      val elements = ArrayList<SvgElement>()
      val stack = ArrayList<Int>()
      val n = text.length
      var i = 0

      while (i < n) {
        if (text[i] != '<') {
          i++
          continue
        }
        if (text.startsWith("<!--", i)) {
          val close = text.indexOf("-->", i + 4)
          if (close < 0) return null
          i = close + 3
          continue
        }
        if (text.startsWith("<![CDATA[", i)) {
          val close = text.indexOf("]]>", i + 9)
          if (close < 0) return null
          i = close + 3
          continue
        }
        if (text.startsWith("<?", i)) {
          val close = text.indexOf("?>", i + 2)
          if (close < 0) return null
          i = close + 2
          continue
        }
        if (text.startsWith("<!", i)) {
          // DOCTYPE. An internal subset can declare entities that expand into
          // markup, which this scanner can't follow: leave such documents alone.
          var j = i + 2
          var quote = '\u0000'
          while (j < n) {
            val c = text[j]
            if (quote != '\u0000') {
              if (c == quote) quote = '\u0000'
            } else if (c == '"' || c == '\'') {
              quote = c
            } else if (c == '[') {
              return null
            } else if (c == '>') {
              break
            }
            j++
          }
          if (j >= n) return null
          i = j + 1
          continue
        }
        if (i + 1 < n && text[i + 1] == '/') {
          var j = i + 2
          val nameStart = j
          while (j < n && !isNameEnd(text[j])) j++
          val name = text.substring(nameStart, j)
          while (j < n && isSpace(text[j])) j++
          if (j >= n || text[j] != '>' || stack.isEmpty()) return null
          val open = stack.removeAt(stack.size - 1)
          if (elements[open].qname != name) return null
          elements[open].endTagStart = i
          elements[open].end = j + 1
          i = j + 1
          continue
        }

        // Start tag.
        var j = i + 1
        val nameStart = j
        while (j < n && !isNameEnd(text[j])) j++
        if (j == nameStart) return null
        val qname = text.substring(nameStart, j)
        val attributes = ArrayList<SvgAttribute>()
        var selfClosing = false
        while (true) {
          while (j < n && isSpace(text[j])) j++
          if (j >= n) return null
          if (text[j] == '>') {
            j++
            break
          }
          if (text[j] == '/') {
            if (j + 1 >= n || text[j + 1] != '>') return null
            selfClosing = true
            j += 2
            break
          }
          val attributeStart = j
          while (j < n && !isSpace(text[j]) && text[j] != '=' && text[j] != '>' && text[j] != '/') j++
          if (j == attributeStart) return null
          val attributeName = text.substring(attributeStart, j)
          while (j < n && isSpace(text[j])) j++
          if (j >= n || text[j] != '=') return null
          j++
          while (j < n && isSpace(text[j])) j++
          if (j >= n || (text[j] != '"' && text[j] != '\'')) return null
          val quote = text[j]
          val valueStart = j + 1
          j = valueStart
          while (j < n && text[j] != quote) j++
          if (j >= n) return null
          attributes.add(SvgAttribute(attributeName, text.substring(valueStart, j), quote))
          j++
        }

        val parent = stack.lastOrNull()
        // A second top-level element isn't XML.
        if (parent == null && elements.isNotEmpty()) return null
        val index = elements.size
        elements.add(
          SvgElement(
            qname = qname,
            localName = qname.substringAfterLast(':'),
            attributes = attributes,
            tagStart = i,
            tagEnd = j,
            selfClosing = selfClosing,
            parent = parent,
          )
        )
        if (parent != null) elements[parent].children.add(index)
        if (!selfClosing) stack.add(index)
        i = j
      }

      if (stack.isNotEmpty() || elements.isEmpty() || elements[0].selfClosing) return null
      return SvgMarkup(text, elements)
    }
  }
}

// endregion

// region Rewriter

private class AlphaMaskRewriter(private val markup: SvgMarkup) {
  private sealed class IdAction {
    object Keep : IdAction()
    class Rename(val id: String) : IdAction()
    object Remove : IdAction()
  }

  private class Tag(val text: String, val changed: Boolean)

  private class Style(val value: String?, val declared: Set<String>)

  private companion object {
    val gradients = setOf("linearGradient", "radialGradient")
    val paintServers = setOf("linearGradient", "radialGradient", "pattern")

    /**
     * Elements whose content isn't rendered where it appears. Inside an alpha
     * mask they are left alone; whatever the mask content references gets a
     * white clone instead.
     */
    val unrendered = setOf(
      "defs", "linearGradient", "radialGradient", "pattern", "symbol", "clipPath",
      "mask", "marker", "filter", "style", "script", "title", "desc", "metadata",
    )
    const val CLONE_SUFFIX = "__nitro-alpha"
  }

  private val elements = markup.elements
  private val idIndex = HashMap<String, Int>()
  private val usedIds = HashSet<String>()
  private val cloneIds = HashMap<String, String>()
  private val pendingClones = ArrayList<String>()

  init {
    elements.forEachIndexed { index, element ->
      val id = element.attribute("id") ?: return@forEachIndexed
      idIndex.putIfAbsent(id, index)
      usedIds.add(id)
    }
  }

  /** The rewritten document, or `null` when there is nothing to change. */
  fun run(): String? {
    val masks = elements.indices.filter { index ->
      elements[index].localName == "mask" && declared("mask-type", index)?.lowercase() == "alpha"
    }
    if (masks.isEmpty()) return null

    val replacements = TreeMap<Int, String>()
    for (mask in masks) {
      val inherited = inheritedPaint(mask)
      for (child in elements[mask].children) {
        rewriteInPlace(child, inherited, replacements)
      }
    }

    // Cloning can discover more references, so drain a worklist.
    val clones = StringBuilder()
    var next = 0
    while (next < pendingClones.size) {
      emitClone(pendingClones[next], clones)
      next++
    }
    if (replacements.isEmpty() && clones.isEmpty()) return null

    val text = markup.text
    val output = StringBuilder(text.length + clones.length + 32)
    var cursor = 0
    for ((index, tag) in replacements) {
      val element = elements[index]
      output.append(text, cursor, element.tagStart).append(tag)
      cursor = element.tagEnd
    }
    val root = elements[0]
    output.append(text, cursor, root.endTagStart)
    if (clones.isNotEmpty()) {
      val prefix = root.qname.substring(0, root.qname.length - root.localName.length)
      output.append('<').append(prefix).append("defs>")
      output.append(clones)
      output.append("</").append(prefix).append("defs>")
    }
    output.append(text, root.endTagStart, text.length)
    return output.toString()
  }

  // region Traversal

  private fun rewriteInPlace(index: Int, inherited: List<Pair<String, String>>, replacements: MutableMap<Int, String>) {
    val element = elements[index]
    if (element.localName in unrendered) return
    val tag = rewrittenTag(index, IdAction.Keep, inherited, forceOpen = false)
    if (tag.changed) replacements[index] = tag.text
    for (child in element.children) {
      rewriteInPlace(child, emptyList(), replacements)
    }
  }

  private fun emitClone(id: String, output: StringBuilder) {
    val index = idIndex[id] ?: return
    val cloneId = cloneIds[id] ?: return
    val element = elements[index]
    val stops = StringBuilder()
    if (element.localName in gradients && element.children.none { elements[it].localName == "stop" }) {
      // The stops come through `href`; the clone needs white copies of its own.
      for (stop in inheritedStops(index)) {
        emitSubtree(stop, IdAction.Remove, emptyList(), "", stops)
      }
    }
    val childInherited = if (element.localName == "pattern") inheritedPaint(index) else emptyList()
    emitSubtree(index, IdAction.Rename(cloneId), childInherited, stops.toString(), output)
  }

  /**
   * Copies the element at [root] with its content, rewriting every start tag
   * white and dropping the ids of descendants so they stay unique.
   */
  private fun emitSubtree(
    root: Int,
    rootId: IdAction,
    childInherited: List<Pair<String, String>>,
    extra: String,
    output: StringBuilder,
  ) {
    val text = markup.text
    val rootElement = elements[root]
    var last = root
    while (last + 1 < elements.size && elements[last + 1].tagStart < rootElement.end) last++
    var cursor = rootElement.tagStart
    for (index in root..last) {
      val element = elements[index]
      output.append(text, cursor, element.tagStart)
      val isRoot = index == root
      val tag = rewrittenTag(
        index,
        if (isRoot) rootId else IdAction.Remove,
        if (element.parent == root) childInherited else emptyList(),
        forceOpen = isRoot && extra.isNotEmpty(),
      )
      output.append(tag.text)
      if (isRoot) output.append(extra)
      cursor = element.tagEnd
    }
    output.append(text, cursor, rootElement.end)
    if (extra.isNotEmpty() && rootElement.selfClosing) {
      output.append("</").append(rootElement.qname).append('>')
    }
  }

  // endregion

  // region Tags

  private fun rewrittenTag(
    index: Int,
    idAction: IdAction,
    inheritedDeclarations: List<Pair<String, String>>,
    forceOpen: Boolean,
  ): Tag {
    val element = elements[index]
    var inherited = inheritedDeclarations
    if (element.localName == "stop" && inherited.none { it.first == "stop-color" }) {
      // stop-color defaults to black.
      inherited = inherited + ("stop-color" to "white")
    }

    var changed = forceOpen
    val declaredProperties = HashSet<String>()
    val attributes = ArrayList<SvgAttribute>()
    for (attribute in element.attributes) {
      var value = attribute.value
      when (attribute.name) {
        "id" -> when (idAction) {
          IdAction.Keep -> Unit
          is IdAction.Rename -> if (idAction.id != value) {
            value = idAction.id
            changed = true
          }
          IdAction.Remove -> {
            changed = true
            continue
          }
        }
        "fill", "stroke", "stop-color" -> {
          declaredProperties.add(attribute.name)
          whiten(attribute.name, value, inherited)?.let {
            value = it
            changed = true
          }
        }
        "style" -> {
          val style = rewriteStyle(value, inherited)
          declaredProperties.addAll(style.declared)
          style.value?.let {
            value = it
            changed = true
          }
        }
        "href", "xlink:href" -> if (element.localName == "use") {
          val reference = trim(value)
          if (reference.startsWith("#") && idIndex.containsKey(reference.substring(1))) {
            value = "#" + cloneId(reference.substring(1))
            changed = true
          }
        }
      }
      attributes.add(SvgAttribute(attribute.name, value, attribute.quote))
    }
    for ((property, value) in inherited) {
      if (property !in declaredProperties) {
        attributes.add(SvgAttribute(property, value, '"'))
        changed = true
      }
    }

    val text = StringBuilder("<").append(element.qname)
    for (attribute in attributes) {
      text.append(' ').append(attribute.name).append('=').append(quoted(attribute.value, attribute.quote))
    }
    text.append(if (element.selfClosing && !forceOpen) "/>" else ">")
    return Tag(text.toString(), changed)
  }

  private fun rewriteStyle(style: String, inherited: List<Pair<String, String>>): Style {
    val declaredProperties = HashSet<String>()
    var changed = false
    val declarations = ArrayList<String>()
    for (declaration in style.split(';')) {
      val colon = declaration.indexOf(':')
      if (colon < 0) {
        declarations.add(declaration)
        continue
      }
      val property = trim(declaration.substring(0, colon)).lowercase()
      if (property != "fill" && property != "stroke" && property != "stop-color") {
        declarations.add(declaration)
        continue
      }
      declaredProperties.add(property)
      var value = declaration.substring(colon + 1)
      val bang = value.indexOf('!')
      if (bang >= 0) value = value.substring(0, bang)
      val whitened = whiten(property, value, inherited)
      if (whitened == null) {
        declarations.add(declaration)
        continue
      }
      changed = true
      // `!important` is dropped: CoreSVG rejects declarations that carry it.
      declarations.add(declaration.substring(0, colon) + ":" + whitened)
    }
    return Style(if (changed) declarations.joinToString(";") else null, declaredProperties)
  }

  // endregion

  // region Colors

  private fun whiten(property: String, value: String, inherited: List<Pair<String, String>>): String? {
    if (trim(value).lowercase() == "inherit") {
      inherited.firstOrNull { it.first == property }?.let { return it.second }
    }
    return if (property == "stop-color") whitenColor(value) else whitenPaint(value)
  }

  /**
   * A paint (color, `url(#…)` with optional fallback, `none`) whose color
   * channels are white, or `null` when it needs no change.
   */
  private fun whitenPaint(value: String): String? {
    val paint = trim(value)
    val close = paint.indexOf(')')
    if (!paint.lowercase().startsWith("url(") || close < 0) return whitenColor(paint)
    var reference = trim(paint.substring(4, close))
    if (reference.length >= 2 && (reference[0] == '"' || reference[0] == '\'') && reference.last() == reference[0]) {
      reference = reference.substring(1, reference.length - 1)
    }
    var result = paint.substring(0, close + 1)
    if (reference.startsWith("#")) {
      val id = reference.substring(1)
      val target = idIndex[id]
      if (target != null && elements[target].localName in paintServers) {
        result = "url(#${cloneId(id)})"
      }
    }
    val fallback = trim(paint.substring(close + 1))
    if (fallback.isNotEmpty()) {
      result += " " + (whitenColor(fallback) ?: fallback)
    }
    return if (result == paint) null else result
  }

  /**
   * [value] with its color channels set to white and its alpha (if any) kept
   * in the same syntax, or `null` when it needs no change.
   */
  private fun whitenColor(value: String): String? {
    val color = trim(value).lowercase()
    when (color) {
      "", "none", "inherit", "transparent", "white" -> return null
    }
    if (color.startsWith("#")) {
      val hex = color.substring(1)
      if (!hex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) return null
      val result = when (hex.length) {
        3 -> "#fff"
        4 -> "#fff" + hex.substring(3)
        6 -> "#ffffff"
        8 -> "#ffffff" + hex.substring(6)
        else -> return null
      }
      return if (result == color) null else result
    }
    val open = color.indexOf('(')
    if (open >= 0 && color.endsWith(")")) {
      val function = trim(color.substring(0, open))
      if (function !in listOf("rgb", "rgba", "hsl", "hsla")) return "white"
      val arguments = color.substring(open + 1, color.length - 1)
      val white = if (function.startsWith("rgb")) listOf("255", "255", "255") else listOf("0", "0%", "100%")
      val slash = arguments.indexOf('/')
      if (slash >= 0) {
        val alpha = trim(arguments.substring(slash + 1))
        return "$function(${white.joinToString(" ")} / $alpha)"
      }
      val parts = arguments.split(',')
      if (parts.size == 4) {
        return "$function(${white.joinToString(",")},${trim(parts[3])})"
      }
      return "white"
    }
    // Named colors and currentColor.
    return "white"
  }

  // endregion

  // region Lookups

  private fun cloneId(id: String): String {
    cloneIds[id]?.let { return it }
    var candidate = id + CLONE_SUFFIX
    var counter = 2
    while (candidate in usedIds) {
      candidate = id + CLONE_SUFFIX + "-" + counter
      counter++
    }
    usedIds.add(candidate)
    cloneIds[id] = candidate
    pendingClones.add(id)
    return candidate
  }

  /**
   * The value of [property] set on the element itself (inline style first,
   * then the presentation attribute), trimmed and without `!important`.
   */
  private fun declared(property: String, index: Int): String? {
    val element = elements[index]
    val style = element.attribute("style")
    if (style != null) {
      var found: String? = null
      for (declaration in style.split(';')) {
        val colon = declaration.indexOf(':')
        if (colon < 0 || trim(declaration.substring(0, colon)).lowercase() != property) continue
        var value = declaration.substring(colon + 1)
        val bang = value.indexOf('!')
        if (bang >= 0) value = value.substring(0, bang)
        found = trim(value)
      }
      if (found != null) return found
    }
    return element.attribute(property)?.let { trim(it) }
  }

  /**
   * The white fill/stroke that the children of a mask or pattern inherit.
   * Their content inherits from the container's ancestors, so walk up.
   */
  private fun inheritedPaint(container: Int): List<Pair<String, String>> {
    val result = ArrayList<Pair<String, String>>()
    for (property in listOf("fill", "stroke")) {
      var value: String? = null
      var current: Int? = container
      while (current != null) {
        val declaredValue = declared(property, current)
        if (declaredValue != null && declaredValue.lowercase() != "inherit") {
          value = declaredValue
          break
        }
        current = elements[current].parent
      }
      val resolved = value ?: if (property == "fill") "black" else "none"
      val whitened = whitenPaint(resolved) ?: resolved
      if (property == "stroke" && whitened.lowercase() == "none") continue
      result.add(property to whitened)
    }
    return result
  }

  /** The stops a gradient without its own inherits through `href`. */
  private fun inheritedStops(gradient: Int): List<Int> {
    val visited = hashSetOf(gradient)
    var current = gradient
    while (true) {
      val reference = elements[current].attribute("href")
        ?: elements[current].attribute("xlink:href")
        ?: return emptyList()
      val trimmed = trim(reference)
      if (!trimmed.startsWith("#")) return emptyList()
      val target = idIndex[trimmed.substring(1)] ?: return emptyList()
      if (elements[target].localName !in gradients || !visited.add(target)) return emptyList()
      val stops = elements[target].children.filter { elements[it].localName == "stop" }
      if (stops.isNotEmpty()) return stops
      current = target
    }
  }

  // endregion
}

// endregion

// region Helpers

/** Trims XML whitespace (not Unicode whitespace, to match the Swift port). */
private fun trim(value: String): String = value.trim { it == ' ' || it == '\t' || it == '\n' || it == '\r' }

private fun quoted(value: String, preferred: Char): String {
  val quote = if (preferred == '\'') '\'' else '"'
  val other = if (quote == '\'') '"' else '\''
  if (quote !in value) return "$quote$value$quote"
  if (other !in value) return "$other$value$other"
  return "\"" + value.replace("\"", "&quot;") + "\""
}

// endregion
