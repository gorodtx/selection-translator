import { describe, expect, it } from 'vitest';
import { foreground } from './foreground';

function frame(object: (x: number, y: number) => boolean, transparent = false) {
  const data = new Uint8ClampedArray(128 * 96 * 4);
  for (let i = 0; i < 128 * 96; i++) {
    const x = i % 128, y = Math.floor(i / 128);
    const shade = ((x * 101 + y * 31) % 70);
    const rgba = object(x, y) ? [225, 141 + shade, 57, 255] : [28 + shade, 62, 120 + shade, transparent ? 0 : 255];
    data.set(rgba, i * 4);
  }
  return data;
}

describe('foreground selection', () => {
  it('separates a central subject on a textured background without altering the input', () => {
    const data = frame((x, y) => ((x - 63) / 35) ** 2 + ((y - 48) / 28) ** 2 < 1);
    const input = data.slice();
    const result = foreground(data, 128, 96);
    expect(result?.confident).toBe(true);
    expect(result?.mask[48 * 128 + 63]).toBe(255);
    expect(result?.mask[3 * 128 + 64]).toBe(0);
    expect(result?.mask.filter(v => v > 0).length).toBeGreaterThan(2900);
    expect(data.every((val, i) => val === input[i])).toBe(true);
  });

  it('preserves transparency and avoids selecting random texture or a duplicate subject automatically', () => {
    expect(foreground(frame(() => false), 128, 96)).toBeUndefined();
    expect(foreground(frame((x, y) => x > 40 && y > 30, true), 128, 96)).toBeUndefined();
    const two = frame((x, y) => Math.abs(y - 48) < 22 && Math.abs(Math.abs(x - 64) - 25) < 14);
    expect(foreground(two, 128, 96)?.confident).not.toBe(true);
  });
});
