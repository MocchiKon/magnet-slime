import { useEffect, useSyncExternalStore } from 'react';
import { useWebsocketAPI } from './websocket-api';
import { log } from '@/utils/logging';
import { anyTrackerHasMagnetometer } from '@/utils/magnetometer-checklist';

/*
 * The magnet-slime server's magnetometer side channel: JSON over a second WebSocket on the
 * SolarXR port, path /magnet-slime/magnetometer (the SolarXR protocol has no messages for it).
 * Server side: server/core/src/main/java/dev/slimevr/magnetometer/. Documented in
 * docs/fork/MAGNETOMETER.md. Without that server (upstream builds) nothing connects and the
 * magnetometer UI stays hidden.
 */

export const MAGNETOMETER_CHANNEL_PATH = '/magnet-slime/magnetometer';
/** The protocol version this GUI speaks (2: the guided calibration runs until finish-calibration). */
const MAGNETOMETER_CHANNEL_PROTOCOL = 2;

export type MagUiState =
  | 'NONE'
  | 'OFF'
  | 'ON_TRACKER'
  | 'WAITING'
  | 'UNCALIBRATED'
  | 'CALIBRATING'
  | 'ACQUIRING'
  | 'LOCKED'
  | 'DISTURBED';

export type MagOffReason = 'GLOBAL' | 'TRACKER';

export type GuidedCalibrationResult =
  | 'NONE'
  | 'RUNNING'
  | 'SUCCEEDED'
  | 'FAILED'
  | 'CANCELLED'
  | 'TIMED_OUT'
  | 'INTERRUPTED';

export interface MagHello {
  type: 'hello';
  protocol: number;
  binDirections: [number, number, number][];
  binTarget: number;
  binCapacity: number;
  /** Seconds of samples after which a guided calibration nobody ends stops without saving. */
  guidedTimeout: number;
  defaultSensitivity: number;
}

export interface MagCalibrationInfo {
  residual: number;
  dipDeg: number;
  headingOffsetDeg: number;
}

/** Why the samples give no sane calibration. */
export type MagFitProblem =
  | 'TOO_FEW_ORIENTATIONS'
  | 'UNDETERMINED'
  | 'HIGH_FIT_ERROR'
  | 'DISTORTED'
  | 'NEAR_POLE';

/** A fit of the guided calibration's samples: the preview while it runs, the final one after. */
export interface MagGuidedFit {
  /** A sane calibration: ending the calibration now saves it. */
  ok: boolean;
  /** RMS fit error, a fraction of the field strength; null when none could be computed. */
  residual: number | null;
  problem: MagFitProblem | null;
}

export interface MagTrackerDetail {
  bins: number[];
  samples: number;
  up: [number, number, number] | null;
}

export interface MagTrackerStatus {
  trackerId: number;
  deviceId: number;
  state: MagUiState;
  offReason: MagOffReason | null;
  serverFused: boolean;
  allowed: boolean;
  coverage: number;
  /** Orientations covered out of the 26, 0..1. */
  calibrationProgress: number;
  guided: GuidedCalibrationResult;
  guidedElapsed: number;
  guidedFit: MagGuidedFit | null;
  calibration: MagCalibrationInfo | null;
  headingCorrectionDeg: number | null;
  driftDegPerMin: number | null;
  fieldStrength: number | null;
  fieldDipDeg: number | null;
  detail: MagTrackerDetail | null;
}

export interface MagStatus {
  type: 'status';
  globalEnabled: boolean;
  sensitivity: number;
  trackers: MagTrackerStatus[];
}

export interface MagResult {
  type: 'result';
  id: number | null;
  command: string;
  trackerId: number | null;
  ok: boolean;
  /** MagCommandError name, BAD_REQUEST, UNKNOWN_TRACKER, or TIMEOUT / DISCONNECTED (GUI side). */
  error: string | null;
}

export type MagCommand =
  | { type: 'start-calibration'; trackerId: number }
  | { type: 'finish-calibration'; trackerId: number }
  | { type: 'cancel-calibration'; trackerId: number }
  | { type: 'clear-calibration'; trackerId: number }
  | { type: 'set-sensitivity'; value: number };

export interface MagGlobal {
  connected: boolean;
  hello: MagHello | null;
  globalEnabled: boolean | null;
  sensitivity: number | null;
}

const COMMAND_TIMEOUT_MS = 5000;
const RECONNECT_MIN_MS = 3000;
const RECONNECT_MAX_MS = 30000;

/**
 * Holds the latest messages, keeping the per-tracker objects stable while they do not change,
 * so that a list of trackers only re-renders the rows whose magnetometer changed.
 */
class MagnetometerStore {
  private socket: WebSocket | null = null;
  private url: string | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectDelay = RECONNECT_MIN_MS;
  private listeners = new Set<() => void>();
  private global: MagGlobal = {
    connected: false,
    hello: null,
    globalEnabled: null,
    sensitivity: null,
  };
  private trackers = new Map<number, { json: string; value: MagTrackerStatus }>();
  private trackerList: MagTrackerStatus[] = [];
  private subscriptions = new Map<number, number>();
  private nextId = 1;
  private pending = new Map<
    number,
    { resolve: (result: MagResult) => void; timer: ReturnType<typeof setTimeout> }
  >();

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  getGlobal = () => this.global;

  getTracker = (trackerId: number | undefined) =>
    trackerId === undefined ? null : (this.trackers.get(trackerId)?.value ?? null);

  /** Every tracker's status; a new array only when something changed. */
  getTrackers = () => this.trackerList;

  hasMagnetometer = () =>
    anyTrackerHasMagnetometer(this.trackerList.map(({ state }) => state));

  connect(url: string) {
    if (this.url === url && this.socket) return;
    this.disconnect();
    this.url = url;
    this.open();
  }

  disconnect() {
    this.url = null;
    if (this.reconnectTimer) clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
    const socket = this.socket;
    this.socket = null;
    if (socket) {
      socket.onclose = null;
      socket.close();
    }
    this.onClosed();
  }

  /** Adds a tracker whose calibration details (bins, "up") are wanted; returns the undo. */
  watchDetail(trackerId: number) {
    this.subscriptions.set(trackerId, (this.subscriptions.get(trackerId) ?? 0) + 1);
    this.sendSubscriptions();
    return () => {
      const count = (this.subscriptions.get(trackerId) ?? 1) - 1;
      if (count <= 0) this.subscriptions.delete(trackerId);
      else this.subscriptions.set(trackerId, count);
      this.sendSubscriptions();
    };
  }

  command(command: MagCommand): Promise<MagResult> {
    const id = this.nextId++;
    const failed = (error: string): MagResult => ({
      type: 'result',
      id,
      command: command.type,
      trackerId: 'trackerId' in command ? command.trackerId : null,
      ok: false,
      error,
    });
    const socket = this.socket;
    if (!socket || socket.readyState !== WebSocket.OPEN)
      return Promise.resolve(failed('DISCONNECTED'));
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        resolve(failed('TIMEOUT'));
      }, COMMAND_TIMEOUT_MS);
      this.pending.set(id, { resolve, timer });
      socket.send(JSON.stringify({ ...command, id }));
    });
  }

  private open() {
    if (!this.url) return;
    const socket = new WebSocket(this.url);
    this.socket = socket;
    socket.onopen = () => {
      this.reconnectDelay = RECONNECT_MIN_MS;
      this.sendSubscriptions();
    };
    socket.onmessage = (event) => {
      if (typeof event.data !== 'string') return;
      try {
        this.onMessage(JSON.parse(event.data));
      } catch (e) {
        log('magnetometer channel: bad message', e);
      }
    };
    socket.onclose = () => {
      if (this.socket !== socket) return;
      this.socket = null;
      this.onClosed();
      // An upstream server has no such channel: try again, less and less often
      this.reconnectTimer = setTimeout(() => this.open(), this.reconnectDelay);
      this.reconnectDelay = Math.min(this.reconnectDelay * 2, RECONNECT_MAX_MS);
    };
  }

  private onClosed() {
    this.pending.forEach(({ resolve, timer }, id) => {
      clearTimeout(timer);
      resolve({
        type: 'result',
        id,
        command: '',
        trackerId: null,
        ok: false,
        error: 'DISCONNECTED',
      });
    });
    this.pending.clear();
    if (!this.global.connected && this.trackers.size === 0) return;
    this.global = {
      connected: false,
      hello: null,
      globalEnabled: null,
      sensitivity: null,
    };
    this.trackers.clear();
    this.emit();
  }

  private sendSubscriptions() {
    if (this.socket?.readyState !== WebSocket.OPEN) return;
    this.socket.send(
      JSON.stringify({ type: 'subscribe', trackerIds: [...this.subscriptions.keys()] })
    );
  }

  private onMessage(message: MagHello | MagStatus | MagResult) {
    switch (message.type) {
      case 'hello':
        if (message.protocol !== MAGNETOMETER_CHANNEL_PROTOCOL) {
          log('magnetometer channel: unsupported protocol', message.protocol);
          this.disconnect();
          return;
        }
        this.global = { ...this.global, connected: true, hello: message };
        this.emit();
        break;
      case 'status':
        this.onStatus(message);
        break;
      case 'result': {
        const pending = message.id !== null ? this.pending.get(message.id) : undefined;
        if (!pending || message.id === null) return;
        clearTimeout(pending.timer);
        this.pending.delete(message.id);
        pending.resolve(message);
        break;
      }
    }
  }

  private onStatus(status: MagStatus) {
    let changed = false;
    if (
      this.global.globalEnabled !== status.globalEnabled ||
      this.global.sensitivity !== status.sensitivity
    ) {
      this.global = {
        ...this.global,
        globalEnabled: status.globalEnabled,
        sensitivity: status.sensitivity,
      };
      changed = true;
    }
    const seen = new Set<number>();
    for (const tracker of status.trackers) {
      seen.add(tracker.trackerId);
      const json = JSON.stringify(tracker);
      if (this.trackers.get(tracker.trackerId)?.json === json) continue;
      this.trackers.set(tracker.trackerId, { json, value: tracker });
      changed = true;
    }
    for (const id of [...this.trackers.keys()]) {
      if (seen.has(id)) continue;
      this.trackers.delete(id);
      changed = true;
    }
    if (changed) this.emit();
  }

  private emit() {
    this.trackerList = [...this.trackers.values()].map(({ value }) => value);
    this.listeners.forEach((listener) => listener());
  }
}

export const magnetometerStore = new MagnetometerStore();

/** Keeps the channel open while the GUI is connected to the server. Mount once. */
export function useMagnetometerChannelConnection() {
  const { isConnected } = useWebsocketAPI();

  useEffect(() => {
    if (!isConnected) {
      magnetometerStore.disconnect();
      return;
    }
    const urlParams = new URLSearchParams(window.location.search);
    const ip = urlParams.get('ip') ?? 'localhost';
    const port = urlParams.get('port') ?? '21110';
    magnetometerStore.connect(`ws://${ip}:${port}${MAGNETOMETER_CHANNEL_PATH}`);
  }, [isConnected]);

  useEffect(() => () => magnetometerStore.disconnect(), []);
}

/** Channel state and settings; null fields until the server sent them. */
export function useMagnetometerGlobal(): MagGlobal {
  return useSyncExternalStore(magnetometerStore.subscribe, magnetometerStore.getGlobal);
}

/** The magnetometer of every tracker the server reports. */
export function useMagnetometerTrackers(): MagTrackerStatus[] {
  return useSyncExternalStore(
    magnetometerStore.subscribe,
    magnetometerStore.getTrackers
  );
}

/** Whether any tracker the server reports has a magnetometer. */
export function useAnyTrackerMagnetometer(): boolean {
  return useSyncExternalStore(
    magnetometerStore.subscribe,
    magnetometerStore.hasMagnetometer
  );
}

/** The magnetometer of a tracker (SolarXR tracker id), null if the server reports none. */
export function useTrackerMagnetometer(
  trackerId: number | undefined
): MagTrackerStatus | null {
  return useSyncExternalStore(magnetometerStore.subscribe, () =>
    magnetometerStore.getTracker(trackerId)
  );
}

/** Asks for the calibration details (bins, "up") of a tracker while mounted. */
export function useTrackerMagnetometerDetail(trackerId: number | undefined) {
  useEffect(() => {
    if (trackerId === undefined) return;
    return magnetometerStore.watchDetail(trackerId);
  }, [trackerId]);
}

export function sendMagnetometerCommand(command: MagCommand) {
  return magnetometerStore.command(command);
}
