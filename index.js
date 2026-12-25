import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

export const name = 'windows-c-drive-cleanup'
export const inject = ['skills']

const SKILL_FILE = fileURLToPath(new URL('./skill/SKILL.md', import.meta.url))
const SKILL_ROOT = fileURLToPath(new URL('./skill/', import.meta.url))
const raw = readFileSync(SKILL_FILE, 'utf8')
const match = /^---\r?\n([\s\S]*?)\r?\n---\r?\n([\s\S]*)$/.exec(raw)
if (!match) throw new Error('windows-c-drive-cleanup: SKILL.md is missing its frontmatter')
const descriptionMatch = /^description:\s*(.+)$/m.exec(match[1])
if (!descriptionMatch) throw new Error('windows-c-drive-cleanup: SKILL.md is missing its description')
const description = descriptionMatch[1].trim()
const readBoolean = (key, fallback) => {
  const value = new RegExp(`^${key}:\\s*(true|false)\\s*$`, 'mi').exec(match[1])
  return value ? value[1].toLowerCase() === 'true' : fallback
}
const disableModelInvocation = readBoolean('disable-model-invocation', false)
const userInvocable = readBoolean('user-invocable', true)

const skill = Object.freeze({
  name: 'windows-c-drive-cleanup',
  description,
  content: match[2].replace(/^\s*\r?\n/, ''),
  source: 'bundled',
  provider: 'windows-c-drive-cleanup',
  invocation: { modelInvocable: !disableModelInvocation, userInvocable },
  resourceBase: { kind: 'directory', path: SKILL_ROOT },
  path: SKILL_FILE,
})

/** Register the Windows C drive cleanup skill while this plugin is enabled. */
export function apply(ctx) {
  ctx.effect(() => ctx.skills.register(skill))
}
