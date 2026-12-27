import type { Known } from './blocklist.ts'
import { openApp, program } from './desktop.ts'
import { tr } from './lang.ts'

// Like Freefall instant, match the entire request or leave it to the planner.
// Quoted text and the lines below a header are data, never command syntax.
export type Instant = {
  name: string
  args: Record<string, unknown>
  summary?: string
}

function desktop(command: string, quoted: string[], appId: (name: string) => string | undefined): Instant | undefined {
  const open = command.match(/^(?:打开|切换到)\s*(.+)$/u) ?? command.match(/^(?:open|switch to)\s+(?:the\s+)?(.+?)(?:\s+app)?$/iu)
  const target = open?.[1]
  const app = target === '\0' ? quoted.shift() : target
  if (!app || !/^[\p{L}\d][\p{L}\d &+.-]{0,59}$/u.test(app) || quoted.length) return
  if (target !== '\0' && /[并再或和的把将后]|打开|切换|点击|关闭|输入|文件|网页|窗口|\b(?:and|then|or|after)\b|\./iu.test(app)) return
  // Only a name that is one known app: "打开备忘录写一条买牛奶" is a task for the planner, not an app name.
  const id = appId(app)
  if (!id) return
  return { name: program, args: { code: openApp(id), description: tr('打开并核对应用窗口') }, summary: tr('已打开或切换到{应用}。', { 应用: app }) }
}

// The one installed or running app a name stands for: an exact name or id, else the one
// name ending in it ("Chrome" → "Google Chrome"), as openApp picks.
export function knownId(apps: readonly Known[], name: string): string | undefined {
  const q = name.toLowerCase()
  const ids = (hit: (n: string) => boolean) => [...new Set(apps.filter(k => [k.id, k.name, ...k.aliases].some(n => hit(n.toLowerCase()))).map(k => k.id))]
  const exact = ids(n => n === q), found = exact.length ? exact : ids(n => n.endsWith(' ' + q))
  return found.length === 1 ? found[0] : undefined
}

const quotes = /「([^「」]+)」|“([^“”]+)”|"([^"]+)"/gu

// appId resolves the app an open request names; unresolved, the request goes to the planner untouched.
export function instant(text: string, appId: (name: string) => string | undefined): Instant | undefined {
  if (/[\u0000-\u0009\u000b\u000c\u000e-\u001f\u007f]/u.test(text)) return
  const [header, ...body] = text.replace(/\r?\n$/u, '').split(/\r\n?|\n/u)
  const quoted: string[] = []
  const command = header.trim().replace(/^(?:请|帮我|please\s)\s*/iu, '').replace(/。$|(?<=^[a-z].*)[.!]$/iu, '')
    .replace(quotes, (_, a, b, c) => { quoted.push(a ?? b ?? c); return '\0' })
  if (body.length) return
  return desktop(command, quoted, appId)
}
