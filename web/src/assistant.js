// Port of Assistant.swift for the web: the same tools over local data, each returning a code-built `say` sentence
// (say.js), so web answers match the iPhone's. Hybrid through Firebase AI Logic:
//  - ON DEVICE: Gemini Nano in Chrome (InferenceMode.PREFER_ON_DEVICE). Chrome's on-device model has no function
//    calling, so it classifies the question into one tool (JSON constrained output) and the app returns that
//    tool's sentence word for word.
//  - CLOUD: gemini-3.5-flash-lite with real function calling; the model only joins the tool sentences.
//  - DATA ONLY: no model at all -> keyword routing (Assistant.rules), the app never goes silent.
import { getGenerativeModel, InferenceMode, Schema } from 'firebase/ai';
import { ai, cloudEnabled } from './cloud.js';
import { store, settings } from './store.js';
import { Say } from './say.js';
import { Geo, When } from './util.js';
import { shelterTitle, shelterInFlood, shelterInZone, shelterOrg, G, CAT_LABEL } from './flood.js';

export const SOURCE = { device: 'ON DEVICE', cloud: 'CLOUD', rules: 'ON DEVICE · DATA ONLY' };
export const EXAMPLES = ['Am I in a flood zone?', 'How deep could it get here?', "Where's the nearest shelter?", 'How do I get there safely?', 'Is the river rising?', 'What should I do now?'];

const SCEN_LABEL = { base: '100-year flood', forecast: 'forecast crest', now: 'water now', record: 'record crest' };
const SITUATIONS = ['general', 'driving', 'trapped', 'evacuating', 'after'];

const TOOL_DOCS = {
  my_zone: 'FEMA flood zone and risk at the user\'s spot, ground elevation, and active NWS flood alerts there.',
  water_height_at_me: 'How deep flood water could get at the user\'s spot (feet, and compared with an adult 5\'9"), for the FEMA 100-year flood, the NWS forecast crest, the water level now, or the record crest, with method and uncertainty.',
  nearest_shelter: 'Nearest emergency shelters to the user: name, distance, direction, address, whether FEMA reports them open, and flood-area warnings.',
  gauge_status: 'NOAA river and tide gauges near the user: water level now, forecast crest, flood category, and what NWS says happens at that level.',
  what_to_do: 'Official flood safety actions (NWS, FEMA, Ready.gov) for the user\'s situation.',
  route: "Directions between two places that avoid flooded roads and FEMA flood zones, computed on this device from the saved road map. Use for 'how do I get to', 'route to the shelter', 'safe way to'.",
};

/** Facts for one question, built from local data (Assistant.context). */
export function context(question = '') {
  const r = store.report;
  const here = store.alertsHere;
  const warning = here.some(a => /flood/i.test(a.event) && /warning/i.test(a.event));
  const nf = [r?.scenario('now')?.depthFt, r?.scenario('forecast')?.depthFt].filter(v => v != null);
  const q = question.toLowerCase();
  const asked = ['help', 'trapped', 'emergency', '911', 'danger', 'drowning', 'stuck'].some(w => q.includes(w));
  const urgent = Say.urgent({ warningActive: warning, depthNowOrForecast: nf.length ? Math.max(...nf) : null, askedForHelp: asked });
  const alerts = here.filter(a => /flood/i.test(a.event)).slice(0, 2).map(a => { const e = When.parse(a.ends) ?? When.parse(a.expires); return `${a.event}${e ? ' until ' + When.short(e) : ''}`; });
  const zone = Say.zone({ zone: r?.zone?.zone ?? null, subtype: r?.zone?.subtype ?? '', bfe: r?.bfe?.ft ?? r?.zone?.bfe ?? null, alerts, urgent });
  const water = r ? Say.water(['base', 'forecast', 'now', 'record'].map(k => ({ label: SCEN_LABEL[k], depth: r.scenario(k)?.depthFt ?? null }))) : 'No location yet.';
  let shelters = 'No shelter data for this spot.';
  const p = store.point;
  const first = store.nearestShelters(1)[0];
  if (p && first) {
    const [sh, m] = first;
    shelters = Say.shelter({ name: shelterTitle(sh), straightMeters: m, bearing: Geo.bearing(p, [sh.lon, sh.lat]), roadMeters: null, open: sh.open, inFloodArea: shelterInFlood(sh),
      floodZone: shelterInZone(sh) ? sh.fld_zone : null, org: shelterOrg(sh) });
  }
  const gs = (r?.gauges ?? []).slice(0, 2).map(({ gauge: g }) => { const c = G.crest(g); const cd = c && When.parse(c.t);
    return Say.gauge({ name: g.name, nowStage: G.latest(g)?.v ?? null, crestStage: c?.v ?? null, crestWhen: cd ? When.short(cd) : null, floodStage: g.categories?.minor ?? null, category: CAT_LABEL[G.worst(g)] }); });
  const gauges = gs.length ? gs.join(' ') : 'No gauges near this spot in the saved data.';
  const g = store.guidance;
  const lead = urgent ? Say.urgentLine + ' ' : '';
  const todo = {
    general: lead + (g?.now.slice(1, 3).join(' ') ?? '') + ' ' + (g?.facts[0] ?? ''),
    driving: (g?.driving.slice(0, 2).join(' ') ?? '') + ' ' + (g?.facts[2] ?? ''),
    trapped: Say.urgentLine + ' ' + (g?.trapped.slice(0, 2).join(' ') ?? ''),
    evacuating: lead + (g?.now[0] ?? '') + ' ' + (g?.driving[0] ?? ''),
    after: (g?.water ?? []).slice(0, 2).join(' '),
  };
  const regionName = r?.region ? ', ' + r.region.name : '';
  return { place: store.spotLabel + regionName, zone, water, shelters, gauges, todo, online: store.online };
}

/** Shelter sentence with straight-line AND road distance (nearest by flood-avoiding route). */
async function shelterSay() {
  const p = store.point; if (!p) return null;
  const r = await store.routeToNearestShelter(p, store.spotLabel, 'drive');
  const sh = r?.shelter; if (!sh) return null;
  const k = store.lastSkippedInZone;
  return Say.shelter({ name: shelterTitle(sh), straightMeters: Geo.dist(p, r.to), bearing: Geo.bearing(p, r.to), roadMeters: r.meters, open: sh.open, inFloodArea: shelterInFlood(sh),
    floodZone: shelterInZone(sh) ? sh.fld_zone : null, org: shelterOrg(sh), skipped: k > 0 ? `Skipped ${k} closer site${k === 1 ? '' : 's'} in a FEMA flood zone.` : null });
}

/** Route tool (Router.toolRoute). */
async function toolRoute(from, to, mode) {
  const m = (mode ?? '').toLowerCase() === 'walk' ? 'walk' : 'drive';
  const start = await store.resolve(from || 'here');
  if (!start) return `I could not find the start '${from}' on the saved maps.`;
  let res;
  if (!to || /shelter/i.test(to)) res = await store.routeToNearestShelter(start.p, start.name, m);
  else {
    const dest = await store.resolve(to);
    if (!dest) return `I could not find '${to}' on the saved maps.`;
    res = await store.routeTo({ from: start.p, fromName: start.name, to: dest.p, toName: dest.name, mode: m });
  }
  if (!res) return store.routeError ?? 'No route found.';
  const steps = res.steps.slice(0, 3).map(s => (s.meters > 0 ? `${s.text} for ${Say.mi(s.meters)}` : s.text)).join('; ');
  return 'Route to ' + res.summary + ` First steps: ${steps}. The route is on the Map tab.`;
}

async function runTool(name, args, c, log) {
  log.push(name + (args?.scenario ? `(${args.scenario})` : args?.situation ? `(${args.situation})` : ''));
  switch (name) {
    case 'my_zone': return c.zone;
    case 'water_height_at_me': return c.water;
    case 'nearest_shelter': return (await shelterSay()) ?? c.shelters;
    case 'gauge_status': return c.gauges;
    case 'what_to_do': return c.todo[args?.situation] ?? c.todo.general ?? '';
    case 'route': return toolRoute(args?.from ?? 'here', args?.to ?? 'nearest shelter', args?.mode ?? 'drive');
    default: return c.zone;
  }
}

function instructions(c) {
  return `You are HighGround, a flood safety assistant on a phone or laptop, used during floods, often with no internet.
The user is at: ${c.place}.
Call the tool that answers the question. Each tool returns ready sentences.
Answer with the relevant tool sentence or sentences copied word for word, joined if needed.
Do not change, round, convert or add any number, and do not add advice that no tool gave.
Answer the question first. Plain text, no lists, no markdown.`;
}

// ---------- models ----------

const S = Schema;
const spot = S.object({ properties: { place: S.string({ description: 'Leave empty. The app always uses the user\'s current spot.' }) }, optionalProperties: ['place'] });
const functionDeclarations = [
  { name: 'my_zone', description: TOOL_DOCS.my_zone, parameters: spot },
  { name: 'water_height_at_me', description: TOOL_DOCS.water_height_at_me, parameters: S.object({ properties: { scenario: S.enumString({ enum: ['100-year', 'forecast', 'now', 'record', 'all'], description: 'Which flood to check' }) } }) },
  { name: 'nearest_shelter', description: TOOL_DOCS.nearest_shelter, parameters: spot },
  { name: 'gauge_status', description: TOOL_DOCS.gauge_status, parameters: spot },
  { name: 'what_to_do', description: TOOL_DOCS.what_to_do, parameters: S.object({ properties: { situation: S.enumString({ enum: SITUATIONS, description: "The user's situation" }) } }) },
  { name: 'route', description: TOOL_DOCS.route, parameters: S.object({ properties: {
    from: S.string({ description: "Start: 'here' for the user's current spot, or a place, street, address or 'lat,lon'" }),
    to: S.string({ description: "Destination: a place, street, address, 'lat,lon', or 'nearest shelter'" }),
    mode: S.enumString({ enum: ['drive', 'walk'], description: 'Travel mode' }) } }) },
];

const intentJson = {
  type: 'object',
  properties: {
    tool: { type: 'string', enum: Object.keys(TOOL_DOCS) },
    situation: { type: 'string', enum: SITUATIONS },
    to: { type: 'string' },
  },
  required: ['tool', 'situation', 'to'],
};

let deviceModel, cloudModel, modelName;
function models() {
  if (modelName === settings.model_cloud && deviceModel) return;
  modelName = settings.model_cloud;
  deviceModel = getGenerativeModel(ai, {
    mode: InferenceMode.PREFER_ON_DEVICE,
    onDeviceParams: {
      createOptions: { expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }], temperature: 0, topK: 1 },
      promptOptions: { responseConstraint: intentJson },
    },
    inCloudParams: { model: modelName, generationConfig: { responseMimeType: 'application/json', temperature: 0,
      responseSchema: S.object({ properties: { tool: S.enumString({ enum: Object.keys(TOOL_DOCS) }), situation: S.enumString({ enum: SITUATIONS }), to: S.string() } }) } },
  });
  cloudModel = getGenerativeModel(ai, {
    mode: InferenceMode.ONLY_IN_CLOUD,
    inCloudParams: { model: modelName, tools: [{ functionDeclarations }], generationConfig: { temperature: 0, maxOutputTokens: 400 } },
  });
}

export async function deviceStatus() {
  if (!('LanguageModel' in self)) return 'unavailable';
  try { return await self.LanguageModel.availability({ expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }] }); }
  catch { return 'unavailable'; }
}

function classifyPrompt(q) {
  const list = Object.entries(TOOL_DOCS).map(([k, v]) => `- ${k}: ${v}`).join('\n');
  return `Pick the one tool that answers the user's flood question.
Tools:
${list}
Rules: "how do I get there", "directions", "safe way" -> route (to = the destination the user names, or "nearest shelter" if they say there/shelter or name none).
"where should I go", "shelter" -> nearest_shelter. "deep", "how high", "water level at my house" -> water_height_at_me.
"river", "gauge", "rising", "crest", "tide" -> gauge_status. "what should I do", "driving", "trapped", "evacuate" -> what_to_do (situation).
"flood zone", "am I at risk" -> my_zone. Use situation "general" and to "" when they do not apply.
Question: ${q}`;
}

const withTimeout = (p, ms) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`Cloud did not answer in ${ms / 1000} s`)), ms))]);

/** Ask one question. mode: auto | device | cloud. Returns {text, source, ms, tools, note}. */
export async function ask(q, mode = 'auto') {
  const t0 = performance.now();
  const log = [];
  await store.whenLoaded();
  const c = context(q);
  const dev = await deviceStatus();
  const cloudOK = cloudEnabled && store.online;
  console.log(`[Flood] ask start chars=${q.length} mode=${mode} online=${store.online} cloud=${cloudEnabled} device_model=${dev}`);
  models();
  const done = (text, source, note = '') => {
    const ms = Math.round(performance.now() - t0);
    console.log(`[Flood] ask answered ${source} in ${ms} ms tools=[${log.join(',')}] chars=${text.length}`);
    return { text, source, ms, tools: [...log], note };
  };
  // 1. On device: Gemini Nano picks the tool; the answer is the tool's sentence, word for word.
  if (mode !== 'cloud' && dev === 'available') {
    try {
      const res = await deviceModel.generateContent(classifyPrompt(q));
      const src = res.response.inferenceSource;
      const intent = JSON.parse(res.response.text());
      if (!TOOL_DOCS[intent.tool]) throw new Error('bad tool ' + intent.tool);
      const text = await runTool(intent.tool, { situation: intent.situation, to: intent.to || 'nearest shelter', from: 'here' }, c, log);
      return done(text.trim(), src === 'in_cloud' ? SOURCE.cloud : SOURCE.device, src === 'in_cloud' ? 'tool picked in the cloud' : 'tool picked by Gemini Nano');
    } catch (e) { console.warn(`[Flood] ask on-device failed after ${Math.round(performance.now() - t0)} ms: ${e.message} -> ${cloudOK && mode !== 'device' ? 'cloud' : 'data only'}`); }
  }
  // 2. Cloud: Gemini with function calling; it joins the tool sentences.
  if (mode !== 'device' && cloudOK) {
    try {
      const text = await withTimeout((async () => {
        const chat = cloudModel.startChat({ systemInstruction: instructions(c) });
        let res = await chat.sendMessage(q);
        for (let turn = 0; turn < 4; turn++) {
          const calls = res.response.functionCalls() ?? [];
          if (!calls.length) break;
          const parts = [];
          for (const fc of calls) parts.push({ functionResponse: { name: fc.name, response: { say: await runTool(fc.name, fc.args ?? {}, c, log) } } });
          res = await chat.sendMessage(parts);
        }
        return res.response.text().trim();
      })(), 15000);
      if (text) return done(text, SOURCE.cloud, `${settings.model_cloud} with function calling`);
    } catch (e) { console.warn(`[Flood] ask cloud failed after ${Math.round(performance.now() - t0)} ms: ${e.message} -> data only`); }
  }
  // 3. No model: keyword routing over the same tools.
  return done(await rules(q, c, log), SOURCE.rules, dev === 'available' ? 'model failed' : 'no on-device model in this browser' + (cloudOK ? '' : ', offline'));
}

/** No model at all: pick the tool output by keywords (Assistant.rules). */
async function rules(q, c, log) {
  const s = q.toLowerCase();
  const has = w => w.some(x => s.includes(x));
  if (has(['route', 'directions', 'how do i get', 'way to', 'drive to', 'walk to', 'get there'])) return runTool('route', { from: 'here', to: 'nearest shelter' }, c, log);
  if (has(['shelter', 'where should i go', 'evacuat', 'safe place'])) return runTool('nearest_shelter', {}, c, log);
  if (has(['deep', 'high', 'height', 'how much water', 'waist', 'depth'])) return runTool('water_height_at_me', {}, c, log);
  if (has(['river', 'gauge', 'rising', 'crest', 'tide'])) return runTool('gauge_status', {}, c, log);
  if (has(['drive', 'car', 'road'])) return runTool('what_to_do', { situation: 'driving' }, c, log);
  if (has(['trapped', 'stuck', 'attic', 'roof'])) return runTool('what_to_do', { situation: 'trapped' }, c, log);
  if (has(['do', 'should', 'safe', 'help'])) return runTool('what_to_do', { situation: 'general' }, c, log);
  return runTool('my_zone', {}, c, log);
}
