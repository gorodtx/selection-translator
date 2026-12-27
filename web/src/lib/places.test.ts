import { describe, expect, it } from 'vitest';
import { LocalPlaces, usableFix } from './places';

function fix(latitude = 33.43215, longitude = -30.22925, accuracy = 8, timestamp = 150_000) {
  return usableFix({ coords: { latitude, longitude, accuracy }, timestamp } as GeolocationPosition, 150_000);
}

describe('local place recognition', () => {
  it('discards stale and uncertain fixes and rounds usable coordinates', () => {
    expect(fix()).toEqual({ lat: 33.432, lon: -30.229 });
    expect(fix(35, 29, 151)).toBeNull();
    expect(fix(35, 29, -1)).toBeNull();
    expect(fix(35, 29, 10, 0)).toBeNull();
    expect(fix(91)).toBeNull();
    expect(fix(Number.NaN)).toBeNull();
  });

  it('only recalls a nearby confirmed name in the current page and can forget it', () => {
    const places = new LocalPlaces();
    const here = fix()!;
    places.remember(here, 'park');
    expect(places.nearest({ ...here, lat: here.lat + .001 })).toBe('park');
    expect(places.nearest({ ...here, lat: here.lat + .01 })).toBe('');
    expect(new LocalPlaces().nearest(here)).toBe('');
    places.remember(here, '  cafe  ');
    expect(places.count).toBe(1);
    expect(places.nearest(here)).toBe('cafe');
    places.clear();
    expect(places.nearest(here)).toBe('');
  });

  it('keeps eight recent places and handles the antimeridian', () => {
    const places = new LocalPlaces();
    for (let i = 0; i < 10; i++) places.remember({ lat: i, lon: 9 }, String(i));
    expect(places.count).toBe(8);
    expect(places.nearest({ lat: 0, lon: 9 })).toBe('');
    places.remember({ lat: 63, lon: 179.999 }, 'shore');
    expect(places.nearest({ lat: 63, lon: -179.999 })).toBe('shore');
  });
});
