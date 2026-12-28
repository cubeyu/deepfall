// Windows-only pieces. Every caller picks them behind `win`, so the Mac
// strings, tools and pipes stay byte for byte where they are.
import { join } from 'node:path'

export const win = process.platform === 'win32'
// %LOCALAPPDATA%\Deepfall\Data, named by the panel: outside Velopack's install
// root, so an upgrade or reinstall keeps the key, notebook and block list.
export const dataDir = () => process.env.DEEPFALL_DATA || join(process.env.LOCALAPPDATA || '.', 'Deepfall', 'Data')
// The panel and the host agree on this one folder for recordings.
export const voiceDir = () => join(dataDir(), 'tmp-voice')
export const winCwd = () => join(dataDir(), 'cwd')

// No office engine and no Apple services: reading, editing, PowerShell in the
// foreground and the web. cua_run_code is added by DSH.
export const winOpen = new Set(['read', 'edit', 'pwsh', 'web_search', 'web_fetch', 'read_image'])

// PowerShell routes around the app gate: COM or SendKeys scripting, starting an
// app, and ending any process (always refused on Windows).
export const winScripting = /-ComObject\b|\bSendKeys\b|\bw?script(?:\.exe)?\s|\bcscript\b/iu
export const winLaunching = /\b(?:Start-Process|saps|Invoke-Item|ii|explorer(?:\.exe)?)\b|\bstart\s+["'(]|\bcmd(?:\.exe)?\s+\/c\s+start\b/iu
export const winKilling = /(?:^|[;&|(\n`\s])(?:Stop-Process|spps|taskkill(?:\.exe)?|kill)\b/iu

// DSH's Windows helper lists no pids and gives every getApp a new handle, so
// re-selecting can never match the program's handle, and selecting a quit app
// by id starts it again. Keep each selected app object, by handle, in the
// program's own globals for the read after an action.
export const winHelpers = String.raw`
{
  const select = cua.getApp
  cua.getApp = async (...args) => {
    const app = await select(...args), get = app.getWindow
    app.getWindow = async id => {
      const w = await get(id), invoke = w.invoke
      w.invoke = async element => {
        const result = await invoke(element), expand = "ExpandCollapse.Expand"
        return result.dispatched === false && (await w.listActions(element)).includes(expand)
          ? w.performAction(element, expand) : result
      }
      return w
    }
    return (globalThis.dfApps ??= {})[app.appHandle] = app
  }
}
`
export const winRowId = /^( *- )\[-?\d+(?:\/-?\d+)*\] /gm
export const winPick = (used: string[] = []) => String.raw`
  // Windows: read back through the very object the program selected; never select again.
  const app = globalThis.dfApps?.[appHandle]
  if (!app) return
  const cache = globalThis.dfKnown ??= {}, known = listed ?? cache[appHandle]
  const seen = new Map(), plain = text => text.replace(${winRowId}, "$1")
  const title = w => "新窗口 " + w.windowId + "「" + w.title.slice(0, 60) + "」"
  const baselines = new Map()
  let added, stop, closed, current
  const look = async id => {
    const view = JSON.parse(await dfRead(await app.getWindow(id), { maxElements: 400 }))
    if (view.before) baselines.set(id, view.before)
    view.id = id
    view.text = plain(view.tree)
    return view
  }
  const observe = async retry => {
    const all = await app.getWindows().catch(() => null)
    if (!all) return stop = "目标应用的窗口读不到了，可能已经退出；这一步的结果未核实，不要重放。"
    const wins = all.filter(w => w.isOnScreen && w.onCurrentSpace !== false)
    const on = cache[appHandle] = wins.map(w => w.windowId)
    const fresh = wins.filter(w => known && !known.includes(w.windowId) && w.windowId !== windowId && w.bounds.width >= 32 && w.bounds.height >= 16)
    for (const w of fresh) seen.set(w.windowId, w.title.slice(0, 60))
    closed = windowId && !all.some(w => w.windowId === windowId)
    const original = closed ? ${JSON.stringify(used)}.find(id => on.includes(id)) ?? (on.length === 1 ? on[0] : undefined) : windowId
    let probe, view
    if (fresh.length > 1) {
      probe = fresh.find(w => w.windowId === added?.windowId)?.windowId ?? original
      if (probe) view = await look(probe).catch(() => undefined)
      added = fresh.find(w => w.windowId === view?.focus)
      if (!added) return stop = fresh.map(title).join("\n")
    } else added = fresh[0]
    const id = added?.windowId ?? original
    if (!id) throw Error("no window to read")
    const last = current
    try { current = id === probe ? view : await look(id) } catch (e) {
      if (retry && !(await app.getWindows()).some(w => w.windowId === id)) return observe(false)
      throw e
    }
    return failed || current.id === last?.id && current.text === last.text
  }
  const settled = await dfSettle(() => observe(true), cap)
  if (stop) return inspect(stop)
  const { tree, text, cut, partial, focus } = current
  const before = baselines.get(current.id), original = !added && !closed
  const same = text === before?.text
  const gone = [...seen].filter(([id]) => !cache[appHandle].includes(id))
  const moved = original && focus && focus !== windowId ? "焦点现在在窗口 " + focus + "。" : ""
  let info = added ? title(added) + "：\n" : closed ? "刚才的窗口已关闭，以下是这个软件现在的窗口：\n" : ""
  for (const [, name] of gone) info += "刚才弹出过「" + name + "」，现已关闭。\n"
  if (!settled && !failed) info += "画面在 " + cap + " 毫秒内一直在变，以下是最新状态：\n"
  if (before?.partial) info += "动作前没有读全。\n"
  if (partial) info += cut ? "读取已按节点上限截断。\n" : "本次有控件没读全。\n"
  if (!failed && original && windowId && pixel && (pixel > 1 || same)) try {
    const shot = await (await app.getWindow(windowId)).getScreenshot()
    inspect(note + info + moved)
    return inspect(shot)
  } catch {}
  if (!failed && same && !info) {
    if (moved) return inspect("原窗口的控件树未变化。" + moved)
    return inspect(read ? "程序读取之后画面没有再变化。" : "画面未变化：动作后控件树与动作前相同。")
  }
  if (moved) info += moved + "\n"
  let changes = ""
  if (before && settled && !same) {
    const lines = t => t.split("\n").filter(l => l.trim() && !dfSecret.test(l))
    const old = lines(before.text), fresh = lines(tree)
    const extra = (rows, base) => {
      const counts = new Map()
      for (const line of base) counts.set(line, (counts.get(line) || 0) + 1)
      return rows.filter(row => {
        const line = plain(row), n = counts.get(line)
        if (!n) return true
        counts.set(line, n - 1)
      }).join("\n")
    }
    const excerpt = (row, other, max) => {
      if (row.length <= max || row.includes("\n")) return row
      const a = plain(row), b = plain(other), id = row.match(${winRowId})?.[0] ?? ""
      let i = 0
      while (i < a.length && a[i] === b[i]) i++
      const width = max - id.length - 2
      const start = Math.max(id.length, Math.min(row.length - width, row.length - a.length + i - 100))
      return id + "…" + row.slice(start, start + width) + "…"
    }
    const next = extra(fresh, old), prior = extra(old, fresh.map(plain))
    const plus = excerpt(next, prior, 1500)
    if (plus.length <= 1500) {
      if (plus) changes += "变化的部分：\n" + plus + "\n"
      const minus = partial ? "" : excerpt(prior, next, 400)
      if (minus) changes += "已消失：\n" + (minus.length > 400 ? minus.slice(0, 399) + "…" : minus) + "\n"
    }
  }
  const prefix = info + changes
  inspect((prefix + dfBrief(tree, [], limit - prefix.length)).slice(0, limit))`
