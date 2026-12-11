// Read the daemon's atomically-written state.json without spawning a
// subprocess. This is the cheap path the tray uses to poll live status.
//
// The daemon (see stdiod/crates/sealgate-stdiod/src/state.rs) rewrites
// the file on every connection-state transition and every child spawn /
// death, using write-then-rename so a reader never observes a torn file.

import { promises as fs } from 'node:fs'
import path from 'node:path'

import { getDesktopProfile, getProfilesDir } from './profile'
import type { StdiodLiveState } from './types'

// Mirrors crate::paths::state_file for the app's own profile - kept
// hardcoded rather than spawned from `sealgate-stdiod` so polling stays
// subprocess-free. Null when the app has no profile yet (not signed in).
export async function getStateFilePath(): Promise<string | null> {
  const profile = await getDesktopProfile()
  return profile ? path.join(getProfilesDir(), profile, 'state.json') : null
}

export interface StateFileSnapshot {
  state: StdiodLiveState | null
  ageMs: number | null
}

export async function readStateFile(): Promise<StateFileSnapshot> {
  const filePath = await getStateFilePath()
  if (!filePath) return { state: null, ageMs: null }
  let stat
  try {
    stat = await fs.stat(filePath)
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === 'ENOENT') {
      return { state: null, ageMs: null }
    }
    throw err
  }
  const raw = await fs.readFile(filePath, 'utf8')
  try {
    const parsed = JSON.parse(raw) as StdiodLiveState
    return { state: parsed, ageMs: Date.now() - stat.mtimeMs }
  } catch {
    // A torn read shouldn't happen given the daemon's atomic rename, but
    // a half-written file from a non-daemon writer (or a corrupted disk)
    // shouldn't bring down the tray.
    return { state: null, ageMs: null }
  }
}

// The app's profile exists only once its config.toml names the app's backend.
export async function configFileExists(): Promise<boolean> {
  return (await getDesktopProfile()) !== null
}
