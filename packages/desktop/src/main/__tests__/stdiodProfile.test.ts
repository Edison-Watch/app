// The app finds its stdiod profile by the backend URL in each profile's
// config.toml, so another installer's profile (the Beeper setup's) is never
// mistaken for the app's, and the tray reads the right state.json.

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

let home = ''
let apiBaseUrl: string | null = 'https://dashboard.sealgate.ai'

vi.mock('node:os', async (importOriginal) => {
  const actual = await importOriginal<typeof import('node:os')>()
  return { ...actual, default: { ...actual, homedir: () => home }, homedir: () => home }
})
vi.mock('../infra/setupConfig', () => ({ getApiBaseUrl: () => apiBaseUrl }))

const {
  backendOrigin,
  desktopProfileArgs,
  findProfileForBackend,
  hasDesktopInstallRecord,
  isDesktopProfileTurnedOff,
  parseBackendUrl
} = await import('../stdiod/profile')
const { getStateFilePath } = await import('../stdiod/state')

function profile(name: string, backend: string): void {
  const dir = path.join(home, '.config', 'sealgate-stdiod', 'profiles', name)
  mkdirSync(dir, { recursive: true })
  writeFileSync(path.join(dir, 'config.toml'), `backend_url = "${backend}"\napi_key = "k"\n`)
}

describe('stdiod profile of the desktop app', () => {
  beforeEach(() => {
    home = mkdtempSync(path.join(os.tmpdir(), 'sg-profile-'))
    apiBaseUrl = 'https://dashboard.sealgate.ai'
  })
  afterEach(() => rmSync(home, { recursive: true, force: true }))

  it('parses the backend line of config.toml', () => {
    expect(parseBackendUrl('api_key = "k"\nbackend_url = "https://x.example"\n')).toBe(
      'https://x.example'
    )
    expect(parseBackendUrl('[power]\n')).toBeNull()
    expect(backendOrigin('https://Dashboard.sealgate.ai/')).toBe('https://dashboard.sealgate.ai')
  })

  it("picks the profile for the app's backend, not another installer's", async () => {
    profile('beeper', 'https://beeper.sealgate.ai')
    profile('release', 'https://dashboard.sealgate.ai')
    expect(await findProfileForBackend('https://dashboard.sealgate.ai/')).toBe('release')
    expect(await desktopProfileArgs()).toEqual(['--profile', 'release'])
    expect(await getStateFilePath()).toBe(
      path.join(home, '.config', 'sealgate-stdiod', 'profiles', 'release', 'state.json')
    )
  })

  it("sees the app's profile turned off, not another profile's", async () => {
    profile('beeper', 'https://beeper.sealgate.ai')
    profile('release', 'https://dashboard.sealgate.ai')
    const profiles = path.join(home, '.config', 'sealgate-stdiod', 'profiles')
    writeFileSync(path.join(profiles, 'beeper', 'disabled'), '')
    expect(await isDesktopProfileTurnedOff()).toBe(false)
    writeFileSync(path.join(profiles, 'release', 'disabled'), '')
    expect(await isDesktopProfileTurnedOff()).toBe(true)
  })

  it('sees only its own install record', async () => {
    const installs = path.join(home, '.config', 'sealgate-stdiod', 'installs')
    mkdirSync(installs, { recursive: true })
    writeFileSync(path.join(installs, 'oneliner-release.json'), '{}')
    expect(await hasDesktopInstallRecord()).toBe(false)
    writeFileSync(path.join(installs, 'desktop.json'), '{}')
    expect(await hasDesktopInstallRecord()).toBe(true)
  })

  it('finds a profile with another name for the same backend', async () => {
    profile('work', 'https://dashboard.sealgate.ai')
    expect(await desktopProfileArgs()).toEqual(['--profile', 'work'])
  })

  it('has no profile before the app signs in', async () => {
    profile('beeper', 'https://beeper.sealgate.ai')
    expect(await desktopProfileArgs()).toEqual([])
    expect(await getStateFilePath()).toBeNull()
  })
})
