'use strict'

const terminal = new window.Terminal({
  theme: { background: '#0d0e10', foreground: '#eff2f7', cursor: '#72b6ff' },
  fontFamily: 'ui-monospace, Menlo, monospace',
  fontSize: 13,
  scrollback: 2000,
  allowProposedApi: true,
  linkHandler: { activate() {} }
})
const container = document.getElementById('terminal')
terminal.open(container)

let writing = false
let replaying = false
const bridge = window.webkit?.messageHandlers?.orcaTerminal
terminal.onData((text) => {
  if (!replaying) {
    bridge?.postMessage({ kind: writing ? 'query' : 'input', text })
  }
})
terminal.onBinary((text) => {
  if (!replaying) {
    bridge?.postMessage({ kind: writing ? 'query' : 'input', text })
  }
})
terminal.parser.registerOscHandler(52, () => true)

function measure() {
  const cell = document.createElement('span')
  cell.style.cssText =
    'position:absolute;visibility:hidden;white-space:pre;font:13px ui-monospace,Menlo,monospace'
  cell.textContent = 'MMMMMMMMMM'
  container.appendChild(cell)
  const size = cell.getBoundingClientRect()
  cell.remove()
  if (size.width && size.height && container.clientWidth && container.clientHeight) {
    bridge?.postMessage({
      kind: 'grid',
      cols: Math.floor(container.clientWidth / (size.width / 10)),
      rows: Math.floor(container.clientHeight / size.height)
    })
  }
}
new ResizeObserver(measure).observe(container)
measure()

window.orcaTerminalApply = async function apply(events, reset, silent) {
  replaying = silent
  try {
    if (reset) {
      terminal.reset()
    }
    for (const event of events) {
      if (event.grid) {
        terminal.resize(event.grid[0], event.grid[1])
      } else {
        const bytes = Uint8Array.from(atob(event.bytes), (char) => char.charCodeAt(0))
        writing = true
        try {
          await new Promise((resolve) => terminal.write(bytes, resolve))
        } finally {
          writing = false
        }
      }
    }
  } finally {
    replaying = false
  }
}

window.orcaTerminalKey = function key(command) {
  if (command.focus) {
    terminal.focus()
  } else {
    let text = command.text
    if (command.arrow) {
      text = `${terminal.modes.applicationCursorKeysMode ? '\x1bO' : '\x1b['}${command.arrow}`
    }
    if (typeof command.paste === 'string') {
      const normalized = command.paste.replace(/\r?\n/g, '\r')
      text = terminal.modes.bracketedPasteMode ? `\x1b[200~${normalized}\x1b[201~` : normalized
    }
    if (typeof text === 'string') {
      bridge?.postMessage({ kind: 'input', text })
    }
  }
}
