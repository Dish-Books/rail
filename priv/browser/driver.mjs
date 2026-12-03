import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { basename, dirname } from 'node:path'

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

const mimeTypes = {
  csv: 'text/csv',
  jpeg: 'image/jpeg',
  jpg: 'image/jpeg',
  pdf: 'application/pdf',
  png: 'image/png',
  qbo: 'application/vnd.intu.qbo',
  txt: 'text/plain',
  webp: 'image/webp',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
}

const mimeOf = (path) => mimeTypes[path.split('.').pop().toLowerCase()] ?? 'application/octet-stream'

const keys = {
  Enter: { code: 'Enter', keyCode: 13, text: '\r' },
  Tab: { code: 'Tab', keyCode: 9, text: '\t' },
  Escape: { code: 'Escape', keyCode: 27 },
  Backspace: { code: 'Backspace', keyCode: 8 },
  Delete: { code: 'Delete', keyCode: 46 },
  Space: { code: 'Space', keyCode: 32, text: ' ' },
  ArrowLeft: { code: 'ArrowLeft', keyCode: 37 },
  ArrowUp: { code: 'ArrowUp', keyCode: 38 },
  ArrowRight: { code: 'ArrowRight', keyCode: 39 },
  ArrowDown: { code: 'ArrowDown', keyCode: 40 },
  Home: { code: 'Home', keyCode: 36 },
  End: { code: 'End', keyCode: 35 },
  PageUp: { code: 'PageUp', keyCode: 33 },
  PageDown: { code: 'PageDown', keyCode: 34 }
}

export async function openBrowser(pageUrl) {
  const ws = new WebSocket(pageUrl)
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve)
    ws.addEventListener('error', () =>
      reject(new Error(`could not attach to ${pageUrl}; call browser_connect again for your tab's address`))
    )
  })

  let nextId = 1
  const pending = new Map()
  const listeners = new Map()
  ws.addEventListener('message', (event) => {
    const message = JSON.parse(event.data)
    if (!message.id) {
      for (const handler of listeners.get(message.method) ?? []) handler(message.params)
      return
    }
    if (!pending.has(message.id)) return
    const { resolve, reject } = pending.get(message.id)
    pending.delete(message.id)
    message.error ? reject(new Error(`${JSON.stringify(message.error)}`)) : resolve(message.result)
  })

  const send = (method, params = {}) =>
    new Promise((resolve, reject) => {
      const id = nextId++
      pending.set(id, { resolve, reject })
      ws.send(JSON.stringify({ id, method, params }))
    })

  const on = (method, handler) => listeners.set(method, [...(listeners.get(method) ?? []), handler])

  const evaluate = async (expression) => {
    const { result, exceptionDetails } = await send('Runtime.evaluate', {
      expression,
      returnByValue: true,
      awaitPromise: true
    })
    if (exceptionDetails) {
      throw new Error(`${expression} threw: ${exceptionDetails.exception?.description ?? exceptionDetails.text}`)
    }
    return result.value
  }

  const locate = (selectorExpression, at) =>
    evaluate(`
      (() => {
        const el = ${selectorExpression}
        if (!(el instanceof Element)) return null
        let r = el.getBoundingClientRect()
        if (r.top < 0 || r.bottom > innerHeight || r.left < 0 || r.right > innerWidth) {
          el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' })
          r = el.getBoundingClientRect()
        }
        const x = ${at === 'left' ? 'r.left + Math.min(22, r.width / 2)' : 'r.left + r.width / 2'}
        const y = r.top + r.height / 2
        const top = document.elementFromPoint(x, y)
        const covered = top && top !== el && !el.contains(top) ? top.outerHTML.slice(0, 120) : null
        return { x, y, width: r.width, height: r.height, covered }
      })()
    `)

  const point = async (selectorExpression, at, verb) => {
    const box = await locate(selectorExpression, at)
    if (!box) throw new Error(`nothing to ${verb} for ${selectorExpression}`)
    if (!box.width || !box.height) throw new Error(`${selectorExpression} has no size: hidden, or not rendered yet`)
    if (box.covered) console.warn(`${verb} ${selectorExpression}: covered by ${box.covered}, which takes the event`)
    return box
  }

  const problems = []
  const note = (kind, detail) => problems.push({ kind, detail })
  on('Runtime.consoleAPICalled', ({ type, args }) => {
    if (type !== 'error' && type !== 'warning') return
    note(`console.${type}`, args.map((a) => a.value ?? a.description ?? a.type).join(' '))
  })
  on('Runtime.exceptionThrown', ({ exceptionDetails }) =>
    note('uncaught exception', exceptionDetails.exception?.description ?? exceptionDetails.text)
  )
  on('Log.entryAdded', ({ entry }) => {
    if (entry.level !== 'error' && entry.level !== 'warning') return
    if (/software WebGL|GPU stall|swiftshader|GroupMarkerNotSet/i.test(entry.text)) return
    note(`browser ${entry.level}`, `${entry.text} ${entry.url ?? ''}`.trim())
  })
  on('Network.responseReceived', ({ response }) => {
    if (response.status >= 400) note(`http ${response.status}`, response.url)
  })
  on('Network.webSocketClosed', ({ requestId }) => note('websocket closed', requestId))

  await send('Page.enable')
  await send('Runtime.enable')
  await send('Log.enable')
  await send('Network.enable')

  const press = async (key) => {
    const known = keys[key]
    if (!known) throw new Error(`press knows ${Object.keys(keys).join(', ')}; type anything else`)
    const params = { key, code: known.code, windowsVirtualKeyCode: known.keyCode }
    await send('Input.dispatchKeyEvent', known.text ? { ...params, type: 'keyDown', text: known.text } : { ...params, type: 'rawKeyDown' })
    await send('Input.dispatchKeyEvent', { ...params, type: 'keyUp' })
    await sleep(60)
  }

  const type = async (text) => {
    for (const char of text) {
      await send('Input.dispatchKeyEvent', { type: 'keyDown', text: char })
      await send('Input.dispatchKeyEvent', { type: 'keyUp', text: char })
      await sleep(45)
    }
  }

  const browser = {
    send,
    on,
    evaluate,
    wait: sleep,

    async click(selectorExpression, { at = 'center' } = {}) {
      const { x, y } = await point(selectorExpression, at, 'click')
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y })
      for (const type of ['mousePressed', 'mouseReleased']) {
        await send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 })
      }
      await sleep(200)
    },

    async hover(selectorExpression) {
      const { x, y } = await point(selectorExpression, 'center', 'hover')
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y })
      await sleep(300)
    },

    async scroll(target) {
      const { x, y, deltaY } = await evaluate(`
        (() => {
          const by = ${typeof target === 'string' ? 'null' : JSON.stringify(target.y)}
          if (by !== null) return { x: innerWidth / 2, y: innerHeight / 2, deltaY: by }
          const el = ${typeof target === 'string' ? target : 'null'}
          if (!(el instanceof Element)) return { deltaY: null }
          const scrolls = (node) =>
            ['auto', 'scroll'].includes(getComputedStyle(node).overflowY) && node.scrollHeight > node.clientHeight
          let pane = el.parentElement
          while (pane && !scrolls(pane)) pane = pane.parentElement
          const box = pane ? pane.getBoundingClientRect() : { left: 0, top: 0, right: innerWidth, bottom: innerHeight }
          let left = Math.max(box.left, 0)
          let right = Math.min(box.right, innerWidth)
          let top = Math.max(box.top, 0)
          let bottom = Math.min(box.bottom, innerHeight)
          const r = el.getBoundingClientRect()
          const high = box.bottom - box.top
          // An element taller than its pane can never fit, so a pane wholly on screen still counts as shown.
          const shown = bottom - top >= Math.min(r.height, high) && bottom - top >= high / 4 && right - left >= 2
          if (!shown) {
            left = 0
            top = 0
            right = innerWidth
            bottom = innerHeight
          }
          const clamp = (value, min, max) => Math.min(Math.max(value, min), max - 1)
          // Centering an element the pane hides would scroll the pane past, so its nearest part comes on.
          const aim = shown ? r.top + r.height / 2 : clamp(r.top + r.height / 2, box.top, box.bottom)
          const beside = box.top > 0 ? box.top - 1 : box.bottom + 1
          return {
            x: clamp(r.left + r.width / 2, left, right),
            y: shown ? clamp(r.top + r.height / 2, top, bottom) : clamp(beside, 0, innerHeight),
            deltaY: aim - (top + bottom) / 2
          }
        })()
      `)
      if (typeof deltaY !== 'number') throw new Error(`nothing to scroll to for ${JSON.stringify(target)}`)
      await send('Input.dispatchMouseEvent', { type: 'mouseWheel', x, y, deltaX: 0, deltaY })
      await sleep(200)
    },

    press,
    type,

    async selectAll() {
      const modifiers = process.platform === 'darwin' ? 4 : 2
      await send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'a', code: 'KeyA', modifiers, commands: ['selectAll'] })
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'a', code: 'KeyA', modifiers })
    },

    async select(selectorExpression, value) {
      const chosen = await evaluate(`
        (() => {
          const el = ${selectorExpression}
          if (!(el instanceof HTMLSelectElement)) return 'not a select'
          el.value = ${JSON.stringify(value)}
          if (el.value !== ${JSON.stringify(value)}) return 'no such option'
          el.dispatchEvent(new Event('input', { bubbles: true }))
          el.dispatchEvent(new Event('change', { bubbles: true }))
          window.__railAction?.('click')
          return 'ok'
        })()
      `)
      if (chosen !== 'ok') throw new Error(`select ${selectorExpression} ${JSON.stringify(value)}: ${chosen}`)
      await sleep(200)
    },

    async typeDate(selectorExpression, digits, expected) {
      await browser.click(selectorExpression, { at: 'left' })
      for (let i = 0; i < 3; i++) await press('ArrowLeft')
      await type(digits)
      await sleep(900)
      const value = await evaluate(`${selectorExpression}.value`)
      if (value !== expected) throw new Error(`date input reads ${value}, expected ${expected}`)
    },

    async upload(selectorExpression, paths, { contentType = null } = {}) {
      const files = paths.map((path) => {
        const bytes = readFileSync(path)
        if (bytes.length > 8_000_000) throw new Error(`${path} is too large to upload this way`)
        return { name: basename(path), type: contentType ?? mimeOf(path), data: bytes.toString('base64') }
      })

      const registered = await evaluate(`
        (() => {
          const el = ${selectorExpression}
          if (!el) return 'no element'
          const files = ${JSON.stringify(files)}.map(({ name, type, data }) => {
            const bytes = Uint8Array.from(atob(data), (char) => char.charCodeAt(0))
            return new File([bytes], name, { type })
          })
          el.dispatchEvent(new CustomEvent('track-uploads', { detail: { files }, bubbles: true }))
          window.__railAction?.('click')
          return 'dispatched'
        })()
      `)
      if (registered !== 'dispatched') throw new Error(`nothing to upload to for ${selectorExpression}`)

      for (let attempt = 0; attempt < 40; attempt++) {
        const refs = await evaluate(`
          ['active', 'preflighted', 'done']
            .map((kind) => ${selectorExpression}.getAttribute('data-phx-' + kind + '-refs') || '')
            .filter((refs) => refs !== '')
            .join(' ')
        `)
        if (refs !== '') return refs
        await sleep(150)
      }

      throw new Error(`LiveView never registered an upload entry for ${selectorExpression}`)
    },

    async expect(jsExpression, description) {
      if (!(await evaluate(jsExpression))) throw new Error(`expected ${description}`)
    },

    async refute(jsExpression, description) {
      if (await evaluate(jsExpression)) throw new Error(`expected no ${description}`)
    },

    async until(jsExpression, { timeoutMs = 10_000, description = jsExpression } = {}) {
      const deadline = Date.now() + timeoutMs
      while (Date.now() < deadline) {
        try {
          if (await evaluate(jsExpression)) return
        } catch {
        }
        await sleep(100)
      }
      throw new Error(`timed out waiting for ${description}`)
    },

    async goto(url, settleMs = 1500) {
      const target = /^[a-z]+:/i.test(url) ? url : new URL(url, await evaluate('location.href')).href
      const { errorText } = await send('Page.navigate', { url: target })
      if (errorText) throw new Error(`could not open ${target}: ${errorText}`)
      await sleep(settleMs)
    },

    text: () => evaluate('document.body.innerText'),

    async shot(path) {
      const { data } = await send('Page.captureScreenshot', { format: 'png' })
      mkdirSync(dirname(path), { recursive: true })
      writeFileSync(path, Buffer.from(data, 'base64'))
      return path
    },

    async resize(width, height) {
      await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: width < 768 })
      await sleep(400)
    },

    drainProblems: () => problems.splice(0, problems.length),

    async close() {
      await sleep(100)
      ws.close()
    }
  }

  return browser
}
