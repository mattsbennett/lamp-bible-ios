// Strikethrough and underline as the page writes and reads them, and review
// marks placed on them, run against the real extensions and the real writer
// without a page: tiptap-markdown builds its writer and its markdown-it from
// an editor's schema and extensions alone, so a stand-in editor holding
// those is enough. Turning the Markdown back into a document needs a DOM,
// which the WebKit check (webkit/check.swift) has.
import assert from 'node:assert/strict'
import { getSchemaByResolvedExtensions, resolveExtensions, getExtensionField } from '@tiptap/core'
import { StarterKit } from '@tiptap/starter-kit'
import { Markdown } from 'tiptap-markdown'
import { LampStrike, LampUnderline, UNDERLINE_OPEN, UNDERLINE_CLOSE } from './inline-marks.js'
import { FallbackMarks, installMarkFallback } from './mark-fallback.js'
import { traceDocument, placeByTrace, tidyKeeping } from './review-trace.js'

// As editor.js configures them, less what needs a page.
const extensions = resolveExtensions([
  StarterKit.configure({
    heading: { levels: [1, 2, 3] },
    hardBreak: false,
    codeBlock: false,
    strike: false,
    underline: false,
    link: false,
  }),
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

let failures = 0
function test(name, body) {
  try {
    body()
  } catch (error) {
    failures++
    console.log(`FAIL ${name}\n  ${error.message.split('\n').join('\n  ')}`)
  }
}

// ---- Written ----

test('strikethrough is written as ~~', () => {
  assert.equal(written(doc(paragraph(text('One '), text('two', 'strike'), text(' three.')))), 'One ~~two~~ three.')
})

test('underline is written as <u>', () => {
  assert.equal(written(doc(paragraph(text('One '), text('two', 'underline'), text(' three.')))), 'One <u>two</u> three.')
  assert.equal(UNDERLINE_OPEN, '<u>')
  assert.equal(UNDERLINE_CLOSE, '</u>')
})

test('underline is written outside the others, and strike beside italic', () => {
  assert.equal(
    written(doc(paragraph(text('A '), text('both', 'strike', 'underline'), text(' end')))),
    'A <u>~~both~~</u> end'
  )
  assert.equal(
    written(doc(paragraph(text('bold', 'bold', 'underline'), text(' and '), text('slant', 'italic', 'strike')))),
    '<u>**bold**</u> and *~~slant~~*'
  )
})

// A `~~` or `**` closing after `</u>` before a letter can't close, and the
// writer moved it back into the tag, `</u~~>`: underline outside keeps every
// delimiter against a tag.
test('underline ending inside a word keeps its tag whole', () => {
  const cases = [
    [[text('One '), text('word', 'underline', 'strike'), text('s.')], 'One <u>~~word~~</u>s.'],
    [[text('One '), text('word', 'underline', 'bold'), text('s.')], 'One <u>**word**</u>s.'],
    [[text('wo', 'strike'), text('rd', 'underline', 'strike'), text('s')], '~~wo~~<u>~~rd~~</u>s'],
    [[text('rd', 'underline', 'strike'), text('s', 'strike')], '<u>~~rd~~</u>~~s~~'],
  ]
  for (const [content, expected] of cases) assert.equal(written(doc(paragraph(...content))), expected)
  // And read back as the same marks.
  assert.equal(
    parser.md.render('One <u>~~word~~</u>s.').trim(),
    '<p>One <u><s>word</s></u>s.</p>'
  )
})

test('a struck run gives its edge spaces to the text beside it, as ~~ needs', () => {
  assert.equal(written(doc(paragraph(text('a'), text(' b ', 'strike'), text('c')))), 'a ~~b~~ c')
})

test('a heading and a list item keep them', () => {
  const written_ = written(doc(
    { type: 'heading', attrs: { level: 2 }, content: [text('Title', 'underline')] },
    { type: 'bulletList', content: [{ type: 'listItem', content: [paragraph(text('item', 'strike'))] }] },
  ))
  assert.equal(written_, '## <u>Title</u>\n\n- ~~item~~')
})

// ---- Read ----

test('markdown-it reads both, with html on as the page runs it', () => {
  const html = parser.md.render('One ~~two~~ <u>three</u> four.')
  assert.equal(html.trim(), '<p>One <s>two</s> <u>three</u> four.</p>')
})

test('a line that begins with <u> is a paragraph, not a block of HTML', () => {
  assert.equal(parser.md.render('<u>Opening</u> words.').trim(), '<p><u>Opening</u> words.</p>')
})

test('and the marks read what it draws', () => {
  const tags = mark => (schema.marks[mark].spec.parseDOM ?? []).map(rule => rule.tag).filter(Boolean)
  assert.ok(tags('underline').includes('u'), `underline reads ${tags('underline')}`)
  assert.ok(tags('strike').includes('s'), `strike reads ${tags('strike')}`)
})

// ---- Keys ----

test('the keys are ⌘U and ⇧⌘X, and ⇧⌘S is left to the Mac', () => {
  const commands = { toggleStrike: () => 'strike', toggleUnderline: () => 'underline' }
  const keys = extension => {
    const field = getExtensionField(extension, 'addKeyboardShortcuts', { editor: { commands } })
    return field ? field() : {}
  }
  const strike = keys(LampStrike)
  assert.deepEqual(Object.keys(strike), ['Mod-Shift-x'])
  assert.equal(strike['Mod-Shift-x'](), 'strike')
  const underline = keys(LampUnderline)
  assert.equal(underline['Mod-u']?.(), 'underline')
})

// ---- Review marks ----

// The document the marks are drawn in: positions of each word in it.
const page = doc(paragraph(text('One '), text('two', 'strike'), text(' '), text('three', 'underline'), text(' four.')))
const at = word => {
  let found = -1
  page.descendants((node, pos) => {
    if (found < 0 && node.isText && node.text.includes(word)) found = pos + node.text.indexOf(word)
  })
  return found
}
const trace = traceDocument(editor, page, tidy => tidyKeeping(tidy).text)

test('the page can trace a writing with both in it', () => {
  assert.ok(trace, 'the tracing writer disagreed with the stock writer')
  assert.equal(trace.text, 'One ~~two~~ <u>three</u> four.')
})

test('marks on struck and underlined words are drawn on those words', () => {
  const placed = placeByTrace('One ~~two~~ <u>three</u> four.', trace)
  assert.ok(placed && placed.ranges, `nothing placed: ${JSON.stringify(placed)}`)
  const ranges = placed.ranges.map(range => [range.from, range.to])
  assert.deepEqual(ranges, [[at('two'), at('two') + 3], [at('three'), at('three') + 5]])
})

test('marks on the tags alone, where only the styling changed, are still placed', () => {
  // What core marks when the assistant strikes or underlines words that
  // stood: the delimiters, which the page draws nothing of. Each is a point
  // at the edge of the words, as a mark on bold's `**` is.
  const placed = placeByTrace('One ~~two~~ <u>three</u> four.', trace)
  assert.ok(placed && placed.ranges, `refused: ${JSON.stringify(placed)}`)
  assert.equal(placed.unshown ?? 0, 0)
  const two = at('two')
  const three = at('three')
  assert.deepEqual(
    placed.ranges.map(range => [range.from, range.to]),
    [[two, two], [two + 3, two + 3], [three, three], [three + 5, three + 5]]
  )
})

console.log(failures === 0 ? 'inline-marks: all passed' : `\n${failures} failed`)
process.exit(failures === 0 ? 0 : 1)
