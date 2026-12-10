# Ibis tracker firmware: images and source

Firmware for VYRO Ibis V2 ("Chrysalis") trackers: SlimeVR-Tracker-nRF 0.6.9 as VYRO installed
it, plus 14 patches: 13 stream the raw QMC6309 magnetometer, one repairs the accelerometer's 6-side
calibration. Flash it with
[`../flash-ibis.ps1`](../flash-ibis.ps1); what it does and for whom: [docs/fork/IBIS.md](../../../docs/fork/IBIS.md).

## Images

| File | Use | Size | SHA-256 |
|---|---|---|---|
| `mag-0.6.9_5ab7735_daily.uf2` | **Daily use**, the script's default. A crash restarts the tracker, as with the stock firmware. | 432,640 bytes | `9eba7d795a59b6c0c7934501db76b42652bded00b2cec76977cf676f56be5106` |
| `mag-0.6.9_add3ed9_daily.uf2` | The daily image before patch 0014, kept for reference. | 431,104 bytes | `480fad9cf4a78e943b7c3a4dea4819441feb445980c60a92513254364f2d7875` |
| `mag-0.6.9_add3ed9_crash-to-bootloader.uf2` | Test build, kept for reference: the one the fork owner's trackers 0, 4 and 5 ran from 2 December 2026. A crash leaves the tracker in bootloader mode until it is flashed. | 431,104 bytes | `da85e64c307be7168b5920aa47b2423e7ac72617199931fa48f5b5b792adbda2` |

`SHA256SUMS` lists the same hashes; the script checks them before flashing.

The number in a name is the commit: `5ab7735` is all 14 patches, `add3ed9` the first 13. All are
built for the board `promicro_uf2/nrf52840/chrysalis`, with nRF Connect SDK v3.1 pinned to sdk-nrf
`92018e34`. The daily images and the test image differ in what a fatal error does:

| Setting | Daily | Test |
|---|---|---|
| `CONFIG_SENSOR_MAG_RAW_STREAM` | y | y |
| `CONFIG_SENSOR_MAG_STREAM_INTERVAL` (moving) | 18 ms: about 55 samples/s | 18 ms |
| `CONFIG_SENSOR_MAG_STREAM_INTERVAL_REST` (awake, still) | 100 ms: one sample every 132 ms | 100 ms |
| `CONFIG_SENSOR_MAG_STREAM_REST_DELAY` | 2000 ms | 2000 ms |
| Sleep (`CONFIG_USE_IMU_TIMEOUT`, 15-minute activity timeout) | as stock | as stock |
| `CONFIG_RESET_ON_FATAL_ERROR` | y (restart) | n |
| `CONFIG_FATAL_ERROR_ENTER_DFU` (`conf/crash_to_bootloader.conf`) | n | y (bootloader) |

The daily image was built on 2026-12-10 (the one before it on 2026-12-07), the test image on
2026-12-02. The build time is
compiled in (`info` prints it), so a rebuild has another SHA-256.

## Source

`patches/` holds the changes as a patch series (`git format-patch`), on top of commit
`b0ae68d4b83a`: the SlimeVR-Tracker-nRF source of VYRO's 0.6.9 build (2025-09-07). That commit
is no longer on a branch of SlimeVR's repository; it is in the history of branch `dev` of
<https://github.com/VYRO-VR/jitingcn-smol-slime-firmware>. Applied to it, the patches give the
same tree as the branch the images were built from.

| Patch | What |
|---|---|
| 0001-0004 | Make the ICM-45686's I2C master work for a magnetometer behind it, find the QMC6309 and run it at the requested rate |
| 0005, 0009 | `CONFIG_SENSOR_MAG_RAW_STREAM`: raw samples in packet type 4, the fusion stays 6-axis, the acceleration a type 4 packet leaves out goes into the next packet |
| 0006, 0012 | Console: Magnetometer section in `info`, new command `magstat` |
| 0007 | Optional `conf/keep_awake_at_rest.conf` (not used in either image) |
| 0008 | Pin the nRF Connect SDK revision, so a rebuild uses the SDK of the 0.6.9 release |
| 0010 | Optional `conf/crash_to_bootloader.conf` (the test image) |
| 0011, 0013 | After a cold start, wait up to 150 ms for the magnetometer to answer |
| 0014 | Console `6-side`: fit only the accelerometer's offset and scale. The nine values fitted before are not determined by six resting faces: the cross-axis terms came out as noise |

The firmware is MIT / Apache-2.0 like upstream (`LICENSE-MIT`, `LICENSE-APACHE` in its
repository); the patches are under the same licenses.

## Rebuilding

Needs Git and Nordic's nRF Connect SDK toolchain v3.1.1 (`nrfutil sdk-manager toolchain install
--ncs-version v3.1.1`; it installs under `C:\ncs` and leaves PATH alone). Use a short path
without spaces.

1. In PowerShell, get the base and apply the patches (`<fork>` is this repository; `git am`
   needs the file names spelled out, which `Get-ChildItem` does):

   ```powershell
   mkdir C:\ncs\ibis
   cd C:\ncs\ibis
   git clone https://github.com/VYRO-VR/jitingcn-smol-slime-firmware SlimeVR-Tracker-nRF
   cd SlimeVR-Tracker-nRF
   git checkout -b mag-0.6.9 b0ae68d4b83a37d5e91264982c48590e3e921f17
   git am (Get-ChildItem <fork>\tools\ibis\firmware\patches\*.patch | Sort-Object Name).FullName
   git submodule update --init
   ```

2. In a toolchain shell (`nrfutil sdk-manager toolchain launch --ncs-version v3.1.1 -- cmd`),
   fetch the SDK and build:

   ```
   cd /d C:\ncs\ibis
   west init -l SlimeVR-Tracker-nRF
   west update --narrow
   cd SlimeVR-Tracker-nRF
   west build --board promicro_uf2/nrf52840/chrysalis --pristine=always --build-dir C:\ncs\ibis\build . -- -DNCS_TOOLCHAIN_VERSION=NONE -DBOARD_ROOT=C:/ncs/ibis/SlimeVR-Tracker-nRF
   ```

The image is `C:\ncs\ibis\build\SlimeVR-Tracker-nRF\zephyr\zephyr.uf2` (the daily build). For the
test build add `-DEXTRA_CONF_FILE=conf/crash_to_bootloader.conf` after `-DBOARD_ROOT=...`; other
rates go there too, for example `-DCONFIG_SENSOR_MAG_STREAM_INTERVAL_REST=60` (one sample every
66 ms at rest). A warning in `LSM6DSO.c` about an incompatible pointer type comes from the
unchanged 0.6.9 source and also appears without the patches.

Flash a rebuilt image with `flash-ibis.ps1 -Image <file>.uf2`.
