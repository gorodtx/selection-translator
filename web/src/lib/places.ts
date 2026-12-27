// Coordinates never enter a card, URL, network request or persistent store.
// The approximate fix lives only in this page's LocalPlaces instance.
export interface Fix { lat: number; lon: number }

export function usableFix(position: GeolocationPosition, now = Date.now()): Fix | null {
  const { latitude, longitude, accuracy } = position.coords;
  if (![latitude, longitude, accuracy, position.timestamp].every(Number.isFinite)
    || accuracy < 0 || accuracy > 150 || Math.abs(position.timestamp - now) > 90_000
    || Math.abs(latitude) > 90 || Math.abs(longitude) > 180) return null;
  return { lat: Math.round(latitude * 1000) / 1000, lon: Math.round(longitude * 1000) / 1000 };
}

function meters(a: Fix, b: Fix) {
  const dx = (a.lon - b.lon + 540) % 360 - 180;
  return 111_195 * Math.hypot(a.lat - b.lat, dx * Math.cos((a.lat + b.lat) * Math.PI / 360));
}

export class LocalPlaces {
  private entries: { fix: Fix; name: string }[] = [];

  nearest(fix: Fix) {
    let best = 151;
    let name = '';
    for (const entry of this.entries) {
      const distance = meters(fix, entry.fix);
      if (distance < best) {
        best = distance;
        name = entry.name;
      }
    }
    return name;
  }

  remember(fix: Fix, name: string) {
    const trimmed = name.trim();
    if (!trimmed) return;
    const remaining = this.entries.filter(entry => meters(fix, entry.fix) > 150);
    this.entries = [{ fix, name: trimmed }, ...remaining].slice(0, 8);
  }

  clear() { this.entries = []; }
  get count() { return this.entries.length; }
}
