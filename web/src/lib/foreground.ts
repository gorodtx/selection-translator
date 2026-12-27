// A small foreground estimator for photos of a single, distinct subject.
// Compare the colours inside the frame to those on the rim, smooth across
// similar neighbours, then keep the strongest connected central component.
// Uncertain estimates and already transparent pictures keep their original.
export function foreground(pixels: Uint8ClampedArray, width: number, height: number) {
  const count = width * height;
  if (width < 24 || height < 24 || count > 192 * 192 || pixels.length !== 4 * count) return;
  const center = new Float32Array(4096);
  const edge = new Float32Array(4096);
  const distance = new Float32Array(count);
  const bins = new Uint16Array(count);
  let rim = 0, middle = 0, transparent = 0;
  for (let i = 0; i < count; i++) {
    const x = Math.abs((i % width + 0.5) * 2 / width - 1);
    const y = Math.abs((Math.floor(i / width) + 0.5) * 2 / height - 1);
    distance[i] = Math.max(x, y);
    const p = i * 4;
    if (pixels[p + 3] < 235) transparent++;
    const bin = ((pixels[p] >> 4) << 8) | ((pixels[p + 1] >> 4) << 4) | (pixels[p + 2] >> 4);
    bins[i] = bin;
    if (distance[i] > .82) { edge[bin]++; rim++; }
    if (distance[i] < .67) { center[bin]++; middle++; }
  }
  if (transparent > count * .01) return;
  // Soften the bin boundary for small exposure and compression differences.
  const odds = new Float32Array(4096);
  for (let i = 0; i < odds.length; i++) {
    let c = center[i] * 4, b = edge[i] * 4;
    for (const step of [1, 16, 256]) {
      const channel = Math.floor(i / step) % 16;
      if (channel > 0) { c += center[i - step]; b += edge[i - step]; }
      if (channel < 15) { c += center[i + step]; b += edge[i + step]; }
    }
    odds[i] = Math.max(-3, Math.min(3, Math.log(((c + 4) * rim) / ((b + 4) * middle))));
  }
  function affinity(i: number, j: number) {
    const dr = pixels[i] - pixels[j], dg = pixels[i + 1] - pixels[j + 1], db = pixels[i + 2] - pixels[j + 2];
    return 1 / (1 + (dr * dr + dg * dg + db * db) / 1350);
  }
  const right = new Float32Array(count), bottom = new Float32Array(count);
  const seed = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    right[i] = i % width !== width - 1 ? affinity(4 * i, 4 * (i + 1)) : 0;
    bottom[i] = i + width < count ? affinity(4 * i, 4 * (i + width)) : 0;
    seed[i] = odds[bins[i]] - .35 - 1.65 * distance[i] ** 5;
  }
  let current = seed.slice(), next = seed.slice();
  for (let round = 0; round < 7; round++) {
    for (let i = width; i < count - width; i++) {
      const total = right[i - 1] + right[i] + bottom[i - width] + bottom[i];
      next[i] = (seed[i] * .36 + current[i - 1] * right[i - 1] + current[i + 1] * right[i]
        + current[i - width] * bottom[i - width] + current[i + width] * bottom[i]) / (.36 + total);
    }
    [next, current] = [current, next];
  }
  const component = new Uint32Array(count);
  const queue = new Uint32Array(count);
  let best = 0, chosen = 0, size = 0, border = 0, runnerUp = 0;
  for (let i = 0; i < count; i++) {
    if (component[i] || current[i] <= 0) continue;
    let score = 0, end = 0, outer = 0;
    const id = i + 1;
    const visit = (n: number) => {
      if (!component[n] && current[n] > 0) {
        component[n] = id;
        queue[end++] = n;
      }
    };
    visit(i);
    for (let head = 0; head < end; head++) {
      const n = queue[head];
      score += Math.min(2, current[n]) * (1 - distance[n] ** 2);
      if (distance[n] > .94) outer++;
      if (n % width) visit(n - 1);
      if (n % width < width - 1) visit(n + 1);
      if (n >= width) visit(n - width);
      if (n + width < count) visit(n + width);
    }
    if (score > best) {
      runnerUp = best;
      best = score;
      chosen = id;
      size = end;
      border = outer;
    } else runnerUp = Math.max(runnerUp, score);
  }
  if (size < count * .055 || size > count * .78 || best < count * .05 || border > size * .065) return;
  const mask = new Uint8ClampedArray(count);
  for (let i = 0; i < count; i++) if (component[i] === chosen) mask[i] = 255;
  return { mask, confident: best > count * .145 && runnerUp < best * .15 && border < size * .025 };
}
