import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'

// Packaged Linux: the AppImage's daemon is copied to a stable path that the
// systemd unit runs. The copy must never replace a newer daemon.
let homeDir: string
let appVersion = '1.0.0'
let stagedVersion: string | null = null

vi.mock('electron', () => ({
  app: { isPackaged: true, getVersion: () => appVersion }
}))

vi.mock('node:os', async (importOriginal) => {
  const original = await importOriginal<typeof import('node:os')>()
  return { ...original, default: { ...original, homedir: () => homeDir } }
})

vi.mock('../stdiod/daemonVersion', async (importOriginal) => {
  const original = await importOriginal<typeof import('../stdiod/daemonVersion')>()
  return { ...original, readDaemonVersionSync: () => stagedVersion }
})

import { stageStdiodBinary } from '../runtime/stdiodBinary'

describe('stageStdiodBinary on packaged Linux', () => {
  const realPlatform = process.platform
  const realResources = process.resourcesPath
  let staged: string

  beforeEach(() => {
    homeDir = mkdtempSync(join(tmpdir(), 'sg-stdiod-stage-'))
    const resources = join(homeDir, 'resources')
    mkdirSync(join(resources, 'bin'), { recursive: true })
    writeFileSync(join(resources, 'bin', 'sealgate-stdiod'), 'bundled')
    Object.defineProperty(process, 'resourcesPath', { value: resources, configurable: true })
    Object.defineProperty(process, 'platform', { value: 'linux' })
    staged = join(homeDir, '.local', 'share', 'sealgate', 'bin', 'sealgate-stdiod')
    appVersion = '1.0.0'
    stagedVersion = null
  })
  afterEach(() => {
    Object.defineProperty(process, 'platform', { value: realPlatform })
    Object.defineProperty(process, 'resourcesPath', { value: realResources, configurable: true })
    rmSync(homeDir, { recursive: true, force: true })
  })

  function stageExisting(contents: string): void {
    mkdirSync(join(staged, '..'), { recursive: true })
    writeFileSync(staged, contents)
  }

  it('copies the bundled daemon when none is staged', () => {
    expect(stageStdiodBinary()).toBe(staged)
    expect(readFileSync(staged, 'utf8')).toBe('bundled')
  })

  it('replaces an older staged daemon', () => {
    stageExisting('older')
    stagedVersion = '0.9.0'
    stageStdiodBinary()
    expect(readFileSync(staged, 'utf8')).toBe('bundled')
  })

  it('replaces a staged daemon that does not report a version', () => {
    stageExisting('broken')
    stageStdiodBinary()
    expect(readFileSync(staged, 'utf8')).toBe('bundled')
  })

  it('keeps a newer staged daemon', () => {
    stageExisting('newer')
    stagedVersion = '1.1.0'
    stageStdiodBinary()
    expect(readFileSync(staged, 'utf8')).toBe('newer')
  })
})
