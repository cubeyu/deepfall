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

// No office engine and no Apple services: reading, PowerShell in the
// foreground and the web. cua_run_code is added by DSH.
export const winOpen = new Set(['read', 'pwsh', 'web_search', 'web_fetch', 'read_image'])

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
export const winPick = (used: string[] = []) => String.raw`
  // Windows: read back through the very object the program selected; never select again.
  const app = globalThis.dfApps?.[appHandle]
  if (!app) return
  if (!(await app.getWindows().then(() => true, () => false))) return inspect("目标应用的窗口读不到了，可能已经退出；这一步的结果未核实，不要重放。")
  // DSH reads no whole app here, and lists windows by id, not front to back: once a window is gone, the one this task used
  // last is read, else the only one left on screen, else none is guessed. An empty one is left to its screenshot.
  const whole = false, rest = all => {
    const on = all.filter(w => w.isOnScreen).map(w => w.windowId), id = ${JSON.stringify(used)}.find(w => on.includes(w)) ?? (on.length === 1 ? on[0] : undefined)
    if (!id) throw Error("no window to read")
    return app.getWindow(id)
  }
`
