// Small helpers shared by the page and the routing worker. Ported from FloodMapApp.swift (When) and Pack.swift (Geo).

/** printf-style "%.Nf": rounds the exact binary value, ties to even (as Swift's String(format:) does). */
export function fmt(x, d) {
  if (!Number.isFinite(x)) return String(x);
  const neg = x < 0 || Object.is(x, -0);
  const s = Math.abs(x).toFixed(Math.min(100, d + 60)); // exact decimal expansion of the double
  const [ip, fp = ''] = s.split('.');
  let keep = ip + fp.slice(0, d);
  const rest = fp.slice(d);
  const first = rest.charCodeAt(0) - 48;
  const tail = rest.slice(1).replace(/0+$/, '');
  let up = false;
  if (first > 5) up = true;
  else if (first === 5) up = tail.length > 0 || (keep.charCodeAt(keep.length - 1) - 48) % 2 === 1;
  if (up) {
    const a = keep.split('');
    let i = a.length - 1;
    while (i >= 0) { if (a[i] === '9') { a[i] = '0'; i--; } else { a[i] = String.fromCharCode(a[i].charCodeAt(0) + 1); break; } }
    keep = (i < 0 ? '1' : '') + a.join('');
  }
  const intLen = keep.length - d;
  let out = d > 0 ? keep.slice(0, intLen) + '.' + keep.slice(intLen) : keep;
  if (out.startsWith('.')) out = '0' + out;
  const isZero = /^[0.]*$/.test(out);
  return (neg && !isZero ? '-' : neg ? '-' : '') + out;
}

/** Swift .rounded(): half away from zero. */
export const roundAway = x => (x < 0 ? -Math.round(-x) : Math.round(x));
/** Swift Int(x): truncation toward zero. */
export const trunc = x => Math.trunc(x);

export const When = {
  ms: t0 => Math.round(performance.now() - t0),
  isToday(d) { const n = new Date(); return d.getFullYear() === n.getFullYear() && d.getMonth() === n.getMonth() && d.getDate() === n.getDate(); },
  /** "2:14 AM" today, "Tue 2:14 AM" otherwise. */
  short(d) {
    if (!d) return '';
    const t = d.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
    return When.isToday(d) ? t : `${d.toLocaleDateString('en-US', { weekday: 'short' })} ${t}`;
  },
  /** "12 min ago", "3 h ago", "2 days ago". */
  age(d, now = new Date()) {
    if (!d) return '?';
    const s = Math.max(0, (now - d) / 1000);
    if (s < 90) return 'just now';
    if (s < 3600) return `${Math.trunc(s / 60)} min ago`;
    if (s < 86400 * 2) return `${Math.trunc(s / 3600)} h ago`;
    return `${Math.trunc(s / 86400)} days ago`;
  },
  /** ISO 8601 (with or without fractional seconds), or CO-OPS "2026-11-27 06:24" in GMT. */
  parse(s) {
    if (!s) return null;
    if (/^\d{4}-\d\d-\d\d \d\d:\d\d$/.test(s)) return new Date(s.replace(' ', 'T') + ':00Z');
    if (!/T/.test(s)) return null;
    const d = new Date(s);
    return isNaN(d) ? null : d;
  },
  mdy(d) { return d.toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' }); },
};

export const Geo = {
  inRing(p, ring) {
    let inside = false;
    for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      const a = ring[i], b = ring[j];
      if ((a[1] > p[1]) !== (b[1] > p[1]) && p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) inside = !inside;
    }
    return inside;
  },
  /** Metres between two [lon, lat] points (equirectangular; small areas). */
  dist(a, b) {
    const k = Math.cos((a[1] + b[1]) / 2 * Math.PI / 180);
    const dx = (a[0] - b[0]) * 111320 * k, dy = (a[1] - b[1]) * 110540;
    return Math.sqrt(dx * dx + dy * dy);
  },
  /** Metres from a point to a polyline. */
  distToLine(p, line) {
    if (line.length < 2) return line.length ? Geo.dist(p, line[0]) : Infinity;
    const k = Math.cos(p[1] * Math.PI / 180);
    const m = q => [(q[0] - p[0]) * 111320 * k, (q[1] - p[1]) * 110540];
    let best = Infinity;
    for (let i = 0; i < line.length - 1; i++) {
      const [ax, ay] = m(line[i]), [bx, by] = m(line[i + 1]);
      const dx = bx - ax, dy = by - ay, l2 = dx * dx + dy * dy;
      const t = l2 > 0 ? Math.max(0, Math.min(1, -(ax * dx + ay * dy) / l2)) : 0;
      const cx = ax + t * dx, cy = ay + t * dy;
      best = Math.min(best, Math.sqrt(cx * cx + cy * cy));
    }
    return best;
  },
  miles(m) {
    const mi = m / 1609.344;
    return mi < 0.1 ? `${Math.trunc(m * 3.28084 / 10) * 10} ft` : `${fmt(mi, mi < 10 ? 1 : 0)} mi`;
  },
  bearing(a, b) {
    const k = Math.cos(a[1] * Math.PI / 180);
    const ang = Math.atan2((b[0] - a[0]) * k, b[1] - a[1]) * 180 / Math.PI;
    const dirs = ['north', 'northeast', 'east', 'southeast', 'south', 'southwest', 'west', 'northwest'];
    return dirs[Math.trunc((((ang + 360) % 360) + 22.5) / 45) % 8];
  },
};
