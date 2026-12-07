/**
 * A compass: a ring in the text colour and a needle in [needleClassName] (a fill class), so the
 * needle can carry a state colour while the ring stays neutral.
 */
export function CompassIcon({
  size = 16,
  needleClassName = 'fill-current',
  className,
}: {
  size?: number;
  needleClassName?: string;
  className?: string;
}) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 24 24"
      xmlns="http://www.w3.org/2000/svg"
      className={className}
      aria-hidden
    >
      <circle
        cx="12"
        cy="12"
        r="10"
        fill="none"
        stroke="currentColor"
        strokeWidth="2"
        opacity="0.6"
      />
      <path className={needleClassName} d="M12 4.5 15 12h-6z" />
      <path className={needleClassName} d="M12 19.5 9 12h6z" opacity="0.4" />
      <circle className={needleClassName} cx="12" cy="12" r="1.6" />
    </svg>
  );
}
