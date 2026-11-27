// Port of ios/FloodMap/Inundation.swift (docs/PACK_FORMAT.md §13): stage-indexed inundation libraries. For each
// road edge the pack stores the lowest library level that puts it under water (255 never, 254 outside the library).
import { G } from './flood.js';
import { fmt } from './util.js';

/** Current level per source: water = max(latest reading, forecast crest) in the library unit, rounded up to the
 * next mapped level; below the first level - 0.5 ft nothing is under water (index -1). */
export function states(lib, gauges, now = new Date()) {
  return (lib?.sources ?? []).map(s => {
    const g = gauges?.[s.gauge];
    const latest = g ? G.latest(g)?.v ?? null : null, crest = g ? G.crest(g, now)?.v ?? null : null;
    const vals = [latest, crest].filter(v => v != null);
    const stage = vals.length ? Math.max(...vals) : null;
    let water = null;
    if (stage != null) water = s.kind === 'coastal' && s.mhhw_stage != null ? stage - s.mhhw_stage : s.gauge_zero != null ? stage + s.gauge_zero : stage;
    let index = -1;
    const levels = s.levels ?? [];
    if (water != null && levels.length && water > levels[0] - 0.5) {
      index = levels.findIndex(l => l >= water - 0.05);
      if (index < 0) index = levels.length - 1;
    }
    const which = (crest ?? -Infinity) >= (latest ?? -Infinity) ? 'forecast' : 'now';
    const gname = g?.name ? g.name.split(' (')[0] : s.gauge;
    const gaugeText = stage != null ? `${gname} ${which} ${fmt(stage, 1)} ft` : `${s.gauge}: no reading`;
    const levelText = index < 0 ? 'below the lowest mapped level' : s.kind === 'coastal' ? `${fmt(levels[index], 0)} ft above MHHW` : `${fmt(levels[index], 1)} ft`;
    const label = s.kind === 'coastal' ? 'NOAA coastal inundation map' : 'NWS flood inundation map';
    /** Image for the current level: key = level (coastal) or level index (riverine). */
    const image = index >= 0 ? s.images?.[s.kind === 'coastal' ? String(Math.trunc(levels[index])) : String(index)] ?? null : null;
    return { source: s, water, index, gaugeText, levelText, label, image };
  });
}
