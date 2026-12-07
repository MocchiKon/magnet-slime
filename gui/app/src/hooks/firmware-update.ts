import { BoardType, DeviceDataT } from 'solarxr-protocol';
import { cacheWrap } from './cache';
import { normalizedHash } from './crypto';
import {
  compareForkVersions,
  isNewerForkVersion,
  parseForkVersion,
} from '@/utils/fork-version';

export interface FirmwareRelease {
  name: string;
  version: string;
  changelog: string;
  firmwareFiles: Partial<Record<BoardType, { url: string; digest: string }>>;
  userCanUpdate: boolean;
}

const firstAsset = (assets: any[], name: string) =>
  assets.find((asset: any) => asset.name === name && asset.browser_download_url);

const todaysRange = (deployData: [number, Date][]): number => {
  let maxRange = 0;
  for (const [range, date] of deployData) {
    if (Date.now() >= date.getTime()) maxRange = range;
  }
  return maxRange;
};

const checkUserCanUpdate = async (uuid: string, url: string, fwVersion: string) => {
  const deployDataJson = JSON.parse(
    (await cacheWrap(
      `magnet-slime-firmware-${fwVersion}-deploy`,
      async () =>
        JSON.stringify(
          await window.electronAPI.ghGet({ type: 'asset', url }).catch(() => null)
        ),
      60 * 60 * 1000
    )) || 'null'
  );
  if (!deployDataJson) return false;

  const deployData = (
    Object.entries(deployDataJson).map(([key, val]) => {
      return [parseFloat(key), new Date(val as string)];
    }) as [number, Date][]
  ).sort(([a], [b]) => a - b);

  if (deployData.find(([key]) => key > 1 || key <= 0)) return false; // values outside boundaries / cancel

  if (
    deployData.find(
      ([, date], index) =>
        index > 0 && date.getTime() < deployData[index - 1][1].getTime()
    )
  )
    return false; // Dates in the wrong order / cancel

  const todayUpdateRange = todaysRange(deployData);
  if (!todayUpdateRange) return false;

  // Make it so the hash change every version. Prevent the same user from getting the same delay
  return normalizedHash(`${uuid}-${fwVersion}`) <= todayUpdateRange;
};

export async function fetchCurrentFirmwareRelease(
  uuid: string
): Promise<FirmwareRelease | null> {
  if (!window.electronAPI) return null;

  // magnet-slime: its own cache entry, the GUI's storage is shared with an upstream install and
  // upstream's entry holds official releases
  const releases: any[] | null = JSON.parse(
    (await cacheWrap(
      'magnet-slime-firmware-releases',
      async () =>
        JSON.stringify(
          await window.electronAPI.ghGet({ type: 'fw-releases' }).catch(() => null)
        ),
      60 * 60 * 1000
    )) || 'null'
  );
  if (!Array.isArray(releases)) return null;

  // magnet-slime: the fork's firmware releases are tagged v<upstream version>-mag.<n>
  // (utils/fork-version.ts); newest first, whatever order GitHub lists them in
  const candidates = releases
    .filter(
      (release) =>
        typeof release?.tag_name === 'string' &&
        parseForkVersion(release.tag_name) &&
        Array.isArray(release.assets) &&
        !release.prerelease
    )
    .sort((a, b) => compareForkVersions(b.tag_name, a.tag_name) ?? 0);

  const processedReleases: FirmwareRelease[] = [];
  for (const release of candidates) {
    const fwAsset = firstAsset(release.assets, 'BOARD_SLIMEVR-firmware.bin');
    const fw12Asset = firstAsset(release.assets, 'BOARD_SLIMEVR_V1_2-firmware.bin');
    const deployAsset = firstAsset(release.assets, 'deploy.json');
    if (!fwAsset && !fw12Asset) continue;

    let version = release.tag_name;
    if (version.charAt(0) === 'v') {
      version = version.substring(1);
    }

    // magnet-slime: a release without a staged rollout (deploy.json) is for everyone at once
    const userCanUpdate = deployAsset
      ? await checkUserCanUpdate(uuid, deployAsset.browser_download_url, version)
      : true;
    const firmwareFiles: FirmwareRelease['firmwareFiles'] = {};
    if (fwAsset)
      firmwareFiles[BoardType.SLIMEVR] = {
        url: fwAsset.browser_download_url,
        digest: fwAsset.digest,
      };
    if (fw12Asset)
      firmwareFiles[BoardType.SLIMEVR_V1_2] = {
        url: fw12Asset.browser_download_url,
        digest: fw12Asset.digest,
      };
    processedReleases.push({
      name: release.name,
      version,
      changelog: release.body,
      firmwareFiles,
      userCanUpdate,
    });

    if (userCanUpdate) break; // Stop early if we found one valid update. No need to download more
  }
  return (
    processedReleases.find(({ userCanUpdate }) => userCanUpdate) ?? processedReleases[0]
  );
}

export function checkForUpdate(
  currentFirmwareRelease: FirmwareRelease,
  device: DeviceDataT
): 'can-update' | 'low-battery' | 'updated' | 'unavailable' | 'blocked' {
  if (!currentFirmwareRelease.userCanUpdate) return 'blocked';

  const deviceVersion = device.hardwareInfo?.firmwareVersion?.toString() ?? 'none';
  if (
    !device.hardwareInfo?.officialBoardType ||
    !parseForkVersion(currentFirmwareRelease.version) ||
    !parseForkVersion(deviceVersion)
  ) {
    return 'unavailable';
  }

  // magnet-slime: <upstream>-mag.<n> comes after <upstream> (official firmware) and before the
  // next upstream version, so trackers on official firmware are offered the fork's
  const canUpdate = isNewerForkVersion(currentFirmwareRelease.version, deviceVersion);

  if (
    ![BoardType.SLIMEVR, BoardType.SLIMEVR_V1_2].includes(
      device.hardwareInfo.officialBoardType
    ) ||
    // A release may not build every board
    !currentFirmwareRelease.firmwareFiles[device.hardwareInfo.officialBoardType]
  ) {
    return canUpdate ? 'unavailable' : 'updated';
  }

  if (
    canUpdate &&
    device.hardwareStatus?.batteryPctEstimate != null &&
    (device.hardwareStatus.batteryPctEstimate < 50 ||
      device.hardwareStatus.batteryPctEstimate > 200)
  ) {
    return 'low-battery';
  }

  return canUpdate ? 'can-update' : 'updated';
}
