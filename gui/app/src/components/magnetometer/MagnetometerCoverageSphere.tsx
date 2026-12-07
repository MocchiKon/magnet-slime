import classNames from 'classnames';
import { useMemo } from 'react';
import { Quaternion, Vector3 } from 'three';

/** The sphere is seen slightly from above, so that the top is visible. */
const TILT = (25 * Math.PI) / 180;
const SIZE = 240;
const RADIUS = 78;
const CENTER_Y = 140;
const DOT = 8;

/**
 * The orientation bins of the magnetometer calibration as dots on a sphere, turned with the
 * tracker so that the bin being filled (the direction of "up" in the tracker) is at the top,
 * under the arrow. Green: enough samples; accent: some; dim: none yet.
 */
export function MagnetometerCoverageSphere({
  directions,
  bins,
  target,
  up,
}: {
  /** Direction of "up" in the sensor frame that each bin collects. */
  directions: [number, number, number][];
  bins: number[];
  /** Samples a bin needs to count as covered. */
  target: number;
  /** Direction of "up" in the sensor frame now. */
  up: [number, number, number] | null;
}) {
  const dots = useMemo(() => {
    const upVector = new Vector3(...(up ?? [0, 1, 0]));
    if (upVector.lengthSq() < 1e-6) upVector.set(0, 1, 0);
    upVector.normalize();
    const view = new Quaternion()
      .setFromUnitVectors(upVector, new Vector3(0, 1, 0))
      .premultiply(
        new Quaternion().setFromAxisAngle(new Vector3(1, 0, 0), TILT)
      );

    let top = -1;
    let best = -2;
    directions.forEach((d, i) => {
      const dot = d[0] * upVector.x + d[1] * upVector.y + d[2] * upVector.z;
      if (dot > best) {
        best = dot;
        top = i;
      }
    });

    return directions
      .map((d, i) => {
        const p = new Vector3(...d).applyQuaternion(view);
        const n = bins[i] ?? 0;
        // Depth 0 at the back, 1 at the front
        const depth = (p.z + 1) / 2;
        return {
          i,
          x: SIZE / 2 + p.x * RADIUS,
          y: CENTER_Y - p.y * RADIUS,
          depth,
          fill: Math.min(1, n / Math.max(1, target)),
          n,
          top: i === top,
        };
      })
      .sort((a, b) => a.depth - b.depth);
  }, [directions, bins, target, up]);

  const topY = CENTER_Y - RADIUS * Math.cos(TILT);

  return (
    <svg
      viewBox={`0 0 ${SIZE} ${SIZE}`}
      className="w-full max-w-[240px] aspect-square"
      aria-hidden
    >
      <circle
        cx={SIZE / 2}
        cy={CENTER_Y}
        r={RADIUS + DOT}
        className="fill-background-80 stroke-background-50"
        strokeWidth={1}
      />
      <ellipse
        cx={SIZE / 2}
        cy={CENTER_Y}
        rx={RADIUS}
        ry={RADIUS * Math.sin(TILT)}
        fill="none"
        className="stroke-background-50"
        strokeWidth={1}
        strokeDasharray="3 4"
      />
      <circle
        cx={SIZE / 2}
        cy={CENTER_Y}
        r={3}
        className="fill-background-40"
      />
      {dots.map((dot) => (
        <g key={dot.i} opacity={0.4 + 0.6 * dot.depth}>
          <circle
            cx={dot.x}
            cy={dot.y}
            r={DOT * (0.7 + 0.3 * dot.depth)}
            className={classNames(
              dot.fill >= 1
                ? 'fill-status-success'
                : dot.n > 0
                  ? 'fill-accent-background-20'
                  : 'fill-background-50'
            )}
            fillOpacity={
              dot.fill >= 1 || dot.n === 0 ? 1 : 0.45 + 0.55 * dot.fill
            }
          />
          {dot.top && (
            <circle
              cx={dot.x}
              cy={dot.y}
              r={DOT + 4}
              fill="none"
              className="stroke-background-10"
              strokeWidth={2}
            />
          )}
        </g>
      ))}
      <path
        d={`M ${SIZE / 2} ${topY - 44} V ${topY - 18}`}
        className="stroke-background-10"
        strokeWidth={2.5}
        strokeLinecap="round"
      />
      <path
        d={`M ${SIZE / 2 - 7} ${topY - 25} L ${SIZE / 2} ${topY - 16} L ${SIZE / 2 + 7} ${topY - 25}`}
        fill="none"
        className="stroke-background-10"
        strokeWidth={2.5}
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}
