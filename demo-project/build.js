// Produces dist/report.txt, kept as a pipeline artifact.
import { mkdirSync, writeFileSync } from 'node:fs';
import { orbitalSpeed } from './src/orbit.js';

const lines = [400_000, 420_000, 2_000_000].map(
  (alt) => `${alt / 1000} km: ${(orbitalSpeed(alt) / 1000).toFixed(2)} km/s`,
);
mkdirSync('dist', { recursive: true });
writeFileSync('dist/report.txt', `${lines.join('\n')}\n`);
console.log(lines.join('\n'));
