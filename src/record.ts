import type { Context } from '@deepseek-ai/cordis'
import type { Agent } from '@deepseek-ai/dsh-agent'
import { copyFile, mkdir, mkdtemp, readdir, rm, rmdir, unlink, writeFile } from 'node:fs/promises'
import { existsSync, realpathSync } from 'node:fs'
import { homedir, release } from 'node:os'
import { isAbsolute, join, relative, resolve, sep } from 'node:path'
import { loginHome } from './panel.ts'
import { win } from './win.ts'
import { lang, tr } from './lang.ts'

const data = win ? join(process.env.LOCALAPPDATA ?? '', 'Deepfall', 'Data') : join(homedir(), 'Library/Application Support/Deepfall')
const standard = join(data, 'home')
const exportsDir = join(data, '没做好的')
const home = resolve(process.env.DSH_HOME || '.')
const same = (a: string, b: string) => !relative(a, b)
const inside = (a: string, b: string) => {
  const path = relative(a, b)
  return !isAbsolute(path) && path !== '..' && !path.startsWith('..' + sep)
}
// Never follow a redirected home, attachment parent, or export folder into somebody else's files.
function privateHome(exporting = false) {
  if (!process.env.DSH_HOME || !same(realpathSync(home), home)) return false
  // A custom installation registered by the Mac installer is a read source only.
  if (!same(home, standard) && !(exporting && !win && same(home, loginHome()))) return false
  for (const dir of [join(data, 'cwd'), join(homedir(), '.dsh'), process.env.DAILY_DSH_HOME]) {
    if (!dir) continue
    const path = existsSync(dir) ? realpathSync(dir) : resolve(dir)
    if (inside(path, home) || inside(home, path) || exporting && (inside(path, exportsDir) || inside(exportsDir, path))) return false
  }
  return true
}
function local(path: string) {
  if (existsSync(path) && !same(realpathSync(path), path)) throw Error('Redirected directory')
  return path
}
// DSH's general sweep deletes every plain file in a session folder. Leave foreign files,
// redirected directories, and other live hosts alone, even during a restart.
async function clearSpills() {
  for (const root of await readdir(home, { withFileTypes: true })) {
    const match = /^deepfall-spill-([1-9]\d{0,9})-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.exec(root.name)
    if (!match || !root.isDirectory()) continue
    const pid = Number(match[1])
    if (pid !== process.pid) {
      try { process.kill(pid, 0); continue } catch (e) { if ((e as NodeJS.ErrnoException).code !== 'ESRCH') continue }
    }
    await prune(join(home, root.name), /^session-[a-f0-9]{12}$/, /^[a-f0-9]{12}-[\w.~-]+\.txt$/)
  }
}
// Shutdown also runs on uninstall. Remove generated leaves only, never a mixed tree.
async function prune(path: string, name: RegExp, ...children: RegExp[]) {
  if (!existsSync(path)) return
  for (const file of await readdir(local(path), { withFileTypes: true })) {
    if (!name.test(file.name)) continue
    const child = join(path, file.name)
    if (file.isDirectory() && children.length) await prune(child, children[0], ...children.slice(1))
    if (file.isFile() && !children.length) await unlink(child)
  }
  await rmdir(path).catch((e: NodeJS.ErrnoException) => {
    if (e.code !== 'ENOTEMPTY' && e.code !== 'ENOENT') throw e
  })
}
async function clearImages() {
  // v1 also holds non-image attachments under files and file-objects.
  const root = local(join(home, 'attachments/v1'))
  const shard = /^[a-f0-9]{2}$/, uuid = '[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}'
  await prune(join(root, 'objects'), shard, /^[a-f0-9]{64}$/)
  await prune(join(root, 'tmp'), new RegExp('^' + uuid + '$'))
  await prune(join(home, 'cache/attachments/request-images'), shard, new RegExp('^[a-f0-9]{64}(?:\\.' + uuid + '\\.tmp)?$'))
}
export async function clearTemporary() {
  if (!privateHome()) return
  // Wait for both, including on failure, before admitting another session.
  for (const result of await Promise.allSettled([clearSpills(), clearImages()])) {
    if (result.status === 'rejected') throw result.reason
  }
}

export async function saveRecord(ctx: Context, agent: Agent, from: Agent['session']['seq'], until: Agent['session']['seq'], version: string, effort: string) {
  if (!privateHome(true)) throw Error('Not the private home')
  local(data)
  const { formatSessionMarkdown, serializeSessionLog } = await ctx.get('loader')!.import('@deepseek-ai/dsh-session-log-export') as typeof import('@deepseek-ai/dsh-session-log-export')
  const { session } = agent, model = agent.model.current()
  const images = new Map<string, string>()
  const names = new Map<{ name?: string }, string>()
  const secrets = Object.keys(process.env).filter(k => /^(DEEPSEEK|DEEPFALL).*API_KEY$/.test(k)).map(k => process.env[k]).filter(Boolean)
  function clean(s: string) {
    for (const key of secrets) if (key) s = s.replaceAll(key.length >= 8 ? key :
      new RegExp('(?<![\\w])' + RegExp.escape(key) + '(?![\\w])', 'g'), '[redacted]')
    return s.replace(/\b(sk-[\w-]{12,}|AIza[\w-]{35}|Bearer +[\w.+/=-]+)/gi, '[redacted]')
  }
  // A detached copy of this task only. Never modify the events or attachment names used by the next request.
  const [header, events] = JSON.parse(JSON.stringify([session.header, await session.readEvents(from, until)]), (key, value) => {
    if (/^(api[_-]?key|authorization|access[_-]?token|refresh[_-]?token)$/i.test(key)) return '[redacted]'
    if (typeof value === 'string') return key === 'type' || key === 'kind' ? value : clean(value)
    if (value?.type === 'image' && value.attachment) {
      const ref = value.attachment, source = ctx.get('attachments')?.imageHostPath(ref)
      if (!source || !relative(join(home, 'attachments/v1'), realpathSync(source)).match(/^objects[/\\][a-f0-9]{2}[/\\][a-f0-9]{64}$/)) throw Error('Missing image')
      const ext = ref.mediaType === 'image/jpeg' ? 'jpg' : ref.mediaType === 'image/webp' ? 'webp' : ref.mediaType === 'image/gif' ? 'gif' : 'png'
      if (!images.has(source)) images.set(source, 'screen-' + (images.size + 1) + '.' + ext)
      names.set(ref, images.get(source)!)
    }
    return value
  }) as [typeof session.header, Awaited<ReturnType<typeof session.readEvents>>]
  if (!events.length) return
  const raw = serializeSessionLog(header, events)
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
  const base = local(exportsDir)
  await mkdir(base, { recursive: true, mode: 0o700 })
  const dir = await mkdtemp(join(base, new Date().toISOString().replaceAll(':', '-').slice(0, 19) + 'Z-'))
  try {
    await mkdir(join(dir, '截图'))
    for (const [path, file] of images) await copyFile(path, join(dir, '截图', file))
    await writeFile(join(dir, '原始记录.jsonl'), raw)
    await writeFile(join(dir, '过程.md'), clean([warning, info, body].join('\n\n')))
    return dir
  } catch (e) {
    await rm(dir, { recursive: true, force: true })
    throw e
  }
}
