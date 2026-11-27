// Port of ios/FloodMap/Say.swift: ready-to-speak sentences built in code. Every assistant tool returns one
// `say` line; the model only picks and joins them, so numbers, units and labels match the iPhone app.
import { fmt, roundAway } from './util.js';

const cap = s => s.charAt(0).toUpperCase() + s.slice(1);

export const Depth = {
  adultFt: 5.75, // 5'9"
  doorFt: 80 / 12,
  /** Body landmarks for a 5'9" adult, feet above ground (Remote Config "depth_bands" can replace them). */
  marks: [['ankle', 0.4], ['knee', 1.6], ['waist', 3.3], ['chest', 4.2], ['shoulder', 4.7], ['neck', 5.0], ['head', 5.75]].map(([name, ft]) => ({ name, ft })),

  /** Where the water reaches on a 5'9" adult. A landmark is the upper bound of its band. */
  band(ft) {
    if (ft < 0.05) return 'Dry at ground level';
    const m = Depth.marks;
    for (let i = 0; i < m.length; i++) {
      if (ft <= m[i].ft) {
        if (i === 0) return `${cap(m[0].name)}-deep`;
        if (m[i].name === 'head') return `${cap(m[i - 1].name)}-deep, over the mouth`;
        return `${cap(m[i - 1].name)} to ${m[i].name}-deep`;
      }
    }
    return "Over an adult's head";
  },
  phrase(ft) { return ft < 0.05 ? 'Dry at ground level' : `${Depth.feet(ft)}: ${Depth.band(ft).toLowerCase()} on an adult`; },
  feet(ft) {
    if (ft < 1 && ft > 0) return `${roundAway(ft * 12)} in`;
    return `${fmt(ft, 1)} ft`;
  },
  /** One line on cars, from NWS Turn Around Don't Drown numbers. */
  carLine(ft) {
    if (ft >= 2) return '2 ft of moving water carries away most vehicles, even SUVs and pickups.';
    if (ft >= 1) return '1 ft of moving water floats most cars.';
    if (ft >= 0.5) return '6 in of water reaches the bottom of most cars: stalling, loss of control.';
    return null;
  },
};

export const Say = {
  /** Miles with a fixed format: "0.48 mi" under 1 mile, "2.3 mi" above. */
  mi(meters) {
    const m = meters / 1609.344;
    return m < 0.05 ? 'under 0.1 mi' : `${fmt(m, m < 1 ? 2 : 1)} mi`;
  },
  minutes(seconds) { return `about ${Math.max(1, roundAway(seconds / 60))} min`; },

  /** my_zone. `alerts` are pre-formatted "Coastal Flood Warning until 6:00 AM". */
  zone({ zone, subtype = '', bfe, alerts = [], urgent = false }) {
    let s;
    const z = (zone ?? '').toUpperCase(), sub = (subtype ?? '').toUpperCase();
    const bfeText = bfe != null ? ` Base flood elevation ${fmt(bfe, 0)} ft.` : '';
    if (zone == null) s = 'There is no FEMA flood zone data for this spot.';
    else if (sub.includes('FLOODWAY')) s = `You're in the regulatory floodway of zone ${z}, where floodwater is deepest and fastest (high risk).${bfeText}`;
    else if (z.startsWith('V')) s = `You're in zone ${z}, the 1%-a-year coastal flood zone with waves (high risk).${bfeText}`;
    else if (z.startsWith('A')) s = `You're in zone ${z}, the 1%-a-year flood zone (high risk).${bfeText}`;
    else if (z === 'X' && sub.includes('0.2')) s = "You're in zone X (shaded), the 0.2%-a-year (500-year) flood area (moderate risk).";
    else if (z === 'X') s = "You're in zone X, minimal flood risk on FEMA's map.";
    else s = `You're in FEMA zone ${z}.`;
    s += alerts.length === 0 ? ' No flood alert is active here.' : ` Active: ${alerts.join('; ')}.`;
    if (urgent) s += ' ' + Say.urgentLine;
    return s;
  },

  urgentLine: 'Get to higher ground now; call 911 if you are in danger.',

  /** 911 / higher ground only when a warning is active here AND water now or forecast reaches knee-deep. */
  urgent({ warningActive, depthNowOrForecast, askedForHelp }) {
    return askedForHelp || (warningActive && (depthNowOrForecast ?? 0) >= 1.6);
  },

  /** water_height_at_me: scenario depths only, never gauge stages. [{label, depth}] */
  water(scenarios) {
    return scenarios.map(({ label, depth: d }) => {
      if (d == null) return `${label}: no estimate here`;
      if (d < 0.05) return `${label}: dry here (water stays ${Depth.feet(-d)} below ground)`;
      return `${label}: about ${Depth.feet(d)} at this spot (${Depth.band(d).toLowerCase()} on an adult)`;
    }).join('; ') + '.';
  },

  /** nearest_shelter. */
  shelter({ name, straightMeters, bearing, roadMeters, open, inFloodArea, floodZone = null, org = null, skipped = null }) {
    let s = `Nearest shelter: ${name}, ${Say.mi(straightMeters)} away (straight line) to the ${bearing}`;
    if (roadMeters != null) s += `, ${Say.mi(roadMeters)} by road`;
    s += open ? '; reported OPEN by FEMA' : '; a designated shelter, not reported open by FEMA; call 211 to confirm';
    if (org) s += ` (run by ${org})`;
    s += '.';
    if (floodZone) s += ` Warning: it is in FEMA flood zone ${floodZone}.`;
    else if (inFloodArea) s += ' FEMA lists this site in a flood or surge area.';
    if (skipped) s += ` ${skipped}`;
    return s;
  },

  /** Route card summary and the route tool's sentence (same logic, so the card never contradicts the counts). */
  route({ to, meters, seconds, mode, blocked, zone, avoided, why = '', underwaterAvoided = 0, underwaterUsed = 0, inund = '' }) {
    const pl = n => (n === 1 ? '' : 's');
    let s = `${to}: ${Say.mi(meters)} by road, ${Say.minutes(seconds)} ${mode === 'walk' ? 'walking' : 'driving'}`;
    if (inund) {
      // inundation map in use: only streets the map puts under water count as flooded.
      // Anything still under water on the chosen route is said first and plainly.
      if (underwaterUsed > 0) {
        s += `. ⚠ It crosses ${underwaterUsed} street segment${pl(underwaterUsed)} forecast to be underwater at the crest; no dry way exists (${inund})`;
        if (underwaterAvoided > 0) s += `. It avoids ${underwaterAvoided} other${pl(underwaterAvoided)}`;
      } else if (underwaterAvoided > 0) {
        s += `, avoids ${underwaterAvoided} street segment${pl(underwaterAvoided)} forecast to be underwater at the crest (${inund})`;
      } else {
        s += `, no street on this route is forecast underwater (${inund})`;
      }
      if (underwaterUsed === 0 && zone > 0) s += `; ${zone} segment${pl(zone)} in a FEMA flood zone but not forecast underwater`;
      return s + '.' + (why ? ` ${why}` : '');
    }
    if (blocked > 0) {
      s += avoided > 0
        ? `, avoids ${avoided} flooded road segment${pl(avoided)} but still passes ${blocked} that may be flooded (no fully dry way exists)`
        : `, passes ${blocked} road segment${pl(blocked)} that may be flooded (no fully dry way exists)`;
    } else if (avoided > 0) {
      s += `, avoids ${avoided} flooded road segment${pl(avoided)}`;
      if (zone > 0) s += `; ${zone} segment${pl(zone)} still in a FEMA flood zone`;
    } else if (zone > 0) {
      s += `, passes ${zone} segment${pl(zone)} in a FEMA flood zone (no active flooding reported there)`;
    } else {
      s += ', no flooded or flood-zone segments';
    }
    return s + '.' + (why ? ` ${why}` : '');
  },

  /** gauge_status: stages are labelled as gauge stage, never as depth. */
  gauge({ name, nowStage, crestStage, crestWhen, floodStage, category }) {
    let s = `${name}: gauge stage`;
    if (nowStage != null) s += ` ${fmt(nowStage, 1)} ft now`;
    if (crestStage != null) s += `, forecast crest ${fmt(crestStage, 1)} ft${crestWhen ? ` (${crestWhen})` : ''}`;
    if (floodStage != null) s += `; flood stage is ${fmt(floodStage, 1)} ft`;
    return s + ` (${category.toLowerCase()}). Gauge stage is the river or tide height at the gauge, not the depth at your spot.`;
  },
};
