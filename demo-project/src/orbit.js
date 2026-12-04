// Circular orbital speed v = sqrt(GM / r), in m/s.
const EARTH_GM = 3.986004418e14; // m^3/s^2
const EARTH_RADIUS = 6_371_000; // m

export function orbitalSpeed(altitudeMeters) {
  if (!Number.isFinite(altitudeMeters) || altitudeMeters < 0) {
    throw new RangeError('altitude must be a non-negative number of meters');
  }
  return Math.sqrt(EARTH_GM / (EARTH_RADIUS + altitudeMeters));
}
