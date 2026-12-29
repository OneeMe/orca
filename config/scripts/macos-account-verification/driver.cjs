const fs = require('node:fs')
const path = require('node:path')
const { createHash } = require('node:crypto')
const { execFileSync, spawnSync } = require('node:child_process')
const { _electron: electron } = require(path.join(process.cwd(), 'node_modules/playwright-core'))
const suite = process.argv[2]
const build = process.argv[3]
const hosted = process.env.RUNNER_TEMP
if (process.platform !== 'darwin' || process.env.GITHUB_ACTIONS !== 'true' ||
    process.env.FIXTURE_RUNNER_ENVIRONMENT !== 'github-hosted' || !hosted ||
    !['vault','launch'].includes(suite) || !['release','candidate'].includes(build)) {
  throw new Error('This driver requires a disposable hosted runner')
}
const root = fs.realpathSync(fs.mkdtempSync(path.join(hosted, 'account-check-')))
const home = path.join(root, 'home')
const data = path.join(root, 'data')
const project = path.join(root, 'project')
const bin = path.join(home, '.local', 'bin')
const fake = path.join(bin, 'agy')
const chain = path.join(root, 'fixture.keychain-db')
const vault = path.join(data, 'antigravity-accounts', 'vault')
const marker = path.join(home, '.gemini', 'antigravity-unified-session')
const callsFile = path.join(root, 'calls.jsonl')
const hold = path.join(root, 'hold')
const holding = path.join(root, 'holding')
const quota = path.join(root, 'quota.json')
const dialogCheck = path.join(root, 'window-count')
const drive = require(path.join(__dirname, 'suites.cjs'))
const fixturePassword = 'fixture'
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const safeError = (code) => Object.assign(new Error(code), { receiptCode: code })
function assert(ok, code) { if (!ok) throw safeError(code) }
function security(...args) {
  const result = spawnSync('/usr/bin/security', args, {stdio:'ignore',timeout:8000})
  assert(result.status === 0, 'security-' + args[0] + '-' + (result.status ?? 'unavailable'))
}
const digest = () => fs.existsSync(vault) ? createHash('sha256').update(fs.readFileSync(vault)).digest('hex') : null
const getCalls = () => fs.existsSync(callsFile)
  ? fs.readFileSync(callsFile,'utf8').trim().split('\n').filter(Boolean).flatMap((line) => {
      try { return [JSON.parse(line)] } catch { return [] }
    })
  : []
const email = (who) => who === 'A' ? 'alice@example.invalid' : 'bob@example.invalid'
function stageCredential(who, unified) {
  const claims = {iss:'https://accounts.google.com',sub:'fixture-'+who,email:email(who),email_verified:true}
  const value = JSON.stringify({
    id_token_email:email(who),id_token:'e30.'+Buffer.from(JSON.stringify(claims)).toString('base64url')+'.fixture',
    unified,auth_method:'consumer',token:{access_token:'fixture-'+who,refresh_token:'fixture-refresh-'+who,expiry:'2030-01-01T00:00:00Z'}
  })
  const encoded = 'go-keyring-base64:' + Buffer.from(value).toString('base64')
  const account = unified ? 'antigravity-unified' : 'antigravity'
  const input = 'add-generic-password -U -s "gemini" -a "' + account + '" -w ' + encoded + ' "' + chain + '"\n'
  const result = spawnSync('/usr/bin/security',['-i'],{input,encoding:'utf8',stdio:['pipe','ignore','ignore'],timeout:8000})
  assert(result.status === 0, 'seed-keychain-' + who + '-' + (result.status ?? result.error?.code ?? 'unavailable'))
  const verified = spawnSync('/usr/bin/security',['find-generic-password','-s','gemini','-a',account,'-w',chain],{
    encoding:'utf8',stdio:['ignore','pipe','ignore'],timeout:6000
  })
  assert(verified.status === 0 && verified.stdout.trim() === encoded,'seed-keychain-readback-' + who)
}
function seed(who) {
  if (who === 'B') fs.writeFileSync(marker,'',{mode:0o600})
  else fs.rmSync(marker,{force:true})
}
function captureDialogCount() {
  if (!fs.existsSync(dialogCheck)) return null
  const r = spawnSync(dialogCheck,{encoding:'utf8',timeout:3000,stdio:['ignore','pipe','ignore']})
  return r.status === 0 && /^\d+$/.test(r.stdout.trim()) ? Number(r.stdout.trim()) : null
}

let app
let page
async function start(checkEncryption = true) {
  app = await electron.launch({
    args: [process.cwd(), '-ApplePersistenceIgnoreState', 'YES'],
    env: {
      HOME:home, USERPROFILE:home, PATH:[bin,path.dirname(process.execPath),'/usr/bin','/bin','/usr/sbin','/sbin'].join(':'),
      SHELL:'/bin/bash',USER:process.env.USER ?? 'runner',LOGNAME:process.env.LOGNAME ?? 'runner',
      TMPDIR:path.join(root,'tmp'),XDG_CONFIG_HOME:path.join(root,'config'),XDG_CACHE_HOME:path.join(root,'cache'),
      CLAUDE_CONFIG_DIR:path.join(home,'.claude'),CODEX_HOME:path.join(home,'.codex'),
      ORCA_BACKGROUND_LAUNCH:'1', ORCA_DISABLE_MACOS_LOGIN_SHELL:'1',
      ORCA_E2E_HOME_DIR:home,ORCA_E2E_USER_DATA_DIR:data,ORCA_E2E_HEADLESS:'1',NODE_ENV:'development'
    },
    timeout:45000
  })
  page = await app.firstWindow({timeout:35000})
  page.setDefaultTimeout(7000)
  await page.setViewportSize({width:1440,height:900})
  const checked = await app.evaluate(async ({ app, safeStorage }, expected) => {
    const fs = process.getBuiltinModule('node:fs')
    const agent = fs.realpathSync(expected.fake)
    return {
      home:fs.realpathSync(app.getPath('home')) === expected.home,
      data:fs.realpathSync(app.getPath('userData')) === expected.data,
      agent:agent === expected.fake,
      encryption:expected.checkEncryption ? safeStorage.isEncryptionAvailable() : null
    }
  },{home,data,fake,checkEncryption})
  assert(checked.home && checked.data && checked.agent,'electron-isolation')
  await page.waitForFunction(() => Boolean(window.api?.rateLimits?.refreshAntigravity),null,{timeout:13000})
  const later = page.getByText('Set up later',{exact:true}).first()
  if (await later.isVisible()) await later.click()
  return checked
}
async function stop() {
  if (!app) return
  const running = app
  let child
  try { child = running.process() } catch {}
  app = null
  page = null
  await Promise.race([running.close().catch(()=>{}), wait(7000)])
  if (child?.exitCode === null && child.signalCode === null) child.kill('SIGTERM')
}
async function rpc(method,params) {
  const answer = await page.evaluate((request) => window.api.runtime.call(request), {method,params})
  if (!answer.ok) {
    const message=String(answer.error?.message ?? '')
    const detail=/keychain.*(?:read|access|decode|update|denied|unanswered)/i.test(message) ? ':keychain-access'
      : /sign in with agy/i.test(message) ? ':fixture-login-not-read'
        : /snapshot|vault|safe storage/i.test(message) ? ':saved-vault'
          : /not enabled|disabled/i.test(message) ? ':disabled' : ''
    throw safeError(method + ':' + String(answer.error?.code ?? 'rejected').replace(/[^a-z_]/gi,'') + detail)
  }
  return answer.result
}
async function refresh() {
  return await page.evaluate(async () => (await window.api.rateLimits.refreshAntigravity()).antigravity)
}
const view = (usage) => usage ? {
  status:usage.status, session:usage.session?.usedPercent ?? null, weekly:usage.weekly?.usedPercent ?? null,
  email:usage.usageMetadata?.account?.email ?? null, anonymous:usage.usageMetadata?.unverifiableOwner === true,
  code:usage.errorCode ?? null, locked:/lock/i.test(usage.error ?? ''), unconfirmed:/confirm/i.test(usage.error ?? '')
} : null
async function state() {
  const value = await page.evaluate(async () => {
    const rate = await window.api.rateLimits.get()
    const history = await window.api.rateLimits.getReadings()
    return {usage:rate.antigravity, accounts:(rate.antigravityAccounts ?? []).map((record) => ({
      email:record.email,active:record.active,quota:[record.rateLimits?.session?.usedPercent ?? null,record.rateLimits?.weekly?.usedPercent ?? null]
    })), history:Object.entries(history.series).filter(([key])=>key.includes('|antigravity|')).map(([key,series]) => ({
      windowMinutes:series.windowMinutes, account:key.split('|')[2] === 'default' ? 'default' : 'saved',
      points:series.points.map(point=>point[1])
    }))}
  })
  return {...value,usage:view(value.usage)}
}

function publicView(text) {
  return {
    visible:Boolean(text), Alice:/alice@example\.invalid/.test(text), Bob:/bob@example\.invalid/.test(text),
    percent:[...new Set(text.match(/\b\d{1,3}%/g) ?? [])],
    locked:/keyring is locked|keychain.+lock/i.test(text), unreadable:/couldn.t load agy|could not be read|decryption/i.test(text),
    unconfirmed:/could not confirm/i.test(text), refreshFailed:/refresh failed/i.test(text)
  }
}
async function usageMenu() {
  const back = page.getByRole('button',{name:'Back to app',exact:true}).first()
  if (await back.isVisible()) await back.click()
  await page.keyboard.press('Escape')
  await page.getByRole('button',{name:'Usage',exact:true}).click()
  const pop = page.locator('[data-radix-popper-content-wrapper]').first()
  await pop.locator('[data-usage-roster-body][aria-busy=true]').waitFor({state:'hidden',timeout:2200}).catch(()=>{})
  const roster = await pop.innerText()
  const item = pop.getByRole('menuitem',{name:/Antigravity/}).first()
  const expandable = await item.getAttribute('aria-haspopup',{timeout:900}).catch(()=>null)
  let detail = ''
  if (expandable === 'menu') {
    await item.press('ArrowRight')
    await wait(550)
    detail = await page.locator('[data-radix-popper-content-wrapper]').evaluateAll((nodes)=>nodes.slice(1).map((node)=>node.innerText).join('\n'))
    await page.keyboard.press('Escape')
  }
  await page.keyboard.press('Escape')
  return {roster:publicView(roster),detail:publicView(detail)}
}
async function settings() {
  const desc = page.getByText(/Chats and agy share Google accounts|Uses agy.s own saved accounts/).first()
  if (!await desc.isVisible()) {
    await page.keyboard.press('Escape')
    await page.getByRole('button',{name:'Usage',exact:true}).click()
    await page.getByRole('menuitem',{name:/Manage Accounts/}).first().click()
    await wait(500)
    if (!await desc.isVisible()) await page.getByText('Antigravity',{exact:true}).first().click()
  }
  await desc.waitFor({state:'visible'})
  return publicView(await page.evaluate(() => {
    const text = document.body.innerText
    const start = text.search(/Chats and agy share Google accounts|Uses agy.s own saved accounts/)
    return start >= 0 ? text.slice(start,start+1700).split('More providers')[0] : ''
  }))
}
async function attempt(operation) {
  try { return await operation() }
  catch (error) { return { blocked: error.receiptCode ?? (error.name === 'TimeoutError' ? 'renderer-timeout' : 'driver-operation-failed') } }
}
async function record(name, operation) {
  const value = await attempt(operation)
  console.log('MAC_RECEIPT ' + JSON.stringify({suite,build,name,...value}))
  return value
}
async function startup() {
  fs.mkdirSync(bin,{recursive:true,mode:0o700})
  for (const dir of [data,project,path.dirname(marker),path.join(root,'tmp')]) fs.mkdirSync(dir,{recursive:true,mode:0o700})
  for (const location of ['/usr/bin/agy','/usr/local/bin/agy','/opt/homebrew/bin/agy',
    path.join(process.env.HOME,'.local/bin/agy'),path.join(process.env.HOME,'.local/share/mise/shims/agy')]) {
    assert(!fs.existsSync(location), 'unexpected-agent-binary')
  }
  const resolution = spawnSync('/bin/sh',['-c','command -v agy'],{timeout:2000,stdio:'ignore'})
  assert(resolution.status === 1,'unexpected-agent-resolution')
  fs.copyFileSync(path.join(__dirname,'fake.cjs'),path.join(root,'fake.cjs'))
  fs.writeFileSync(path.join(root,'launcher.c'), `#include <unistd.h>
#include <stdlib.h>
int main(int argc,char **argv) {
  char **args=calloc((size_t)argc+2,sizeof(char*));
  if(!args) return 126;
  args[0]=${JSON.stringify(process.execPath)};
  args[1]=${JSON.stringify(path.join(root,'fake.cjs'))};
  for(int i=1;i<argc;i++) args[i+1]=argv[i];
  execv(args[0],args);
  return 127;
}
`)
  execFileSync('/usr/bin/clang',[path.join(root,'launcher.c'),'-o',fake],{stdio:'ignore',timeout:30000})
  assert(fs.realpathSync(fake) === fake,'fake-path')
  if (suite === 'launch') fs.writeFileSync(path.join(root,'imitate-legacy'),'')
  if (suite === 'vault') {
    spawnSync('/usr/bin/swiftc',[path.join(__dirname,'windows.swift'),'-o',dialogCheck],{stdio:'ignore',timeout:45000})
  }
  security('create-keychain','-p',fixturePassword,chain)
  security('unlock-keychain','-p',fixturePassword,chain)
  security('default-keychain','-s',chain)
  security('list-keychains','-s',chain)
  for (const name of ['Orca Dev','Orca','Electron','Chromium']) {
    security('add-generic-password','-U','-A','-s',name+' Safe Storage','-a',name,'-w','fixture-safe-storage',chain)
  }
  stageCredential('A',false)
  stageCredential('B',true)
  seed('A')
  fs.writeFileSync(path.join(data,'orca-data.json'),JSON.stringify({
    settings:{agentCliUpdateMode:'off',checkAgentCliUpdates:false,agentCmdOverrides:{antigravity:fake},telemetry:{optedIn:false,installId:'00000000-0000-4000-8000-000000000000',existedBeforeTelemetryRelease:false}},
    onboarding:{flowVersion:4,closedAt:1,outcome:'completed',lastCompletedStep:5},
    ui:{usagePercentageDisplayChangeNoticeDismissed:true,sidebarSectionsIntro:'dismissed'}
  }),{mode:0o600})
  execFileSync('/usr/bin/git',['init','-q',project],{stdio:'ignore',timeout:8000})
  execFileSync('/usr/bin/git',['-C',project,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid',
    'commit','--allow-empty','-qm','Initialize fixture'],{stdio:'ignore',timeout:8000})
  return {fake:'verified',keychain:'temporary default',syntheticSlots:2}
}

async function main() {
  try {
    const ready = await record('setup',startup)
    if (ready.blocked) return
    await drive[suite]({
      assert,safeError,record,attempt,start,stop,rpc,refresh,state,view,settings,usageMenu,seed,security,digest,getCalls,captureDialogCount,
      wait,root,home,data,project,chain,vault,hold,holding,quota,fixturePassword,email,
      page:()=>page
    })
  } finally {
    await stop()
    spawnSync('/usr/bin/security',['delete-keychain',chain],{stdio:'ignore',timeout:8000})
  }
}
main().catch((error)=>console.log('MAC_RECEIPT '+JSON.stringify({
  suite,build,name:'driver',blocked:error.receiptCode ?? (error.name === 'TimeoutError' ? 'timeout' : 'driver-operation-failed')
})))
