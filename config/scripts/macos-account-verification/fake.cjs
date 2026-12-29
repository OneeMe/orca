const fs = require('node:fs')
const path = require('node:path')
const { spawnSync } = require('node:child_process')
const readline = require('node:readline')
const root = __dirname
const args = process.argv.slice(2)
const has = (...names) => names.some((name) => args.includes(name))
const value = (name) => args.includes(name) ? args[args.indexOf(name) + 1] : undefined
const raw = process.env.AGY_UNIFIED_LOGIN ?? null
const imitateOlderDefault = fs.existsSync(path.join(root, 'imitate-legacy'))
const markerEnabled = raw === null ? !imitateOlderDefault : /^(1|true|on)$/i.test(raw.trim())
const home = process.env.HOME || ''
const gemini = value('--gemini-dir') || process.env.GEMINI_HOME || path.join(home, '.gemini')
const storage = path.resolve(gemini, value('--app-data-dir') || 'antigravity-cli')
const base = 'antigravity-oauth-token'
const fileMode = /^(1|true)$/i.test(process.env.AGY_CLI_FORCE_FILE_TOKEN_STORAGE || '') ||
  /^(1|true)$/i.test(process.env.AGY_ACP_FORCE_FILE_STORAGE || '') || Boolean(value('--app-data-dir')) ||
  Boolean(value('--gemini-dir')) || path.resolve(home) !== path.join(root, 'home')
const kind = has('--version', '-v') ? 'version'
  : has('--help', '-h') ? 'help'
    : has('acp', '--acp') ? 'acp' : has('usage', '/usage') ? 'usage'
      : has('--prompt-interactive') ? 'terminal' : 'other'

function currentAccount() {
  if (!['usage', 'acp', 'terminal'].includes(kind)) return { account: null, slot: null }
  const marker = fileMode ? path.join(storage, base + '-unified-session') : path.join(gemini, 'antigravity-unified-session')
  const slot = markerEnabled && fs.existsSync(marker) ? 'unified' : 'legacy'
  try {
    let credential
    if (fileMode) {
      credential = fs.readFileSync(path.join(storage, base + (slot === 'unified' ? '-unified' : '')), 'utf8')
    } else {
      const stored = spawnSync('/usr/bin/security', [
        'find-generic-password', '-s', 'gemini', '-a', slot === 'unified' ? 'antigravity-unified' : 'antigravity',
        '-w', path.join(root, 'fixture.keychain-db')
      ], { encoding: 'utf8', timeout: 2000, stdio: ['ignore', 'pipe', 'ignore'] })
      if (stored.status !== 0) return { account: null, slot }
      credential = stored.stdout.trim()
    }
    if (credential.startsWith('go-keyring-base64:')) {
      credential = Buffer.from(credential.slice('go-keyring-base64:'.length), 'base64').toString('utf8')
    }
    const email = JSON.parse(credential).id_token_email
    return { account: email === 'alice@example.invalid' ? 'A' : email === 'bob@example.invalid' ? 'B' : null, slot }
  } catch {
    return { account: null, slot }
  }
}

const login = currentAccount()
fs.appendFileSync(path.join(root, 'calls.jsonl'), JSON.stringify({
  kind, ...login, raw: ['0', '1', null].includes(raw) ? raw : 'other', storage: fileMode ? 'file' : 'keychain'
}) + '\n')

async function main() {
  if (kind === 'version') return console.log('agy 1.6.99')
  if (kind === 'help') return console.log('agy --login --logout --app-data-dir --acp usage models')
  if (kind === 'acp') {
    readline.createInterface({ input: process.stdin }).on('line', (line) => {
      let frame
      try { frame = JSON.parse(line) } catch { return }
      if (frame.id === undefined) return
      const result = frame.method === 'initialize'
        ? {protocolVersion:1,agentInfo:{name:'Antigravity ACP Server',version:'1.6.99'},agentCapabilities:{loadSession:true,sessionCapabilities:{list:{},resume:{}},_meta:{antigravity:{systemPrompt:{append:true}}}},authMethods:[]}
        : frame.method === 'session/new' ? {sessionId:'fixture-session',models:{currentModelId:'fixture-model',availableModels:[{modelId:'fixture-model',name:'Fixture Model'}]}}
          : frame.method === 'session/set_config_option' ? {configOptions:[]}
            : frame.method === 'session/prompt' ? {stopReason:'end_turn'}
              : frame.method === 'session/list' ? {sessions:[]} : {}
      console.log(JSON.stringify({jsonrpc:'2.0',id:frame.id,result}))
    })
    return
  }
  if (kind === 'usage') {
    const custom = path.join(root, 'quota.json')
    const quota = fs.existsSync(custom) ? JSON.parse(fs.readFileSync(custom, 'utf8'))
      : login.account === 'B' ? [19,44] : [37,61]
    const hold = path.join(root, 'hold')
    if (fs.existsSync(hold)) {
      fs.writeFileSync(path.join(root, 'holding'), '')
      const end = Date.now() + 16000
      try {
        while (fs.existsSync(hold) && Date.now() < end) await new Promise((resolve) => setTimeout(resolve, 90))
      } finally {
        fs.rmSync(path.join(root,'holding'),{force:true})
      }
    }
    return console.log(JSON.stringify({status:'SUCCESS',command:{name:'usage',data:{groups:[{
      name:'Gemini 3 Pro', buckets:[
        {id:'gemini-5h',name:'5h',window:'5h',remaining_fraction:(100-quota[0])/100,reset_time:new Date(Date.now()+14400000).toISOString()},
        {id:'gemini-weekly',name:'Weekly',window:'weekly',remaining_fraction:(100-quota[1])/100,reset_time:new Date(Date.now()+504000000).toISOString()}
      ]
    }]}}}))
  }
  if (has('--login', '--logout')) process.exitCode = 61
  else console.log('Fixture launch')
}
main().catch(() => { process.exitCode = 62 })
