import { describe, it, expect } from 'vitest'

import { compareDaemonVersions, parseDaemonVersion } from '../stdiod/daemonVersion'

describe('parseDaemonVersion', () => {
  it('reads release and prerelease versions', () => {
    expect(parseDaemonVersion('sealgate-stdiod 0.6.26\n')).toBe('0.6.26')
    expect(parseDaemonVersion('sealgate-stdiod 0.6.26-beta.3\n')).toBe('0.6.26-beta.3')
  })

  it('is null for anything else', () => {
    expect(parseDaemonVersion('')).toBeNull()
    expect(parseDaemonVersion('error: unexpected argument')).toBeNull()
  })
})

describe('compareDaemonVersions', () => {
  it('orders by major, minor and patch numerically', () => {
    expect(compareDaemonVersions('0.6.10', '0.6.9')).toBeGreaterThan(0)
    expect(compareDaemonVersions('0.6.26', '0.7.0')).toBeLessThan(0)
    expect(compareDaemonVersions('1.0.0', '1.0.0')).toBe(0)
  })

  it('puts a release after its prereleases', () => {
    expect(compareDaemonVersions('0.6.26', '0.6.26-beta.9')).toBeGreaterThan(0)
    expect(compareDaemonVersions('0.6.26-beta.9', '0.6.26')).toBeLessThan(0)
    expect(compareDaemonVersions('0.6.26-beta.9', '0.6.25')).toBeGreaterThan(0)
  })

  it('orders prerelease identifiers', () => {
    expect(compareDaemonVersions('0.6.26-beta.10', '0.6.26-beta.9')).toBeGreaterThan(0)
    expect(compareDaemonVersions('0.6.26-beta', '0.6.26-beta.1')).toBeLessThan(0)
    expect(compareDaemonVersions('0.6.26-alpha.1', '0.6.26-beta.1')).toBeLessThan(0)
  })
})
