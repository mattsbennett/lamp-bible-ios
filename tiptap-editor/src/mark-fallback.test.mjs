// Bold, italic and strikethrough written as tags where Markdown's own marks
// would not read back (mark-fallback.js), run against the real extensions,
// writer and markdown-it without a page, as inline-marks.test.mjs is. The
// page's own reading of the tags into marks is the WebKit check's.
import assert from 'node:assert/strict'
import { getSchemaByResolvedExtensions, resolveExtensions } from '@tiptap/core'
import { StarterKit } from '@tiptap/starter-kit'
import { Markdown } from 'tiptap-markdown'
import { LampStrike, LampUnderline } from './inline-marks.js'
import { FallbackMarks, installMarkFallback, readBack, fallbackChecks, writableDocument } from './mark-fallback.js'
import { traceDocument, placeByTrace, tidyKeeping, alignNote, aroundLink } from './review-trace.js'

const extensions = resolveExtensions([
  StarterKit.configure({ heading: { levels: [1, 2, 3] }, hardBreak: false, codeBlock: false, strike: false, underline: false }),
  LampStrike,
  LampUnderline,
  ...FallbackMarks,
  Markdown.configure({ html: true, tightLists: true }),
])
const schema = getSchemaByResolvedExtensions(extensions)
const editor = { schema, extensionManager: { extensions }, storage: {}, options: { content: null } }
const markdown = extensions.find(extension => extension.name === 'markdown')
markdown.config.onBeforeCreate.call({ editor, options: markdown.options })
installMarkFallback(editor)
const { serializer, parser } = editor.storage.markdown

const text = (value, ...marks) => ({ type: 'text', text: value, marks: marks.map(type => ({ type })) })
const paragraph = (...content) => ({ type: 'paragraph', content })
const doc = (...content) => schema.nodeFromJSON({ type: 'doc', content })
const written = node => tidyKeeping(serializer.serialize(node)).text
// What the editor reads back: the words, and each word's marks.
const BIT = { 1: 'b', 2: 'i', 4: 's', 8: 'u', 16: 'c' }
const styled = markdown => {
  const read = readBack(parser.md, markdown)
  const out = []
  let i = 0
  while (i < read.text.length) {
    let j = i
    while (j < read.text.length && read.bits[j] === read.bits[i]) j++
    const marks = Object.keys(BIT).filter(bit => read.bits[i] & bit).map(bit => BIT[bit]).join('')
    out.push(marks ? `${read.text.slice(i, j)}[${marks}]` : read.text.slice(i, j))
    i = j
  }
  return out.join('')
}

let failures = 0
function test(name, body) {
  try {
    body()
  } catch (error) {
    failures++
    console.log(`FAIL ${name}\n  ${error.message.split('\n').join('\n  ')}`)
  }
}

test('strike across an underline beside punctuation keeps "(old)" struck', () => {
  // Codex's case: `See <u>note</u>~~<u>(old)</u>copy~~`. Written with `~~`
  // the strike could not open after "note", and "(old)" lost it.
  const md = written(doc(paragraph(text('See '), text('note', 'underline'), text('(old)', 'underline', 'strike'), text('copy', 'strike'))))
  assert.equal(md, 'See <u>note<s>(old)</s></u><s>copy</s>')
  assert.equal(styled(md), 'See note[u](old)[su]copy[s]')
})

test('italic and strike ending inside a word keep the word whole', () => {
  // `*~~word~~*s` can't close; the stock writer wrote `*~~word~~~~.`.
  const md = written(doc(paragraph(text('One '), text('word', 'italic', 'strike'), text('s.'))))
  assert.equal(md, 'One <em><s>word</s></em>s.')
  assert.equal(styled(md), 'One word[is]s.')
  const bold = written(doc(paragraph(text('One '), text('word', 'bold', 'strike'), text('s.'))))
  assert.equal(styled(bold), 'One word[bs]s.')
})

test('a run that ends on punctuation before a letter keeps its punctuation', () => {
  // The stock writer moved the `.` out of the strike: `~~word~~.s`.
  const md = written(doc(paragraph(text('One '), text('word.', 'strike'), text('s.'))))
  assert.equal(styled(md), 'One word.[s]s.')
})

test('a run whose edge spaces the writer moves out is no difference', () => {
  assert.equal(written(doc(paragraph(text('a'), text(' b ', 'strike'), text('c')))), 'a ~~b~~ c')
  assert.equal(written(doc(paragraph(text('a'), text(' b ', 'bold'), text('c')))), 'a **b** c')
})

test('only the runs where the reading parts are written as tags', () => {
  const md = written(doc(paragraph(text('A '), text('fine', 'bold'), text(' and '), text('word', 'italic', 'strike'), text('s.'))))
  assert.equal(md, 'A **fine** and <em><s>word</s></em>s.')
})

test('a writing whose marks read back is written byte for byte as before, with no HTML', () => {
  const plain = doc(
    { type: 'heading', attrs: { level: 2 }, content: [text('A '), text('bold', 'bold'), text(' title')] },
    paragraph(text('Plain '), text('bold', 'bold'), text(' and '), text('slant', 'italic'), text(' and '), text('gone', 'strike'), text('.')),
    paragraph(text('Mid'), text('word', 'bold'), text('s and '), text('code', 'code'), text(' and '), text('<u>', 'italic'), text(' as text.')),
    { type: 'bulletList', content: [{ type: 'listItem', content: [paragraph(text('item', 'strike'))] }] },
  )
  const stock = serializer.stockSerialize(plain)
  assert.equal(serializer.serialize(plain), stock)
  assert.equal(writableDocument(editor, plain), plain)
  assert.ok(!/<(strong|em|s)>/.test(stock), stock)
})

test('a block without bold, italic or strike is never checked; an unchanged block is checked once', () => {
  const before = fallbackChecks(editor)
  const prose = paragraph(text('Words, '), text('underlined', 'underline'), text(' and '), text('code', 'code'), text('.'))
  serializer.serialize(doc(prose, prose, prose))
  assert.equal(fallbackChecks(editor), before)
  const marked = schema.nodeFromJSON(paragraph(text('Some '), text('bold', 'bold'), text('.')))
  const plainBlock = schema.nodeFromJSON(paragraph(text('Plain.')))
  const first = schema.node('doc', null, [marked, plainBlock])
  serializer.serialize(first)
  const once = fallbackChecks(editor)
  assert.equal(once, before + 1)
  // The same block in a new document, as after typing elsewhere: not again.
  const typed = schema.node('doc', null, [marked, schema.nodeFromJSON(paragraph(text('Plain, typed.')))])
  serializer.serialize(typed)
  assert.equal(fallbackChecks(editor), once)
})

test('where even the tags would not read back, the block is written as before', () => {
  // `&copy;` typed as words: the writer writes it as the entity either way.
  const page = doc(paragraph(text('One '), text('&copy;', 'strike'), text(' s.')))
  assert.equal(serializer.serialize(page), serializer.stockSerialize(page))
})

test('a block left as it was is not copied again', () => {
  const tagged = schema.nodeFromJSON(paragraph(text('One '), text('word', 'italic', 'strike'), text('s.')))
  const list = schema.nodeFromJSON({ type: 'bulletList', content: [{ type: 'listItem', content: [paragraph(text('A '), text('word.', 'strike'), text('s'))] }] })
  const first = schema.node('doc', null, [tagged, list, schema.nodeFromJSON(paragraph(text('Plain.')))])
  const second = schema.node('doc', null, [tagged, list, schema.nodeFromJSON(paragraph(text('Plain, typed.')))])
  const a = writableDocument(editor, first)
  const b = writableDocument(editor, second)
  assert.notEqual(a.child(0), tagged)
  assert.equal(b.child(0), a.child(0))
  assert.equal(b.child(1), a.child(1))
  assert.equal(written(second), 'One <em><s>word</s></em>s.\n\n- A <s>word.</s>s\n\nPlain, typed.')
})

test('review marks are placed over the tags as over `<u>`', () => {
  const page = doc(paragraph(text('See '), text('note', 'underline'), text('(old)', 'underline', 'strike'), text('copy', 'strike'), text(' end.')))
  const trace = traceDocument(editor, page, tidy => tidyKeeping(tidy).text)
  assert.ok(trace, 'the tracing writer disagreed with the writer')
  assert.equal(trace.text, 'See <u>note<s>(old)</s></u><s>copy</s> end.')
  const at = word => {
    let found = -1
    page.descendants((node, pos) => {
      if (found < 0 && node.isText && node.text.includes(word)) found = pos + node.text.indexOf(word)
    })
    return found
  }
  const placed = placeByTrace('See <u>note<s>\uE000(old)\uE001</s></u><s>copy</s> end.', trace)
  assert.ok(placed && placed.ranges, `nothing placed: ${JSON.stringify(placed)}`)
  assert.deepEqual(placed.ranges.map(range => [range.from, range.to]), [[at('(old)'), at('(old)') + 5]])
  // Marks on the tags alone, where only the styling changed, are points.
  const tags = placeByTrace('See <u>note\uE000<s>\uE001(old)\uE000</s>\uE001</u><s>copy</s> end.', trace)
  assert.ok(tags && tags.ranges, `refused: ${JSON.stringify(tags)}`)
  assert.equal(tags.unshown ?? 0, 0)
})

test('a note\'s letters are not matched to the letters of its tags', () => {
  // The `s` after `</em>` is the shown `s`, not the one in `</s>`.
  const words = 'One <em><s>word</s></em>s.'
  const map = alignNote(words, 'One words.')
  assert.equal(map[words.lastIndexOf('s.')], 8)
  assert.equal(map[words.indexOf('/s>') + 1], -1)
  // An escaped tag is text, and is matched as text.
  const escaped = 'A \\<s> b'
  assert.equal(alignNote(escaped, 'A \\<s> b')[escaped.indexOf('s')], escaped.indexOf('s'))
})

test('a clear of a link\'s whole label takes in its address, through the label\'s tags', () => {
  const line = 'Read [<em><s>word</s></em>s.](https://example.com) now.'
  assert.deepEqual(aroundLink(line, { from: line.indexOf('word'), to: line.indexOf('](') }), { from: line.indexOf('['), to: line.indexOf(') now') + 1 })
  const bold = 'Read [**word**](https://example.com) now.'
  assert.deepEqual(aroundLink(bold, { from: bold.indexOf('word'), to: bold.indexOf('**]') }), { from: bold.indexOf('['), to: bold.indexOf(') now') + 1 })
})

console.log(failures === 0 ? 'mark-fallback: all passed' : `\n${failures} failed`)
process.exit(failures === 0 ? 0 : 1)
