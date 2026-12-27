import type { Item, Kind } from './memory-api';
import { foreground } from './foreground';

export const WIDTH = 720;
export const HEIGHT = 480;
export type Mode = 'both' | Kind | 'text';
export type Tool = 'move' | 'erase' | 'restore';
export interface Point { x: number; y: number }
export interface Pose extends Point { scale: number; angle: number; mirrored: boolean }
export interface Layer {
  original: HTMLCanvasElement;
  image: HTMLCanvasElement;
  pose: Pose;
  item?: Item;
}
export interface Scene { objects: Layer[]; index: number; place?: Layer; mode: Mode }
export interface Card { scene: Scene; preview: HTMLCanvasElement; hint: string; meaning: string; pos: string; placeQuery: string }

export function canvas(width = WIDTH, height = HEIGHT) {
  const image = document.createElement('canvas');
  image.width = width;
  image.height = height;
  return image;
}

function context(image: HTMLCanvasElement) {
  const ctx = image.getContext('2d');
  if (!ctx) throw new Error('В этом браузере нет поддержки холста.');
  return ctx;
}

export async function decodeImage(file: Blob) {
  if (!/^(image\/(jpeg|png|webp))$/.test(file.type) || file.size > 5 * 1024 * 1024) {
    throw new Error('Выберите JPEG, PNG или WebP до 5 МиБ.');
  }
  const bitmap = await createImageBitmap(file).catch(() => {
    throw new Error('Картинка повреждена. Попробуйте другую.');
  });
  try {
    if (bitmap.width * bitmap.height > 16_000_000) throw new Error('Картинка слишком большая. Выберите фото до 16 Мп.');
    const ratio = Math.min(1, 960 / Math.max(bitmap.width, bitmap.height));
    const image = canvas(Math.max(1, Math.round(bitmap.width * ratio)), Math.max(1, Math.round(bitmap.height * ratio)));
    context(image).drawImage(bitmap, 0, 0, image.width, image.height);
    return image;
  } finally {
    bitmap.close();
  }
}

export function selectedLayer(scene: Scene, kind: Kind) {
  return kind === 'place' ? scene.place : scene.objects[scene.index];
}

export function updateLayer(scene: Scene, kind: Kind, layer: Layer): Scene {
  if (kind === 'place') return { ...scene, place: layer };
  const objects = scene.objects.slice();
  objects[scene.index] = layer;
  return { ...scene, objects };
}

export function replaceLayer(scene: Scene, kind: Kind, image: HTMLCanvasElement, item?: Item, append = false): Scene {
  const index = append ? scene.objects.length : scene.index;
  const pose = (append ? undefined : selectedLayer(scene, kind))?.pose
    ?? { x: WIDTH * (append ? 0.7 : 0.5), y: HEIGHT / 2, scale: append ? 0.6 : 1, angle: 0, mirrored: false };
  const mode = scene.mode === 'text' ? 'both' : scene.mode;
  return updateLayer({ ...scene, mode, index }, kind, { image, original: image, pose, item });
}

export function visible(scene: Scene, kind: Kind) {
  return scene.mode === 'both' || scene.mode === kind;
}

function ratio(layer: Layer, kind: Kind) {
  const { width, height } = layer.image;
  const base = kind === 'object'
    ? Math.min(WIDTH / width, HEIGHT / height) * 0.62
    : Math.max(WIDTH / width, HEIGHT / height);
  return layer.pose.scale * base;
}

export function draw(target: HTMLCanvasElement, scene: Scene) {
  const ctx = context(target);
  ctx.clearRect(0, 0, WIDTH, HEIGHT);
  if (scene.mode === 'text') return;
  ctx.fillStyle = '#e6ecf2';
  ctx.fillRect(0, 0, WIDTH, HEIGHT);
  function render(layer: Layer, kind: Kind) {
    const { pose, image } = layer;
    const size = ratio(layer, kind);
    ctx.save();
    ctx.translate(pose.x, pose.y);
    ctx.rotate(pose.angle * Math.PI / 180);
    ctx.scale(pose.mirrored ? -size : size, size);
    ctx.drawImage(image, -image.width / 2, -image.height / 2);
    ctx.restore();
  }
  if (scene.place && visible(scene, 'place')) render(scene.place, 'place');
  if (visible(scene, 'object')) scene.objects.forEach(layer => render(layer, 'object'));
}

export function imagePoint(point: Point, layer: Layer): Point {
  const { pose, image } = layer;
  const angle = -pose.angle * Math.PI / 180;
  const dx = (point.x - pose.x) / ratio(layer, 'object');
  const dy = (point.y - pose.y) / ratio(layer, 'object');
  return {
    x: image.width / 2 + (pose.mirrored ? -1 : 1) * (dx * Math.cos(angle) - dy * Math.sin(angle)),
    y: image.height / 2 + dx * Math.sin(angle) + dy * Math.cos(angle),
  };
}

export function copyImage(source: HTMLCanvasElement) {
  const image = canvas(source.width, source.height);
  context(image).drawImage(source, 0, 0);
  return image;
}

export function isolateSubject(source: HTMLCanvasElement, strict = true) {
  const scale = Math.min(1, 176 / Math.max(source.width, source.height));
  const width = Math.max(1, Math.round(source.width * scale));
  const height = Math.max(1, Math.round(source.height * scale));
  const small = canvas(width, height);
  const ctx = context(small);
  ctx.drawImage(source, 0, 0, width, height);
  const sample = ctx.getImageData(0, 0, width, height);
  const result = foreground(sample.data, width, height);
  if (!result || (strict && !result.confident)) return;
  for (let i = 0; i < result.mask.length; i++) sample.data[i * 4 + 3] = result.mask[i];
  ctx.putImageData(sample, 0, 0);
  const masked = copyImage(source);
  const output = context(masked);
  output.globalCompositeOperation = 'destination-in';
  output.drawImage(small, 0, 0, source.width, source.height);
  output.globalCompositeOperation = 'source-over';
  return masked;
}

// For irregular backgrounds try a connected subject. The border flood fill
// remains available for flat artwork. Keep the original for brush corrections.
export function cutout(source: HTMLCanvasElement) {
  const isolated = isolateSubject(source, false);
  if (isolated) return isolated;
  const image = copyImage(source);
  const ctx = context(image);
  const { width, height } = image;
  const pixels = ctx.getImageData(0, 0, width, height);
  const { data } = pixels;
  const queue = new Uint32Array(width * height);
  const seen = new Uint8Array(queue.length);
  const corners = [0, width - 1, width * (height - 1), width * height - 1];
  let end = 0;
  function visit(index: number) {
    if (seen[index]) return;
    seen[index] = 1;
    const p = index * 4;
    if (data[p + 3] && !corners.some(corner => {
      const start = corner * 4;
      return Math.abs(data[p] - data[start]) + Math.abs(data[p + 1] - data[start + 1])
        + Math.abs(data[p + 2] - data[start + 2]) < 88;
    })) return;
    data[p + 3] = 0;
    queue[end++] = index;
  }
  for (let x = 0; x < width; x++) {
    visit(x);
    visit(width * (height - 1) + x);
  }
  for (let y = 0; y < height; y++) {
    visit(y * width);
    visit(y * width + width - 1);
  }
  for (let i = 0; i < end; i++) {
    const next = queue[i];
    if (next % width) visit(next - 1);
    if (next % width !== width - 1) visit(next + 1);
    if (next >= width) visit(next - width);
    if (next < width * (height - 1)) visit(next + width);
  }
  if (end === queue.length) throw new Error('Не удалось отделить предмет. Попробуйте ластик.');
  ctx.putImageData(pixels, 0, 0);
  return image;
}

export function paint(layer: Layer, from: Point, to: Point, tool: Tool, brush: number) {
  const ctx = context(layer.image);
  const start = imagePoint(from, layer);
  const end = imagePoint(to, layer);
  ctx.save();
  ctx.lineWidth = brush / ratio(layer, 'object');
  ctx.lineCap = 'round';
  ctx.beginPath();
  ctx.moveTo(start.x, start.y);
  ctx.lineTo(end.x + 0.01, end.y);
  if (tool === 'restore') {
    ctx.strokeStyle = ctx.createPattern(layer.original, 'no-repeat')!;
  } else {
    ctx.globalCompositeOperation = 'destination-out';
  }
  ctx.stroke();
  ctx.restore();
}

export function poseChange(scene: Scene, kind: Kind, changes: Partial<Pose>): Scene {
  const layer = selectedLayer(scene, kind);
  if (!layer) return scene;
  const pose = { ...layer.pose, ...changes };
  pose.x = Math.min(WIDTH, Math.max(0, pose.x));
  pose.y = Math.min(HEIGHT, Math.max(0, pose.y));
  pose.scale = Math.min(3, Math.max(0.3, pose.scale));
  return updateLayer(scene, kind, { ...layer, pose });
}
