// Strikethrough and underline, as a writing stores them.
//
// Strikethrough is Markdown's own `~~struck~~`, which tiptap-markdown
// already writes for a mark named `strike`. Underline has no Markdown of its
// own, so it is stored as the inline HTML `<u>underlined</u>`, the owner's
// choice. Without a writer of its own the library wrote underline through its
// catch-all HTML mark, which builds the tags by drawing the mark into a DOM
// and reading them back: the same `<u>` today, but only in a page, and
// nothing here would say if an option on the mark changed what it drew.
// Spelled out here it is the same bytes on every path, and testable without
// a page.
//
// The page reads `<u>` because it parses Markdown with html on, as it always
// has: its footnotes, pictures and recordings are HTML by the time the editor
// reads them. What the schema has no mark or node for is dropped by the
// editor's parse, so html on lets in only what the schema already holds.
//
// The keys are the Mac's: ⌘U for underline, as TextEdit and Pages have it,
// and ⇧⌘X for strikethrough, as Word and Google Docs have it. Strike's own
// ⇧⌘S is taken off, since on a Mac that is Save As's.

import { Strike } from '@tiptap/extension-strike'
import { Underline } from '@tiptap/extension-underline'

export const UNDERLINE_OPEN = '<u>'
export const UNDERLINE_CLOSE = '</u>'
// Above every other extension's default of 100.
export const UNDERLINE_PRIORITY = 1000

export const LampStrike = Strike.extend({
  addKeyboardShortcuts() {
    return {
      'Mod-Shift-x': () => this.editor.commands.toggleStrike(),
    }
  },
})

export const LampUnderline = Underline.extend({
  // Outermost of the marks, so bold, italic and strikethrough are written
  // inside its tags. A `~~` or `**` that closes just after `</u>` and before
  // a letter, as at `<u>word</u>s`, can't close by CommonMark's rules, and the
  // writer moved it back into the tag, `</u~~>`. Inside, every delimiter
  // stands against a tag, where it always opens or closes.
  priority: UNDERLINE_PRIORITY,
  addStorage() {
    return {
      markdown: {
        serialize: { open: UNDERLINE_OPEN, close: UNDERLINE_CLOSE },
        // markdown-it passes the tags through as inline HTML, and the mark's
        // own parseHTML reads them.
        parse: {},
      },
    }
  },
})
