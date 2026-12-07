import semver from 'semver';

/*
 * Versions of magnet-slime releases and of its tracker firmware: the upstream version they are
 * based on, then "-mag.<n>", the fork's release number on it. Server releases are tagged
 * v22.0.0-rc.6-mag.1, firmware reports 0.7.4-mag.2. semver alone reads the suffix as part of the
 * prerelease (22.0.0-mag.1 would come before 22.0.0-rc.9-mag.1, and semver.coerce drops it), so
 * these are ordered by the upstream version first, then by n. A version without the suffix
 * (upstream's own) has n = 0. Tested by test/fork-version.test.ts (pnpm run test).
 */

export interface ForkVersion {
  /** The upstream version, full semver without a leading "v" (22.0.0-rc.6). */
  upstream: string;
  /** The fork's release number on that upstream version, 0 for upstream itself. */
  fork: number;
}

const FORK_SUFFIX = /-mag\.(0|[1-9]\d*)$/;
const BUILD_METADATA = /\+[0-9A-Za-z.-]+$/;

/** Reads a version or tag (leading "v" optional); null if it is not one. */
export function parseForkVersion(version: string): ForkVersion | null {
  let rest = version.trim();
  if (rest.startsWith('v')) rest = rest.substring(1);
  // Build metadata does not order versions (semver)
  const build = BUILD_METADATA.exec(rest);
  if (build) rest = rest.substring(0, build.index);
  let fork = 0;
  const suffix = FORK_SUFFIX.exec(rest);
  if (suffix) {
    fork = Number(suffix[1]);
    rest = rest.substring(0, suffix.index);
  }
  // Strict: no "v", "=" or spaces left, as semver.valid alone would allow
  if (!/^\d/.test(rest)) return null;
  const upstream = semver.valid(rest);
  if (!upstream || !Number.isSafeInteger(fork)) return null;
  return { upstream, fork };
}

/**
 * Orders two versions or tags: negative when [a] is older, 0 when the same, positive when newer.
 * Null when either is not a version.
 */
export function compareForkVersions(a: string, b: string): number | null {
  const va = parseForkVersion(a);
  const vb = parseForkVersion(b);
  if (!va || !vb) return null;
  return semver.compare(va.upstream, vb.upstream) || Math.sign(va.fork - vb.fork);
}

/** [candidate] is a newer version than [current]; false when either is not a version. */
export function isNewerForkVersion(candidate: string, current: string): boolean {
  const order = compareForkVersions(candidate, current);
  return order !== null && order > 0;
}

/** The newest of [versions] (tags), ignoring those that are not versions; null if none is. */
export function newestForkVersion(versions: string[]): string | null {
  let newest: string | null = null;
  for (const version of versions) {
    if (!parseForkVersion(version)) continue;
    if (newest === null || isNewerForkVersion(version, newest)) newest = version;
  }
  return newest;
}
