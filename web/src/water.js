// "Water vs person": a 5'9" adult, a car and a doorway drawn to scale with the water level (port of WaterView.swift).
import { Depth } from './say.js';

export function waterFigure(depth, known, W = 360, H = 300) {
  const maxFt = Math.max(8, Math.min(depth + 1.5, 22));
  const top = 14, bottom = 26;
  const ppf = (H - top - bottom) / maxFt;
  const groundY = H - bottom;
  const y = ft => groundY - ft * ppf;
  const o = [];
  o.push(`<rect x="0" y="${groundY}" width="${W}" height="${bottom}" fill="#474747"/>`);
  // doorway 6'8" x 3'
  const doorW = Math.min(3 * ppf, W * 0.15), doorX = 40;
  o.push(`<rect x="${doorX}" y="${y(Depth.doorFt)}" width="${doorW}" height="${Depth.doorFt * ppf}" fill="none" stroke="#a2845e" stroke-width="4"/>`);
  o.push(`<circle cx="${doorX + doorW - 0.375 * ppf}" cy="${y(3.2) + 0.125 * ppf}" r="${0.125 * ppf}" fill="#a2845e"/>`);
  // person 5'9"
  const px = W * 0.40, c = '#ebebeb', headD = 0.78 * ppf;
  o.push(`<g aria-hidden="true"><circle cx="${px}" cy="${y(Depth.adultFt) + headD / 2}" r="${headD / 2}" fill="${c}"/>`);
  o.push(`<rect x="${px - 0.12 * ppf}" y="${y(5.0)}" width="${0.24 * ppf}" height="${0.2 * ppf}" rx="2" fill="${c}"/>`);
  o.push(`<rect x="${px - 0.7 * ppf}" y="${y(4.85)}" width="${1.4 * ppf}" height="${1.95 * ppf}" rx="${0.3 * ppf}" fill="${c}"/>`);
  for (const s of [-1, 1]) {
    o.push(`<line x1="${px + s * 0.72 * ppf}" y1="${y(4.65)}" x2="${px + s * 0.95 * ppf}" y2="${y(2.6)}" stroke="${c}" stroke-width="${0.32 * ppf}" stroke-linecap="round"/>`);
    o.push(`<line x1="${px + s * 0.33 * ppf}" y1="${y(2.95)}" x2="${px + s * 0.4 * ppf}" y2="${y(0.12)}" stroke="${c}" stroke-width="${0.42 * ppf}" stroke-linecap="round"/>`);
  }
  o.push(`<text x="${px}" y="${y(Depth.adultFt) - 5}" text-anchor="middle" class="fig-b">5'9"</text></g>`);
  // car: heights to scale (sedan ~4.8 ft, wheels ~2 ft); length shortened to fit
  const carL = Math.min(14 * ppf, W * 0.31), carX = W * 0.67, body = '#d93333';
  o.push(`<rect x="${carX}" y="${y(3.1)}" width="${carL}" height="${2.2 * ppf}" rx="${0.5 * ppf}" fill="${body}"/>`);
  o.push(`<path d="M${carX + carL * 0.22},${y(3.1)} L${carX + carL * 0.34},${y(4.75)} L${carX + carL * 0.70},${y(4.75)} L${carX + carL * 0.82},${y(3.1)} Z" fill="${body}" fill-opacity="0.85"/>`);
  const wd = 2.1 * ppf;
  for (const fx of [0.2, 0.8]) {
    o.push(`<circle cx="${carX + carL * fx}" cy="${groundY - wd / 2}" r="${wd / 2}" fill="#1a1a1a"/><circle cx="${carX + carL * fx}" cy="${groundY - wd / 2}" r="${wd / 4}" fill="#999"/>`);
  }
  // water
  if (known && depth > 0.01) {
    const wy = y(depth);
    let d = `M0,${wy}`;
    for (let x = 0; x < W; x += 18) d += ` Q${x + 9},${wy - 4} ${x + 18},${wy}`;
    d += ` L${W},${groundY} L0,${groundY} Z`;
    o.push(`<defs><linearGradient id="wg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="rgb(64,166,255)" stop-opacity="0.75"/><stop offset="1" stop-color="rgb(13,64,153)" stop-opacity="0.85"/></linearGradient></defs>`);
    o.push(`<path class="water" d="${d}" fill="url(#wg)"/><line x1="0" y1="${wy}" x2="${W}" y2="${wy}" stroke="#00e5ff" stroke-width="2"/>`);
  }
  // body markers: every landmark gets a tick; a label is skipped when it would overlap the one below it
  let lastLabelY = Infinity;
  for (const mk of Depth.marks) {
    const yy = y(mk.ft);
    o.push(`<line x1="${px - 0.9 * ppf}" y1="${yy}" x2="${px + 1.3 * ppf}" y2="${yy}" stroke="rgba(255,255,255,0.55)" stroke-dasharray="3 3"/>`);
    if (lastLabelY - yy >= 11) { o.push(`<text x="${px + 1.35 * ppf}" y="${yy + 4}" class="fig-s">${mk.name}</text>`); lastLabelY = yy; }
  }
  const fy = y(1);
  o.push(`<line x1="${carX - 6}" y1="${fy}" x2="${carX + carL + 6}" y2="${fy}" stroke="rgba(255,153,0,0.9)" stroke-width="1.5" stroke-dasharray="4 3"/>`);
  o.push(`<text x="${carX + carL / 2}" y="${fy - 5}" text-anchor="middle" class="fig-o">1 ft: car floats</text>`);
  // ruler
  const rx = 30;
  o.push(`<line x1="${rx}" y1="${groundY}" x2="${rx}" y2="${y(maxFt)}" stroke="rgba(255,255,255,0.6)"/>`);
  const stepFt = maxFt > 12 ? 4 : 2;
  for (let f = 0; f <= maxFt; f += stepFt) {
    o.push(`<line x1="${rx}" y1="${y(f)}" x2="${rx + 6}" y2="${y(f)}" stroke="rgba(255,255,255,0.6)"/><text x="${rx - 3}" y="${y(f) + 4}" text-anchor="end" class="fig-r">${f} ft</text>`);
  }
  o.push(`<text x="40" y="${groundY + 17}" class="fig-g">ground</text>`);
  return `<svg viewBox="0 0 ${W} ${H}" width="100%" role="img" aria-hidden="true" class="figure">${o.join('')}</svg>`;
}
