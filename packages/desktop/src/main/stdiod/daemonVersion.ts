// Version of a sealgate-stdiod binary on disk, and a comparison that keeps
// the app from replacing a newer daemon with the older one it bundles.
//
// The bundled daemon carries the app's own version (lockstep), so the app
// compares a binary on disk against app.getVersion().

import { execFile, execFileSync } from 'node:child_process'

const VERSION_TIMEOUT_MS = 5000

/** 'sealgate-stdiod 0.6.26-beta.1' -> '0.6.26-beta.1'; null if not a version line. */
export function parseDaemonVersion(output: string): string | null {
  const match = /sealgate-stdiod\s+v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)/.exec(output)
  return match ? match[1]! : null
}

function compareIdentifiers(a: string, b: string): number {
  const numeric = /^\d+$/
  if (numeric.test(a) && numeric.test(b)) return Math.sign(Number(a) - Number(b))
  if (numeric.test(a)) return -1
  if (numeric.test(b)) return 1
  return a < b ? -1 : a > b ? 1 : 0
}

/** Semver order: negative when a is older than b, 0 when equal, positive when newer. */
export function compareDaemonVersions(a: string, b: string): number {
  const [coreA = '', preA] = a.split(/-(.*)/s)
  const [coreB = '', preB] = b.split(/-(.*)/s)
  const partsA = coreA.split('.')
  const partsB = coreB.split('.')
  for (let i = 0; i < 3; i++) {
    const diff = compareIdentifiers(partsA[i] ?? '0', partsB[i] ?? '0')
    if (diff !== 0) return diff
  }
  // A release is newer than any of its prereleases.
  if (!preA || !preB) return preA ? -1 : preB ? 1 : 0
  const idsA = preA.split('.')
  const idsB = preB.split('.')
  for (let i = 0; i < Math.max(idsA.length, idsB.length); i++) {
    if (idsA[i] === undefined) return -1
    if (idsB[i] === undefined) return 1
    const diff = compareIdentifiers(idsA[i]!, idsB[i]!)
    if (diff !== 0) return diff
  }
  return 0
}

/** The version a binary reports, or null when it is missing or does not run. */
export function readDaemonVersion(binary: string): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(
      binary,
      ['--version'],
      { timeout: VERSION_TIMEOUT_MS, windowsHide: true },
      (error, stdout) => resolve(error ? null : parseDaemonVersion(stdout))
    )
  })
}

/** Synchronous readDaemonVersion, for startup code that is synchronous. */
export function readDaemonVersionSync(binary: string): string | null {
  try {
    const stdout = execFileSync(binary, ['--version'], {
      timeout: VERSION_TIMEOUT_MS,
      windowsHide: true,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore']
    })
    return parseDaemonVersion(stdout)
  } catch {
    return null
  }
}
