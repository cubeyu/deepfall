import type { Context } from '@deepseek-ai/cordis'
import type { Agent } from '@deepseek-ai/dsh-agent'
import { copyFile, mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { existsSync, realpathSync } from 'node:fs'
import { homedir, release } from 'node:os'
import { join, relative, resolve, sep } from 'node:path'
import { win } from './win.ts'
import { lang, tr } from './lang.ts'

const data = win ? join(process.env.LOCALAPPDATA ?? '', 'Deepfall', 'Data') : join(homedir(), 'Library/Application Support/Deepfall')
const home = join(data, 'home')
const same = (a: string, b: string) => !relative(a, b)
// Never follow a redirected home, attachment parent, or export folder into somebody else's files.
function privateHome() {
  if (!process.env.DSH_HOME || !same(resolve(process.env.DSH_HOME), home) || !same(realpathSync(home), home)) return false
  for (const dir of [join(homedir(), '.dsh'), process.env.DAILY_DSH_HOME]) {
    if (!dir) continue
    const path = existsSync(dir) ? realpathSync(dir) : resolve(dir)
    if (same(path, home) || path.startsWith(home + sep) || home.startsWith(path + sep)) return false
  }
  return true
}
function local(path: string) {
  if (existsSync(path) && !same(realpathSync(path), path)) throw Error('Redirected directory')
  return path
}
export async function clearImages() {
  if (!privateHome()) return
  // v1 also holds non-image attachments under files and file-objects.
  const root = local(join(home, 'attachments/v1'))
  for (const dir of [join(root, 'objects'), join(root, 'tmp'), join(home, 'cache/attachments')]) {
    await rm(local(dir), { recursive: true, force: true, maxRetries: 3 })
  }
}

export async function saveRecord(ctx: Context, agent: Agent, from: Agent['session']['seq'], until: Agent['session']['seq'], version: string, effort: string) {
  if (!privateHome()) throw Error('Not the private home')
  const { formatSessionMarkdown, serializeSessionLog } = await ctx.get('loader')!.import('@deepseek-ai/dsh-session-log-export') as typeof import('@deepseek-ai/dsh-session-log-export')
  const { session } = agent, model = agent.model.current()
  const images = new Map<string, string>()
  const names = new Map<{ name?: string }, string>()
  const secrets = Object.keys(process.env).filter(k => /^(DEEPSEEK|DEEPFALL).*API_KEY$/.test(k)).map(k => process.env[k]).filter(Boolean)
  function clean(s: string) {
    for (const key of secrets) if (key) s = s.replaceAll(key, '[redacted]')
    return s.replace(/\b(sk-[\w-]{12,}|AIza[\w-]{35}|Bearer +[\w.+/=-]+)/gi, '[redacted]')
  }
  // A detached copy of this task only. Never modify the events or attachment names used by the next request.
  const events = JSON.parse(JSON.stringify(await session.readEvents(from, until)), (key, value) => {
    if (/^(api[_-]?key|authorization|access[_-]?token|refresh[_-]?token)$/i.test(key)) return '[redacted]'
    if (typeof value === 'string') return clean(value)
    if (value?.type === 'image' && value.attachment) {
      const ref = value.attachment, source = ctx.get('attachments')?.imageHostPath(ref)
      if (!source || !relative(join(home, 'attachments/v1'), realpathSync(source)).match(/^objects[/\\][a-f0-9]{2}[/\\][a-f0-9]{64}$/)) throw Error('Missing image')
      const ext = ref.mediaType === 'image/jpeg' ? 'jpg' : ref.mediaType === 'image/webp' ? 'webp' : ref.mediaType === 'image/gif' ? 'gif' : 'png'
      if (!images.has(source)) images.set(source, 'screen-' + (images.size + 1) + '.' + ext)
      names.set(ref, images.get(source)!)
    }
    return value
  }) as Awaited<ReturnType<typeof session.readEvents>>
  if (!events.length) return
  const raw = serializeSessionLog(session.header, events)
  // DSH renders tool output in code fences. Give each image an unambiguous name, then put its link outside the fence.
  for (const [ref, file] of names) ref.name = file
  let fence = ''
  const body = formatSessionMarkdown(events).split('\n').map(line => {
    const ticks = line.match(/^`{3,}/)?.[0]
    if (ticks) fence = fence ? ticks === fence ? '' : fence : ticks
    return line.replace(/\[Image: (screen-\d+\.\w+) \([^\]]+\)\]/g, (_, file) => {
      const link = '[' + file + '](截图/' + file + ')'
      return fence ? '\n' + fence + '\n\n' + link + '\n\n' + fence : link
    })
  }).join('\n')
  const warning = tr('里面有当时屏幕上的内容，给别人之前先看一遍')
  const info = [`Deepfall ${version}`, (win ? 'Windows ' : 'macOS (Darwin) ') + release(), model?.model, (lang() === 'en' ? 'Thinking ' : '思考档 ') + effort].join(' · ')
  const base = local(join(data, '没做好的'))
  await mkdir(base, { recursive: true, mode: 0o700 })
  const dir = await mkdtemp(join(base, new Date().toISOString().replaceAll(':', '-').slice(0, 19) + 'Z-'))
  try {
    await mkdir(join(dir, '截图'))
    for (const [path, file] of images) await copyFile(path, join(dir, '截图', file))
    await writeFile(join(dir, '原始记录.jsonl'), clean(raw))
    await writeFile(join(dir, '过程.md'), clean([warning, info, body].join('\n\n')))
    return dir
  } catch (e) {
    await rm(dir, { recursive: true, force: true })
    throw e
  }
}
