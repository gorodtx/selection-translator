import { useLayoutEffect, useRef, useState, type PointerEvent } from 'react';
import { SlidersHorizontal, Maximize, Minimize, Redo2, Undo2 } from 'lucide-react';
import { Button } from './ui/button';
import { copyImage, cutout, draw, HEIGHT, paint, poseChange, selectedLayer, updateLayer, visible, WIDTH, type Point, type Scene, type Tool } from '@/lib/scene';
import type { Kind } from '@/lib/memory-api';

interface Props {
  scene: Scene;
  active: Kind;
  onActive: (kind: Kind) => void;
  onChange: (scene: Scene) => void;
  undo: () => void;
  redo: () => void;
  canUndo: boolean;
  canRedo: boolean;
}

function point(event: PointerEvent<HTMLCanvasElement>): Point {
  const rect = event.currentTarget.getBoundingClientRect();
  return {
    x: (event.clientX - rect.left) * WIDTH / rect.width,
    y: (event.clientY - rect.top) * HEIGHT / rect.height,
  };
}

const modes = { both: 'Вместе', object: 'Только образ', place: 'Только место', text: 'Без картинки' } as const;

export function SceneEditor({ scene, active, onActive, onChange, undo, redo, canUndo, canRedo }: Props) {
  const target = useRef<HTMLCanvasElement>(null);
  const drag = useRef<{ id: number; start: Point; last: Point; current: Scene; origin: Scene } | null>(null);
  const [tool, setTool] = useState<Tool>('move');
  const [brush, setBrush] = useState(28);
  const [adjusting, setAdjusting] = useState(false);
  const [large, setLarge] = useState(false);
  const [error, setError] = useState('');
  const kind = selectedLayer(scene, active) && visible(scene, active) ? active : scene.objects.length && visible(scene, 'object') ? 'object' : 'place';
  const layer = visible(scene, kind) ? selectedLayer(scene, kind) : undefined;
  const action = kind === 'object' ? tool : 'move';
  useLayoutEffect(() => {
    drag.current = null;
    if (target.current) draw(target.current, scene);
  }, [scene]);

  function start(event: PointerEvent<HTMLCanvasElement>) {
    if (!layer || event.button !== 0 || drag.current) return;
    event.currentTarget.setPointerCapture(event.pointerId);
    const start = point(event);
    const current = action === 'move' ? scene : updateLayer(scene, kind, { ...layer, image: copyImage(layer.image) });
    drag.current = { id: event.pointerId, start, last: start, origin: scene, current };
    if (action !== 'move') {
      paint(current.objects[current.index], start, start, action, brush);
      draw(event.currentTarget, current);
    }
  }
  function move(event: PointerEvent<HTMLCanvasElement>) {
    const gesture = drag.current;
    if (!layer || !gesture || gesture.id !== event.pointerId) return;
    const next = point(event);
    if (action === 'move') {
      gesture.current = poseChange(gesture.origin, kind, {
        x: layer.pose.x + next.x - gesture.start.x,
        y: layer.pose.y + next.y - gesture.start.y,
      });
    } else {
      paint(gesture.current.objects[gesture.current.index], gesture.last, next, action, brush);
    }
    gesture.last = next;
    draw(event.currentTarget, gesture.current);
  }
  function finish(event: PointerEvent<HTMLCanvasElement>, cancel: boolean) {
    const gesture = drag.current;
    if (!gesture || gesture.id !== event.pointerId) return;
    drag.current = null;
    if (cancel) draw(event.currentTarget, scene);
    else if (gesture.current !== scene) onChange(gesture.current);
  }
  function changeMask(remove: boolean) {
    if (!layer) return;
    try {
      const image = remove ? cutout(layer.original) : layer.original;
      onChange(updateLayer(scene, kind, { ...layer, image }));
      setError('');
      setTool('move');
    } catch (error) {
      setError(error instanceof Error ? error.message : 'Не удалось отделить предмет.');
    }
  }

  return <section className={`studio${large ? ' enlarged' : ''}`} aria-label="Редактор сцены">
    <div className="preview">
      <canvas ref={target} width={WIDTH} height={HEIGHT} aria-label="Предпросмотр сцены" tabIndex={layer ? 0 : -1}
        data-tool={action} data-layer={kind} data-mode={scene.mode}
        onPointerDown={start} onPointerMove={move}
        onPointerUp={event => finish(event, false)} onPointerCancel={event => finish(event, true)}
        onLostPointerCapture={event => finish(event, true)}
        onKeyDown={event => {
          if (!layer || event.altKey || event.ctrlKey || event.metaKey) return;
          const directions: Record<string, Point> = {
            ArrowLeft: { x: -1, y: 0 }, ArrowRight: { x: 1, y: 0 },
            ArrowUp: { x: 0, y: -1 }, ArrowDown: { x: 0, y: 1 },
          };
          const delta = directions[event.key];
          if (!delta) return;
          event.preventDefault();
          const step = event.shiftKey ? 20 : 4;
          onChange(poseChange(scene, kind, { x: layer.pose.x + step * delta.x, y: layer.pose.y + step * delta.y }));
        }} />
      {!layer && <p>{scene.mode === 'text' ? 'Карточка без картинки' : 'Выберите образ или место'}</p>}
      <Button size="icon" variant="outline" aria-label={large ? 'Уменьшить сцену' : 'Увеличить сцену'} onClick={() => setLarge(!large)}>
        {large ? <Minimize aria-hidden="true" /> : <Maximize aria-hidden="true" />}
      </Button>
    </div>
    <div className="quick-montage">
      <span>{adjusting ? 'Положение и фон' : 'Можно двигать пальцем'}</span>
      <Button variant="outline" size="sm" aria-expanded={adjusting} aria-controls="editor-tools"
        onClick={() => { setAdjusting(!adjusting); setTool('move'); }}>
        <SlidersHorizontal aria-hidden="true" />{adjusting ? 'Свернуть' : 'Монтаж'}
      </Button>
    </div>
    <div className="tools" id="editor-tools" data-expanded={adjusting}>
      <div className="segments" role="group" aria-label="Состав сцены">
        {(Object.keys(modes) as (keyof typeof modes)[]).map(mode => <button key={mode}
          aria-pressed={scene.mode === mode} disabled={mode !== 'text' && mode !== 'both' && !selectedLayer(scene, mode)}
          onClick={() => onChange({ ...scene, mode })}>{modes[mode]}</button>)}
      </div>
      {layer && <>
        <div className="tools-line">
          <div className="segments" role="group" aria-label="Фокус">
            {(['object', 'place'] as const).map(value => <button key={value} aria-pressed={kind === value}
              disabled={!selectedLayer(scene, value) || !visible(scene, value)} onClick={() => { onActive(value); setTool('move'); }}>
              {value === 'object' ? 'Образ' : 'Место'}
            </button>)}
          </div>
          <Button size="sm" variant="ghost" aria-pressed={layer.pose.mirrored} onClick={() =>
            onChange(poseChange(scene, kind, { mirrored: !layer.pose.mirrored }))}>Отразить</Button>
        </div>
        <label>Масштаб<input type="range" min="0.3" max="3" step="0.01" value={layer.pose.scale}
          onChange={event => onChange(poseChange(scene, kind, { scale: +event.currentTarget.value }))} /></label>
        <label>Поворот<input type="range" min="-180" max="180" value={layer.pose.angle}
          onChange={event => onChange(poseChange(scene, kind, { angle: +event.currentTarget.value }))} /></label>
        {kind === 'object' && <>
          {scene.objects.length > 1 && <div className="tools-line">
            <div className="segments" role="group" aria-label="Слои образа">
              {scene.objects.map((_, index) => <button key={index} aria-pressed={scene.index === index}
                onClick={() => { onChange({ ...scene, index }); setTool('move'); }}>Слой {index + 1}</button>)}
            </div>
            <Button size="sm" variant="ghost" onClick={() => {
              const objects = scene.objects.filter((_, index) => index !== scene.index);
              onChange({ ...scene, objects, index: Math.min(scene.index, objects.length - 1) });
            }}>Убрать слой</Button>
          </div>}
          <div className="tools-line">
            <Button size="sm" variant="outline" onClick={() => changeMask(layer.image === layer.original)}>
              {layer.image === layer.original ? 'Убрать фон' : 'Вернуть фон'}
            </Button>
            <div className="segments" role="group" aria-label="Правка маски">
              <button aria-pressed={tool === 'move'} onClick={() => setTool('move')}>Сдвиг</button>
              <button aria-pressed={tool === 'erase'} onClick={() => setTool('erase')}>Стереть</button>
              <button aria-pressed={tool === 'restore'} onClick={() => setTool('restore')}>Кисть</button>
            </div>
          </div>
          {tool !== 'move' && <label>Размер кисти<input type="range" min="6" max="96" value={brush} onChange={event => setBrush(+event.currentTarget.value)} /></label>}
        </>}
        <p className="tool-hint">{action === 'move' ? 'Перетащите слой или сдвиньте стрелками.' : action === 'erase' ? 'Проведите по лишним участкам.' : 'Проведите по участкам, которые хотите вернуть.'}</p>
      </>}
      {error && <p role="alert">{error}</p>}
      <div className="tools-line">
        <Button size="sm" variant="ghost" disabled={!canUndo} onClick={undo}><Undo2 aria-hidden="true" />Отменить</Button>
        <Button size="sm" variant="ghost" disabled={!canRedo} onClick={redo}><Redo2 aria-hidden="true" />Повторить</Button>
      </div>
    </div>
  </section>;
}
