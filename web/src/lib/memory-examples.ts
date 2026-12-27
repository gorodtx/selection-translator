import type { Item, Kind } from './memory-api';
import bedroom from '@/assets/memory/bedroom.jpg';
import cafe from '@/assets/memory/cafe.jpg';
import floralCafe from '@/assets/memory/floral-cafe.jpg';
import pillow from '@/assets/memory/pillow.png';
import bolster from '@/assets/memory/bolster.png';
import goose from '@/assets/memory/snow-goose.png';
import greylag from '@/assets/memory/greylag.png';

// A small attributed photographic example can paint immediately. Every search still
// goes to the live providers. URLs are compiled assets, never values from an API.
type Example = Item & { url: string; query: string; kind: Kind; filename: string };
function example(
  id: string, url: string, query: string, kind: Kind, title: string, filename: string,
  author: string, license = 'CC0',
): Example {
  return {
    id: 'example-' + id, url, title, filename, query, kind, author, license,
    source: 'https://commons.wikimedia.org/wiki/File:' + encodeURIComponent(filename.replaceAll(' ', '_')),
  };
}

export const examples = [
  example('pillow', pillow, 'pillow', 'object', 'Подушка', 'Soft pillow on a comfortable bed.JPG', 'PenCooper93', 'CC BY-SA 3.0'),
  example('bolster', bolster, 'pillow', 'object', 'Подушка-валик', 'Throw Pillow.JPG', 'Scrumshus', 'Public domain'),
  example('bedroom', bedroom, 'bedroom', 'place', 'Спальня', 'Bedroom-TT.jpg', 'GregoryButler'),
  example('snow', goose, 'goose', 'object', 'Белый гусь', 'IMGP5370Snow goose (Anser caerulescens), white morph.jpg', 'Hobbyfotowiki'),
  example('greylag', greylag, 'goose', 'object', 'Серый гусь', 'Greylag-goose-63088.jpg', 'WikiImages'),
  example('cafe', cafe, 'cafe interior', 'place', 'Стол у окна', 'Interior of 1UP Cafe 2024-02-18.jpg', 'Andy Li'),
  example('floral', floralCafe, 'cafe interior', 'place', 'У стойки', 'Interior of Floral Cafe 2026-02-25.jpg', 'Andy Li'),
];

export function starterItems(query: string, kind: Kind) {
  return examples.filter(item => item.kind === kind && item.query === query.toLowerCase().trim());
}

export function exampleFor(id?: string) {
  return examples.find(item => item.id === id);
}
