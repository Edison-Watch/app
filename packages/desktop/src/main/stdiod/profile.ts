// The stdiod profile this app owns: the one signed in to the app's backend.
//
// stdiod keeps one sign-in per backend under
// ~/.config/sealgate-stdiod/profiles/<name>/ and names a new one after its
// backend (dashboard.sealgate.ai -> release, beeper.sealgate.ai -> beeper,
// localhost -> local). Other installers (the Beeper setup, the install
// scripts) add their own profiles next to it, so every file and command the
// app uses is scoped to its own profile.
//
// The app finds its profile by the backend URL in each profile's
// config.toml, not by repeating stdiod's name table: a plain file read the
// tray can do on every poll, which also finds a profile a person created
// under another name.

import { promises as fs } from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { getApiBaseUrl } from '../infra/setupConfig'

/** The id stdiod records for the desktop app (`install --installer desktop`). */
export const DESKTOP_INSTALLER_ID = 'desktop'

export function getStdiodConfigRoot(): string {
  return path.join(os.homedir(), '.config', 'sealgate-stdiod')
}

export function getProfilesDir(): string {
  return path.join(getStdiodConfigRoot(), 'profiles')
}

/** 'https://Dashboard.sealgate.ai/' -> 'https://dashboard.sealgate.ai' */
export function backendOrigin(url: string): string | null {
  try {
    return new URL(url).origin.toLowerCase()
  } catch {
    return null
  }
}

/** The backend_url line of a config.toml, or null. */
export function parseBackendUrl(toml: string): string | null {
  const match = /^\s*backend_url\s*=\s*"([^"]*)"/m.exec(toml)
  return match ? match[1]! : null
}

/** The profile signed in to `backend`, or null when there is none. */
export async function findProfileForBackend(backend: string): Promise<string | null> {
  const wanted = backendOrigin(backend)
  if (!wanted) return null
  let names: string[]
  try {
    names = (await fs.readdir(getProfilesDir(), { withFileTypes: true }))
      .filter((entry) => entry.isDirectory())
      .map((entry) => entry.name)
      .sort()
  } catch {
    return null
  }
  for (const name of names) {
    try {
      const toml = await fs.readFile(path.join(getProfilesDir(), name, 'config.toml'), 'utf8')
      const url = parseBackendUrl(toml)
      if (url && backendOrigin(url) === wanted) return name
    } catch {
      // No config.toml: not a profile (or one being removed).
    }
  }
  return null
}

/** The app's own profile: the one signed in to the app's backend. */
export async function getDesktopProfile(): Promise<string | null> {
  const backend = getApiBaseUrl()
  return backend ? findProfileForBackend(backend) : null
}

/** `--profile <name>` when the app's profile exists, else nothing. */
export async function desktopProfileArgs(): Promise<string[]> {
  const profile = await getDesktopProfile()
  return profile ? ['--profile', profile] : []
}

// stdiod's marker for a profile that is turned off: the daemon does not
// connect it, even while the service runs for other profiles.
const DISABLED_MARKER = 'disabled'

// Whether the app's own profile is turned off. False when the app has none.
export async function isDesktopProfileTurnedOff(): Promise<boolean> {
  const name = await getDesktopProfile()
  if (!name) return false
  try {
    await fs.access(path.join(getProfilesDir(), name, DISABLED_MARKER))
    return true
  } catch {
    return false
  }
}

// Whether the app registered itself with stdiod (`install --installer
// desktop`). Another install can keep the app's profile connected after the
// app signed out, so the app's tunnel counts as on only with its own record.
export async function hasDesktopInstallRecord(): Promise<boolean> {
  try {
    await fs.access(path.join(getStdiodConfigRoot(), 'installs', `${DESKTOP_INSTALLER_ID}.json`))
    return true
  } catch {
    return false
  }
}
