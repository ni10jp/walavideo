// フィクスチャ生成: node js/gen-fixtures.js
// Python / Dart 実装がビットレベルに近い精度で一致することを検証するための正解データ。
import { kidoCurve } from './kido-curve.js';
import { writeFileSync, mkdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');

const cases = [
  {
    name: 'rect_basic',
    input: { points: [[0, 0], [200, 0], [200, 100], [0, 100]], radius: 20, smoothing: 0.6 },
  },
  {
    name: 'pill_exact',
    input: { points: [[0, 0], [200, 0], [200, 100], [0, 100]], radius: 100, smoothing: 0 },
  },
  {
    name: 'pill_smooth',
    input: { points: [[0, 0], [200, 0], [200, 100], [0, 100]], radius: 80, smoothing: 0.9, tension: 0.4 },
  },
  {
    name: 'triangle',
    input: { points: [[0, 0], [300, 40], [120, 260]], radius: 45, smoothing: 0.5 },
  },
  {
    name: 'star_concave',
    input: {
      points: Array.from({ length: 10 }, (_, i) => {
        const R = i % 2 === 0 ? 100 : 40;
        const a = Math.PI * i / 5 - Math.PI / 2;
        return [R * Math.cos(a), R * Math.sin(a)];
      }),
      radius: 12, smoothing: 0.7,
    },
  },
  {
    name: 'zigzag_open',
    input: {
      points: [[0, 0], [100, 80], [200, 0], [300, 80], [400, 0]],
      closed: false, radius: 30, smoothing: 0.8, resolution: 8,
    },
  },
  {
    name: 'per_vertex',
    input: {
      points: [[0, 0], [200, 0], [260, 150], [100, 240], [-60, 150]],
      radius: [10, 30, 50, 70, 90], smoothing: [0, 0.25, 0.5, 0.75, 1],
    },
  },
  {
    name: 'spike',
    input: { points: [[0, 0], [200, 0], [100, 8], [0, 16]], radius: 40, smoothing: 0.6 },
  },
  {
    name: 'radius_zero_mixed',
    input: {
      points: [[0, 0], [200, 0], [200, 100], [0, 100]],
      radius: [0, 40, 0, 40], smoothing: 0.6,
    },
  },
  {
    name: 'flow_square',
    input: {
      points: [[0, 0], [200, 0], [200, 200], [0, 200]],
      radius: 300, smoothing: 0.5, mode: 'flow',
    },
  },
  {
    name: 'flow_zigzag_open',
    input: {
      points: [[120, 420], [290, 220], [460, 420], [630, 220], [800, 420]],
      closed: false, radius: 250, smoothing: 0.7, mode: 'flow', resolution: 8,
    },
  },
];

const out = cases.map(({ name, input }) => {
  const res = kidoCurve(input);
  return {
    name,
    input,
    commands: res.commands,
    cornerF: res.corners.map(c => c.f),
    cornerRhoEff: res.corners.map(c => c.rhoEff),
  };
});

mkdirSync(join(root, 'fixtures'), { recursive: true });
writeFileSync(join(root, 'fixtures', 'expected.json'), JSON.stringify(out, null, 1));
console.log(`fixtures/expected.json: ${out.length} cases, ` +
  out.reduce((a, c) => a + c.commands.length, 0) + ' commands');
