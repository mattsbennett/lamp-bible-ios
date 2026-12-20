import assert from 'node:assert/strict'
import { ImageBlock, replaceMediaImages } from './extensions/image-caption.js'

for (const path of ['media/map', 'lamp-media://morning/map.png']) {
  for (const title of ['', ' "A map (north)"']) {
    const markdown = `![Map](${path}${title})`
    const expected = path === 'media/map' ? 'map' : path
    const src = replaceMediaImages(markdown, (caption, mediaId, suffix) => {
      assert.equal(mediaId, expected)
      let saved = ''
      ImageBlock.storage.markdown.serialize({ write: s => { saved += s }, closeBlock() {} },
        { attrs: { caption, mediaId, titleSuffix: suffix } })
      assert.equal(saved, markdown)
      return new Map([[expected, 'lamp-picture://image/registered']]).get(mediaId)
    })
    assert.equal(src, 'lamp-picture://image/registered')
  }
}
