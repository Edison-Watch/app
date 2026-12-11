// Heals app-update version skew for the stdiod daemon.
//
// The daemon runs as an independent launchd unit whose plist points at the
// binary inside the app bundle. electron-updater swaps the bundle in place,
// but launchd keeps the *old* daemon process running (KeepAlive) until
// something restarts it - so after an auto-update the app would be on vN+1
// while the daemon stays on vN until the user logs out or the daemon
// crashes. On startup, when the LaunchAgent is loaded, compare the install
// stamp (app version + binary path recorded at the last successful
// `install`) and the live plist against the current bundle; on any mismatch
// re-run `sealgate-stdiod install`, whose bootout+bootstrap restarts the
// daemon onto the freshly shipped binary. The plist path comparison also
// heals manual app moves and stale App Translocation paths, not just
// version bumps. A plist that runs another, newer sealgate-stdiod (the
// install script's copy, say) is left alone: re-installing would replace it
// with the older daemon this app bundles.
//
// Linux has the same skew: the app stages the new binary over the one the
// systemd unit runs, but nothing restarts the running process. There the
// unit path never changes, so a version change alone triggers `restart`.

import { promises as fs } from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { app } from 'electron'

import { getStdiodBinaryPath, stdiodBinaryExists } from '../runtime/stdiodBinary'

import { install, isLaunchAgentLoaded, restart } from './controller'
import { compareDaemonVersions, readDaemonVersion } from './daemonVersion'
import { readInstallStamp, type StdiodInstallStamp } from './installStamp'
import { stdiodLog } from './stdiodLog'

// Written by `sealgate-stdiod install` - see stdiod/.../platform/macos.rs and
// LAUNCHD_LABEL in controller.ts.
const PLIST_RELATIVE_PATH = 'Library/LaunchAgents/com.sealgate.stdiod.plist'

/**
 * Why the launchd unit needs a re-install, or null if it is current.
 * Pure decision logic, separated out for tests.
 */
export function computeRefreshReason(input: {
  stamp: StdiodInstallStamp | null
  appVersion: string
  binaryPath: string
  plistBody: string | null
}): string | null {
  const { stamp, appVersion, binaryPath, plistBody } = input
  if (plistBody === null) return 'LaunchAgent loaded but plist unreadable'
  if (!plistBody.includes(binaryPath)) return 'plist points at a different binary path'
  // No stamp: the daemon was installed by an app version that predates
  // stamping, so we cannot rule out skew - refresh once and stamp.
  if (!stamp) return 'no install stamp recorded'
  if (stamp.appVersion !== appVersion) {
    return `app updated ${stamp.appVersion} -> ${appVersion}`
  }
  if (stamp.binaryPath !== binaryPath) return 'bundle path changed since last install'
  return null
}

/** The program a launchd plist runs: the first string of ProgramArguments. */
export function plistProgram(plistBody: string): string | null {
  const match = /<key>ProgramArguments<\/key>\s*<array>\s*<string>([^<]*)<\/string>/.exec(plistBody)
  if (!match) return null
  return match[1]!
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, '&')
}

/**
 * Whether the plist runs another binary that reports a newer version than
 * this app's daemon. A binary that is missing or does not run is not newer.
 */
async function runsNewerDaemon(plistBody: string | null): Promise<string | null> {
  const program = plistBody ? plistProgram(plistBody) : null
  if (!program || program === getStdiodBinaryPath()) return null
  const version = await readDaemonVersion(program)
  if (!version || compareDaemonVersions(version, app.getVersion()) <= 0) return null
  return `${program} ${version}`
}

async function readPlistBody(): Promise<string | null> {
  try {
    return await fs.readFile(path.join(os.homedir(), PLIST_RELATIVE_PATH), 'utf-8')
  } catch {
    return null
  }
}

/**
 * Re-run `sealgate-stdiod install` if the running launchd unit predates the
 * current app bundle. No-op unless the LaunchAgent is actually loaded.
 * Call once on startup.
 */
export async function maybeRefreshStdiodInstall(): Promise<void> {
  if (process.platform !== 'darwin' && process.platform !== 'linux') return
  if (process.env.SEALGATE_DRY_RUN === '1') return
  // In dev the binary lives in the cargo target dir and never moves; only
  // packaged builds can hit update-induced skew. SG_STDIOD_REFRESH_TEST
  // mirrors SG_UPDATE_TEST for exercising this path unpackaged.
  if (!app.isPackaged && !process.env.SG_STDIOD_REFRESH_TEST) return
  if (!stdiodBinaryExists()) return
  if (!(await isLaunchAgentLoaded())) return
  if (process.platform === 'linux') {
    await maybeRestartLinuxDaemon()
    return
  }

  const plistBody = await readPlistBody()
  const reason = computeRefreshReason({
    stamp: readInstallStamp(),
    appVersion: app.getVersion(),
    binaryPath: getStdiodBinaryPath(),
    plistBody
  })
  if (!reason) return
  const newer = await runsNewerDaemon(plistBody)
  if (newer) {
    stdiodLog(
      `install refresh: the LaunchAgent runs ${newer}, newer than this app's ${app.getVersion()}; leaving it`
    )
    return
  }

  stdiodLog(`install refresh: ${reason}; re-running install to restart the daemon`)
  const result = await install()
  if (result.ok) {
    stdiodLog('install refresh: daemon restarted on current binary')
  } else {
    stdiodLog(
      `install refresh failed: ${result.errorCode ?? 'unknown'} ${result.errorMessage ?? ''}`.trim()
    )
  }
}

/**
 * After an app update on Linux the staged binary is new but the systemd unit
 * still runs the old process. Restart it once per app version.
 */
async function maybeRestartLinuxDaemon(): Promise<void> {
  const stamp = readInstallStamp()
  if (stamp?.appVersion === app.getVersion()) return
  stdiodLog(
    `install refresh: app is ${app.getVersion()}, daemon last started by ${stamp?.appVersion ?? 'an unknown version'}; restarting it`
  )
  const result = await restart()
  if (!result.ok) {
    stdiodLog(
      `install refresh: restart failed: ${result.errorCode ?? 'unknown'} ${result.errorMessage ?? ''}`.trim()
    )
  }
}
