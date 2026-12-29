const fs = require('node:fs')
const path = require('node:path')
const host = {runtime:'host'}
const knownUsage = (row) => row && row.status === 'ok' && Number.isFinite(row.session) && Number.isFinite(row.weekly)

async function saved(ctx, who, unified) {
  ctx.seed(who,unified)
  const value = await ctx.rpc('accounts.antigravityAddCurrent',host)
  ctx.assert(value.accounts?.some((account)=>account.email===ctx.email(who)), 'save-'+who+'-missing')
  return value.accounts
}

async function switchTo(ctx, who, accounts) {
  const selected = accounts.find((account)=>account.email===ctx.email(who))
  ctx.assert(selected,'saved-account-missing')
  const result = await ctx.rpc('accounts.antigravitySelect',{target:host,accountId:selected.id,runningSessions:'keep'})
  return {selected:result.selectedAccountId===selected.id,active:result.activeAccountId===selected.id}
}

async function showState(ctx) {
  return {
    usageMenu:await ctx.attempt(ctx.usageMenu),
    settings:await ctx.attempt(ctx.settings),
    state:await ctx.attempt(ctx.state)
  }
}

async function vault(ctx) {
  const c = ctx
  let one
  let both
  const prepare = await c.record('prepare-saved-accounts', async () => {
    const boot = await c.start()
    c.assert(boot.encryption,'safe-storage-unavailable')
    await saved(c,'A',false)
    c.assert(fs.existsSync(c.vault),'vault-not-created')
    one = fs.readFileSync(c.vault)
    await saved(c,'B',false)
    both = fs.readFileSync(c.vault)
    const current = await c.rpc('accounts.antigravityList',host)
    c.assert(current.accounts?.length===2,'two-saved-accounts-unavailable')
    return {encryption:true, saved:current.accounts.map((a)=>a.email)}
  })
  await c.stop()

  const run = async (name, operation) => {
    const outcome = await c.record(name,async()=>{
      if (!one || !both) throw c.safeError(prepare.blocked ?? 'saved-vault-unavailable')
      return await operation()
    })
    await c.stop()
    fs.rmSync(c.hold,{force:true})
    fs.rmSync(c.holding,{force:true})
    fs.rmSync(c.quota,{force:true})
    return outcome
  }
  const restore = (bytes) => fs.writeFileSync(c.vault,bytes,{mode:0o600})
  const corrupt = () => {
    const bytes = Buffer.from(one)
    bytes[Math.min(10,bytes.length-1)] ^= 255
    restore(bytes)
  }
  const quota = (a,b) => fs.writeFileSync(c.quota,JSON.stringify([a,b]))
  const counts = (offset) => {
    const portion = c.getCalls().slice(offset)
    return Object.fromEntries(['usage','version','help','acp','terminal','other'].map(k=>[k,portion.filter(row=>row.kind===k).length]))
  }
  const started = () => c.getCalls().length
  const read = () => c.attempt(async()=>c.view(await c.refresh()))

  await run('broken-at-start',async()=>{
    c.seed('A')
    corrupt()
    quota(42,73)
    const before=c.digest()
    const offset=started()
    await c.start()
    const reading=await read()
    return {reading,...await showState(c),before,after:c.digest(),calls:counts(offset)}
  })

  await run('broken-after-load',async()=>{
    c.seed('A')
    restore(one)
    await c.start()
    const before = await read()
    const listed = await c.rpc('accounts.antigravityList',host)
    c.assert(listed.accounts?.some((account)=>account.email===c.email('A')),'saved-account-was-not-loaded')
    c.assert(knownUsage(before),'named-usage-was-not-loaded')
    const offset=started()
    corrupt()
    quota(42,73)
    const corruptHash=c.digest()
    const reading=await read()
    return {previous:before,reading,...await showState(c),before:corruptHash,after:c.digest(),calls:counts(offset)}
  })

  await run('repair-during-usage',async()=>{
    c.seed('A')
    corrupt()
    quota(42,73)
    fs.writeFileSync(c.hold,'')
    const before=c.digest()
    const offset=started()
    await c.start()
    const pending=read()
    const until = Date.now()+7200
    while (!fs.existsSync(c.holding) && Date.now()<until) await c.wait(100)
    const held=fs.existsSync(c.holding)
    restore(one)
    const listed=await c.attempt(()=>c.rpc('accounts.antigravityList',{...host,usageMenu:true}))
    fs.rmSync(c.hold,{force:true})
    const reading=await pending
    return {held,reloaded:(listed.accounts ?? []).map((account)=>account.email),reloadBlocked:listed.blocked,
      reading,...await showState(c),before,after:c.digest(),calls:counts(offset)}
  })

  await run('locked-then-unlocked',async()=>{
    c.seed('A')
    restore(one)
    const before=c.digest()
    const offset=started()
    let maxVisible=0
    let samples=0
    const watch=()=>{
      const value=c.captureDialogCount()
      if (value!==null) { maxVisible=Math.max(maxVisible,value); samples++ }
    }
    c.security('lock-keychain',c.chain)
    const watcher=setInterval(watch,350)
    const locked=[]
    let boot
    try {
      watch()
      boot=await c.attempt(()=>c.start(false))
      if (!boot.blocked) for (let i=0;i<2;i++) locked.push(await read())
    } finally {
      clearInterval(watcher)
      watch()
      c.security('unlock-keychain','-p',c.fixturePassword,c.chain)
    }
    const lockCalls=counts(offset)
    if (boot.blocked) await c.stop()
    if (boot.blocked) await c.start()
    const afterUnlock=await read()
    return {boot,locked,lockCalls,dialogSamples:samples,visibleDialogWindows:samples?maxVisible:null,
      afterUnlock,...await showState(c),before,after:c.digest(),calls:counts(offset)}
  })

  await run('healthy-manual-switch',async()=>{
    c.seed('B')
    restore(both)
    const offset=started()
    const before=c.digest()
    await c.start()
    const bob=await read()
    const bobView=await showState(c)
    const switchButton=c.page().getByRole('button',{name:/Switch.*alice@example[.]invalid/}).first()
    await switchButton.click()
    await c.wait(900)
    const alice=await read()
    return {bob,bobView,alice,aliceView:await showState(c),before,after:c.digest(),calls:counts(offset)}
  })
}

async function launch(c) {
  const boot=await c.record('start-app',c.start)
  if (boot.blocked) return
  const fixture=await c.record('prepare-saved-accounts',async()=>{
    await saved(c,'A',false)
    const accounts=await saved(c,'B',true)
    c.assert(accounts.length===2,'two-saved-accounts-unavailable')
    const added=await c.rpc('repo.add',{path:c.project,kind:'git',displayName:'Fixture Project'})
    c.assert(added.repo,'fixture-project-not-added')
    return {names:accounts.map((a)=>a.email)}
  })
  if (fixture.blocked) return
  const {accounts}=await c.rpc('accounts.antigravityList',host)
  const list=await c.rpc('worktree.list',{})
  const row=list.worktrees.find((item)=>item.path===c.project || item.git?.path===c.project || item.displayName==='Fixture Project')
  c.assert(row,'fixture-worktree-missing')
  const worktree=row.id
  const projectId=row.projectId
  const findCall=async(offset,kind)=>{
    const until=Date.now()+5800
    while(Date.now()<until){
      const seen=c.getCalls().slice(offset).find((call)=>call.kind===kind)
      if(seen) return seen
      await c.wait(120)
    }
    return null
  }
  const runSurface=(name,fn)=>c.attempt(async()=>{
    const offset=c.getCalls().length
    const outcome=await fn()
    return {call:await findCall(offset,name==='chat'||name==='bot'?'acp':name),...(name==='usage'?{reading:outcome}:{})}
  })
  const agents = async (label,who,includeUsage) => {
    const selected=await c.attempt(()=>switchTo(c,who,accounts))
    const out={requested:who,selection:selected}
    if (selected.blocked || !selected.selected || !selected.active) return out
    await c.wait(1150)
    if(includeUsage) out.usage=await runSurface('usage',async()=>c.view(await c.refresh()))
    for(const surface of ['terminal','chat']) {
      out[surface]=await runSurface(surface,()=>c.rpc('agent.launch',{
        agent:'antigravity',surface,target:{kind:'existing',worktree},prompt:{text:'Fixture request',delivery:'submit'}
      }))
    }
    out.bot=await runSurface('bot',()=>c.rpc('bots.create',{name:'Fixture '+label,agent:'antigravity',projectId}))
    return out
  }
  for(const [label,who] of [['first-A','A'],['B','B'],['return-A','A']]) {
    await c.record(label,()=>agents(label,who,true))
  }
  await c.record('project-zero',async()=>{
    await c.rpc('project.update',{projectId,updates:{config:{envVars:{AGY_UNIFIED_LOGIN:'0'}}}})
    return await agents('Project override','B',false)
  })
  await c.record('account-setting-zero',async()=>{
    await c.rpc('project.update',{projectId,updates:{config:{envVars:{}}}})
    await c.page().evaluate(()=>window.api.settings.set({agentDefaultEnv:{antigravity:{AGY_UNIFIED_LOGIN:'0'}}}))
    return await agents('Account override','B',true)
  })
}
module.exports={vault,launch}
