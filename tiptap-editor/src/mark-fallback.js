// Bold, italic and strikethrough written as HTML where Markdown's own marks
// would not read back as written.
//
// CommonMark opens and closes `**`, `*` and `~~` only where the characters
// beside them allow it: a run that ends on punctuation just before a letter
// (`*~~word~~*s`, `<u>note</u>~~<u>(old)</u>copy~~`) has no place its
// delimiter can close, and tiptap-markdown's writer moves the delimiter
// until it can, through the words or into a tag, losing a letter or a
// style. No order of the marks avoids it. So each block that carries one of
// those marks is written alone, read back through the editor's own
// markdown-it, and compared with the document character by character; where
// the reading differs, the marks of the runs around the difference are
// written as `<strong>`, `<em>` and `<s>`, which read back wherever they
// stand. A block that reads back is written as before, byte for byte, and a
// block with none of those marks is never checked.
//
// The writer is given a copy of the document with those runs' marks swapped
// for marks of this file's own, which write the tags. They are never in the
// editor's document: nothing parses into them, and the tags read back as
// the ordinary marks. The review trace writes the same copy
// (review-trace.js), so its positions are the document's.
//
// Each block's answer, and the copy of it with the tags' marks, is kept by
// the block's node, which the editor keeps while the block is unchanged; so
// is each container's copy. Typing checks and copies only the block typed
// in and the containers around it.
//
// A table the writer writes as HTML (a cell of two paragraphs, say) is left
// as it is: its marks are written as tags already.

import { Mark } from '@tiptap/core'
import { Transform } from '@tiptap/pm/transform'
import { Fragment } from '@tiptap/pm/model'

// The marks checked, and the tag each is written as where it must be.
const TAGS = { bold: 'strong', italic: 'em', strike: 's' }
// The mark of this file's own that writes each tag.
const FALLBACK = { bold: 'boldTag', italic: 'italicTag', strike: 'strikeTag' }
// What a character's reading is compared on: these marks, as bits.
const BITS = { bold: 1, italic: 2, strike: 4, underline: 8, code: 16 }
const CHECKED = BITS.bold | BITS.italic | BITS.strike
// A tag the editor's marks read, by name, as the mark's bit.
const TAG_BITS = { strong: 1, b: 1, em: 2, i: 2, s: 4, del: 4, strike: 4, u: 8, code: 16 }
// What stands in for an inline node other than text or a break (a
// footnote's marker, a picture): punctuation, as each of those is written
// beginning and ending with punctuation, so the delimiters beside it are
// judged as they are beside the real thing.
const STAND_IN = '\u2020'

const fallbackMark = (name, tag) => Mark.create({
  name,
  // Inside underline's tags (inline-marks.js), outside every delimiter, so
  // a `**` or `~~` still written beside one stands against a tag.
  priority: 999,
  parseHTML() { return [] },
  renderHTML() { return [tag, 0] },
  addStorage() {
    return { markdown: { serialize: { open: `<${tag}>`, close: `</${tag}>` }, parse: {} } }
  },
})

export const FallbackMarks = Object.entries(FALLBACK).map(([mark, name]) => fallbackMark(name, TAGS[mark]))

// Each editor's kept answers: by block node, the runs to write as tags; and
// the last document made writable, with its copy.
const kept = new WeakMap()
// Copies already made writable, which are written as they stand.
const prepared = new WeakSet()

function keptFor(editor) {
  let entry = kept.get(editor)
  if (!entry) {
    entry = { copies: new WeakMap(), doc: null, copy: null, checks: 0 }
    kept.set(editor, entry)
  }
  return entry
}

// How many blocks have been written alone and read back, for the checks
// that hold typing to checking only the block typed in.
export function fallbackChecks(editor) {
  return keptFor(editor).checks
}

// Has the serializer write every document through writableDocument. The
// stock writer stays reachable as stockSerialize, which the check itself
// writes blocks with.
export function installMarkFallback(editor) {
  const serializer = editor.storage.markdown.serializer
  if (serializer.stockSerialize) return
  const stock = serializer.serialize.bind(serializer)
  serializer.stockSerialize = stock
  serializer.serialize = content => stock(content && content.type ? writableDocument(editor, content) : content)
}

// The document as the writer is given it: the same document, or a copy in
// which the runs that would not read back carry the tag-writing marks, at
// the same positions.
export function writableDocument(editor, doc) {
  if (prepared.has(doc)) return doc
  const entry = keptFor(editor)
  if (entry.doc === doc) return entry.copy
  const copy = writableNode(editor, entry, doc)
  if (copy !== doc) prepared.add(copy)
  entry.doc = doc
  entry.copy = copy
  return copy
}

// A node as the writer is given it, kept by node: itself where nothing in
// it is written as tags.
function writableNode(editor, entry, node) {
  let copy = entry.copies.get(node)
  if (copy) return copy
  if (node.isTextblock) {
    copy = node.type.spec.code ? node : tagged(editor, node, runsToTag(editor, node))
  } else if (node.childCount === 0 || (node.type.name === 'table' && writtenAsHTML(editor, node))) {
    copy = node
  } else {
    const children = []
    let changed = false
    node.forEach(child => {
      const written = writableNode(editor, entry, child)
      if (written !== child) changed = true
      children.push(written)
    })
    copy = changed ? node.copy(Fragment.fromArray(children)) : node
  }
  entry.copies.set(node, copy)
  return copy
}

// Whether the writer writes a table as HTML, as it does one Markdown can't
// hold.
function writtenAsHTML(editor, table) {
  const serializer = editor.storage.markdown.serializer
  const write = serializer.stockSerialize ?? serializer.serialize.bind(serializer)
  return write(editor.schema.nodes.doc.create(null, table)).trimStart().startsWith('<')
}

// A textblock with `runs` carrying the tag-writing marks in place of their
// own.
function tagged(editor, block, runs) {
  if (!runs.length) return block
  const schema = editor.schema
  const tr = new Transform(schema.nodes.doc.create(null, schema.nodes.paragraph.create(null, block.content)))
  for (const run of runs) {
    tr.removeMark(run.from + 1, run.to + 1, schema.marks[run.mark])
    tr.addMark(run.from + 1, run.to + 1, schema.marks[FALLBACK[run.mark]].create())
  }
  return block.copy(tr.doc.firstChild.content)
}

// The runs of a block to write as tags: [] where it reads back as it is,
// which is every block with none of the checked marks.
export function runsToTag(editor, block) {
  let marked = false
  block.forEach(child => {
    if (!marked) for (const mark of child.marks) if (BITS[mark.type.name] & CHECKED) marked = true
  })
  if (!marked) return []
  const schema = editor.schema
  const probe = probeOf(schema, block)
  const runs = runsOf(probe)
  let differs = difference(editor, probe, [])
  if (!differs) return []
  // The runs beside where the reading parts from the document; then, if it
  // still does, every run in the block, which reads back as tags anywhere.
  const near = runs.filter(run => run.from <= differs.to + 1 && run.to >= differs.from - 1)
  if (near.length && near.length < runs.length && !difference(editor, probe, near)) return near
  // Only where the tags read back: where even they don't (text the writer
  // already writes otherwise, as `&copy;` typed as words), the block is
  // written as before.
  return difference(editor, probe, runs) ? [] : runs
}

// The block's inline content as a paragraph of text and breaks alone.
function probeOf(schema, block) {
  const content = []
  block.forEach(child => {
    if (child.isText || child.type.name === 'hardBreak') content.push(child)
    else content.push(schema.text(STAND_IN, child.marks))
  })
  return schema.nodes.paragraph.create(null, content)
}

// Each maximal run of a checked mark, by offset in the block.
function runsOf(paragraph) {
  const runs = []
  const open = {}
  let offset = 0
  const close = (mark, at) => {
    if (open[mark] !== undefined) {
      runs.push({ mark, from: open[mark], to: at })
      delete open[mark]
    }
  }
  paragraph.forEach(child => {
    const names = new Set(child.marks.map(mark => mark.type.name))
    for (const mark of Object.keys(TAGS)) {
      if (names.has(mark)) { if (open[mark] === undefined) open[mark] = offset } else close(mark, offset)
    }
    offset += child.nodeSize
  })
  for (const mark of Object.keys(TAGS)) close(mark, offset)
  return runs
}

// Where the paragraph, with `runs` written as tags, reads back otherwise
// than it is: the first and last offsets that differ, or null.
function difference(editor, paragraph, runs) {
  const entry = keptFor(editor)
  entry.checks++
  const schema = editor.schema
  let probe = paragraph
  if (runs.length) {
    const tr = new Transform(schema.nodes.doc.create(null, paragraph))
    for (const run of runs) {
      tr.removeMark(run.from + 1, run.to + 1, schema.marks[run.mark])
      tr.addMark(run.from + 1, run.to + 1, schema.marks[FALLBACK[run.mark]].create())
    }
    probe = tr.doc.firstChild
  }
  const serializer = editor.storage.markdown.serializer
  const write = serializer.stockSerialize ?? serializer.serialize.bind(serializer)
  const markdown = write(schema.nodes.doc.create(null, probe))
  // Spaces and breaks at a block's ends are not written, nor read.
  const wanted = trimmed(charactersOf(probe))
  const read = trimmed(readBack(editor.storage.markdown.parser.md, markdown))
  const lead = wanted.lead
  if (read.text === wanted.text) {
    let from = -1
    let to = -1
    for (let i = 0; i < wanted.bits.length; i++) {
      // A space the writer moves out of a `**` or `~~`, as it must, reads
      // back without the mark, and looks the same: only underline and code
      // are drawn on a space.
      const same = /\s/.test(wanted.text[i])
        ? (wanted.bits[i] & ~CHECKED) === (read.bits[i] & ~CHECKED)
        : wanted.bits[i] === read.bits[i]
      if (!same) {
        if (from < 0) from = i
        to = i
      }
    }
    return from < 0 ? null : { from: from + lead, to: to + lead }
  }
  // The text itself differs: between what the two share at each end.
  const a = wanted.text
  const b = read.text
  let start = 0
  while (start < a.length && start < b.length && a[start] === b[start]) start++
  let end = 0
  while (end < a.length - start && end < b.length - start && a[a.length - 1 - end] === b[b.length - 1 - end]) end++
  return { from: start + lead, to: Math.max(start, a.length - 1 - end) + lead }
}

// Characters without the whitespace at either end, and how many were taken
// from the start.
function trimmed({ text, bits }) {
  let start = 0
  let end = text.length
  while (start < end && /\s/.test(text[start])) start++
  while (end > start && /\s/.test(text[end - 1])) end--
  return { text: text.slice(start, end), bits: bits.slice(start, end), lead: start }
}

// The paragraph's characters, a break as a line end, each with its marks.
function charactersOf(paragraph) {
  let text = ''
  const bits = []
  paragraph.forEach(child => {
    let value = 0
    for (const mark of child.marks) {
      const name = FALLBACK_OF[mark.type.name] ?? mark.type.name
      value |= BITS[name] ?? 0
    }
    const piece = child.isText ? child.text : '\n'
    text += piece
    for (let i = 0; i < piece.length; i++) bits.push(value)
  })
  return { text, bits }
}

// A tag-writing mark is read back as the mark it stands for.
const FALLBACK_OF = Object.fromEntries(Object.entries(FALLBACK).map(([mark, name]) => [name, mark]))

// What the editor reads from a line of inline Markdown: its characters, a
// break as a line end, each with the marks it would have. The editor's
// markdown-it reads it; its tokens are taken as the editor's schema takes
// the HTML they make: `<s>` or `<del>` strikes, `<strong>` or `<b>` bolds,
// and any other tag is no text at all.
export function readBack(md, markdown) {
  const tokens = md.parseInline(markdown, {})
  let text = ''
  const bits = []
  const depth = { 1: 0, 2: 0, 4: 0, 8: 0, 16: 0 }
  const current = () => {
    let value = 0
    for (const bit of [1, 2, 4, 8, 16]) if (depth[bit] > 0) value |= bit
    return value
  }
  const add = (piece, extra = 0) => {
    const value = current() | extra
    text += piece
    for (let i = 0; i < piece.length; i++) bits.push(value)
  }
  const step = (bit, by) => { depth[bit] = Math.max(0, depth[bit] + by) }
  const walk = list => {
    for (const token of list) {
      switch (token.type) {
        case 'text': add(token.content); break
        case 'code_inline': add(token.content, BITS.code); break
        case 'softbreak':
        case 'hardbreak': add('\n'); break
        case 'strong_open': step(BITS.bold, 1); break
        case 'strong_close': step(BITS.bold, -1); break
        case 'em_open': step(BITS.italic, 1); break
        case 'em_close': step(BITS.italic, -1); break
        case 's_open': step(BITS.strike, 1); break
        case 's_close': step(BITS.strike, -1); break
        case 'html_inline': {
          const tag = /^<(\/?)([A-Za-z]+)(?:\s[^<>]*)?\/?>$/.exec(token.content)
          if (!tag) break
          const name = tag[2].toLowerCase()
          if (name === 'br') add('\n')
          else if (TAG_BITS[name]) step(TAG_BITS[name], tag[1] ? -1 : 1)
          break
        }
        case 'link_open':
        case 'link_close':
          break
        default:
          if (token.children) walk(token.children)
          else if (token.content) add(token.content)
      }
    }
  }
  for (const token of tokens) walk(token.children ?? [token])
  return { text, bits }
}
