// HighGround agents on the web. Same messages and rules as the phone apps (ios/FloodMap/Mesh.swift,
// android …/Mesh.kt). A browser cannot open the phones' radio links (no Bonjour, no Bluetooth mesh), so on the web
// the agents reach each other between HighGround windows open on the same computer (BroadcastChannel). It shows how
// the agents work; the offline phone-to-phone network is the phone apps.
// Rules built in: personal details come out before anything is sent; agents share what their owners know, never
// where a person is; where to go is a public shelter; an SOS is carried, never answered with a guess.

const PATTERNS = [
  ['phone number', /(\+?\d[\d\s().-]{7,}\d)/g],
  ['email', /[\w.+-]+@[\w-]+\.[\w.]+/g],
  ['address', /\b\d{1,5}\s+([A-Z][a-z]+\s){1,3}(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b\.?(,?\s*(Apt|Unit|#)\s*\w+)?/g],
  ['name', /\b([Mm]y name is|[Tt]his is|I am|I'm)\s+[A-Z][a-z]+(\s[A-Z][a-z]+)?\b[,.]?\s*/g],
];
export function scrub(text) {
  let t = String(text || ''); const removed = [];
  for (const [what, rx] of PATTERNS) { const u = t.replace(rx, ''); if (u !== t) { if (!removed.includes(what)) removed.push(what); t = u; } }
  t = t.replace(/\s{2,}/g, ' ').replace(/\s+([,.])/g, '$1').replace(/^[\s,.;:]+/, '').trim();
  return { text: t ? t[0].toUpperCase() + t.slice(1) : t, removed };
}

const has = (s, ...w) => w.some(x => s.includes(x));
export const Rules = {
  need(t) {
    const s = t.toLowerCase();
    const cat = has(s, 'inhaler', 'medic', 'insulin', 'doctor', 'hurt') ? 'medical' : has(s, 'charge', 'charger', 'power', 'battery', 'generator') ? 'power'
      : has(s, 'drinking water', 'bottled') ? 'water' : has(s, 'food', 'eat', 'formula') ? 'food' : has(s, 'ride', 'car', 'boat') ? 'transport' : has(s, 'shelter', 'place to stay', 'dry') ? 'shelter' : 'other';
    const item = { power: 'phone charging', medical: 'medical supplies', water: 'drinking water', food: 'food', transport: 'a ride', shelter: 'a dry place' }[cat] || t.slice(0, 40);
    return { kind: has(s, 'need', 'help', 'where', 'looking for', 'anyone', 'can i', '?', 'stuck', 'out of') ? 'need' : 'report', category: cat, item, urgency: has(s, 'now', 'urgent', 'emergency') ? 'now' : 'today', summary: t };
  },
  tag(t) {
    const s = t.toLowerCase();
    return has(s, 'wire', 'fire', 'gas', 'danger', 'deep', 'rising') ? 'danger' : has(s, 'road', 'street', 'bridge', 'blocked', 'closed') && !has(s, 'is open', 'open with') ? 'road'
      : has(s, 'open', 'has power', 'can share', 'available') ? 'offer' : has(s, 'need', 'looking for') ? 'need' : 'info';
  },
  words(s) {
    const SAME = [['charge', 'charging', 'charger', 'power', 'electricity', 'outlet', 'outlets', 'battery', 'generator'], ['water', 'drinking', 'bottled'], ['food', 'meal', 'meals', 'kitchen'], ['inhaler', 'medical', 'medicine', 'pharmacy', 'clinic'], ['shelter', 'beds', 'cots', 'stay']];
    const STOP = new Set(['need', 'needs', 'have', 'with', 'that', 'this', 'here', 'there', 'from', 'they', 'what', 'where', 'today', 'some', 'phone', 'other', 'about']);
    const w = new Set((s.toLowerCase().match(/[a-z]{4,}/g) || []).filter(x => !STOP.has(x)));
    for (const g of SAME) if (g.some(x => w.has(x))) g.forEach(x => w.add(x));
    return w;
  },
  /** The owner's note that shares the most words with the need, passed on word for word. */
  know(need, notes) {
    const want = Rules.words(`${need.item} ${need.summary} ${need.category}`);
    let best = null, n = 0;
    for (const t of notes) { const k = [...Rules.words(t)].filter(x => want.has(x)).length; if (k > n) { n = k; best = t; } }
    return best;
  },
};

const id4 = () => 'N-' + Array.from({ length: 4 }, () => '23456789ABCDEFGHJKMNPQRSTVWXYZ'[Math.floor(Math.random() * 30)]).join('');
const uid = () => (globalThis.crypto?.randomUUID?.() || String(Math.random()).slice(2) + Date.now());

/** One agent. `link` = { send(msg), onmessage }, `env` = { point(), shelters(), route(sh), online() }. */
export class Agent extends EventTarget {
  constructor(link, env = {}, { settleMs = 10000, id = id4() } = {}) {
    super(); this.link = link; this.env = env; this.settleMs = settleMs; this.id = id;
    this.log = []; this.cards = []; this.posts = []; this.peers = new Set(); this.shareReports = true;
    this.seen = new Set(); this.told = {}; this.answers = {}; this.timers = {};
    link.onmessage = m => this.received(m);
    this.send({ id: uid(), kind: 'hello', from: this.id, ttl: 1, hops: 0, at: Date.now() / 1000 });
  }
  say(who, text, engine = '') { this.log.push({ who, text, engine }); this.dispatchEvent(new Event('change')); }
  send(m) { this.seen.add(m.id); this.link.send(m); }
  coarse(v) { return Math.round(v * 100) / 100; }
  area() { const p = this.env.point?.(); return p ? { lat: this.coarse(p[1]), lon: this.coarse(p[0]) } : {}; }

  post(text, logged = false) {
    const c = scrub(text); if (!c.text) return;
    if (!logged) { this.say('owner', text.trim()); if (c.removed.length) this.say('tool', `privacy · removed ${c.removed.join(', ')} on this device before sending`); }
    const tag = Rules.tag(c.text), m = { id: uid(), kind: 'post', tag, from: this.id, ttl: 4, hops: 0, at: Date.now() / 1000, text: c.text.slice(0, 280), ...this.area() };
    this.posts.unshift({ text: m.text, tag, mine: true }); this.send(m);
    this.say('mine', `To all agents: [${tag}] ${m.text}`, 'Rules');
  }
  ask(text, sos = false) {
    const c = scrub(text); if (!c.text) return;
    this.say('owner', text.trim()); if (c.removed.length) this.say('tool', `privacy · removed ${c.removed.join(', ')} on this device before sending`);
    let need = { category: 'rescue', item: 'rescue', urgency: 'now', summary: c.text };     // an SOS goes out in the owner's own words
    if (!sos) { const d = Rules.need(c.text); if (d.kind === 'report') return this.post(c.text, true); need = { category: d.category, item: d.item, urgency: d.urgency, summary: d.summary }; }
    const p = this.env.point?.();
    const m = { id: uid(), kind: 'need', from: this.id, ttl: 4, hops: 0, at: Date.now() / 1000, need, ...(sos && p ? { lat: p[1], lon: p[0] } : this.area()) };
    this.told[m.id] = c.text; this.send(m);
    this.say('mine', `To all agents: ${sos ? 'SOS · ' : ''}need ${need.item} · ${need.urgency}. ${need.summary}`, sos ? '' : 'Rules');
    if (!this.peers.size) this.say('tool', 'no agent in reach yet');
    return m.id;
  }
  received(m) {
    if (!m || this.seen.has(m.id) || m.from === this.id) return;
    this.seen.add(m.id);
    if (!this.peers.has(m.from)) { this.peers.add(m.from); if (m.kind === 'hello') this.link.send({ id: uid(), kind: 'hello', from: this.id, ttl: 1, hops: 0, at: Date.now() / 1000 }); this.dispatchEvent(new Event('change')); }
    if (m.kind === 'post' && m.text) { this.posts.unshift({ text: m.text, tag: m.tag || 'info', mine: false }); this.say(m.from, `[${m.tag || 'info'}] ${m.text}`); }
    if (m.kind === 'need' && m.need) {
      this.say(m.from, `Need ${m.need.item} · ${m.need.urgency}. ${m.need.summary}`);
      if (m.need.category === 'rescue') {
        const r = { id: uid(), kind: 'agent', tag: 'ack', from: this.id, ttl: 4, hops: 0, at: Date.now() / 1000, replyTo: m.id, to: m.from,
          text: this.env.online?.() ? 'I have your SOS and a connection: it is passed on now.' : 'I have your SOS. No connection here yet: I carry it and pass it to every agent I reach.' };
        this.send(r); return this.say('mine', `To ${m.from}: ${r.text}`);
      }
      if (!this.shareReports) return this.say('tool', 'my owner switched answering off · passed along');
      const best = Rules.know(m.need, this.posts.filter(p => p.mine).slice(0, 8).map(p => p.text));
      if (!best) return this.say('tool', "check_my_owner's_reports → nothing that helps · passed along");
      this.send({ id: uid(), kind: 'agent', tag: 'know', from: this.id, ttl: 4, hops: 0, at: Date.now() / 1000, replyTo: m.id, text: best.slice(0, 240) });
      this.say('mine', `To all agents: my owner knows: ${best}`, 'Rules');
    }
    if (m.kind === 'agent' && m.replyTo && m.text) {
      if (m.tag === 'know') {
        this.say(m.from, m.text);
        if (!this.told[m.replyTo]) return;
        (this.answers[m.replyTo] ||= []).push({ from: m.from, text: m.text });
        clearTimeout(this.timers[m.replyTo]); this.timers[m.replyTo] = setTimeout(() => this.conclude(m.replyTo), this.settleMs);
      }
      if (m.tag === 'ack' && m.to === this.id) {
        this.say(m.from, m.text); const n = (this.answers[m.replyTo] ||= []).push({ from: m.from, text: m.text });
        this.card({ id: m.replyTo, kind: 'info', title: `SOS carried by ${n} agent${n === 1 ? '' : 's'}`, detail: 'Each one passes it on to every device it reaches, until one has a connection.', status: 'Call 911 too if you can.' });
      }
    }
  }
  card(c) { const i = this.cards.findIndex(x => x.id === c.id); if (i >= 0) this.cards[i] = c; else this.cards.unshift(c); this.dispatchEvent(new Event('change')); }
  /** The other agents have answered. Their lines are shown as they came; where to go is a public shelter, never a person. */
  async conclude(nid) {
    const got = this.answers[nid] || []; if (!got.length) return;
    let title = `What ${got.length} agent${got.length === 1 ? ' knows' : 's know'}`, status = '', sh = null;
    const list = this.env.shelters?.() || [];
    sh = list.find(s => got.some(g => g.text.toLowerCase().includes(String(s.name).toLowerCase())));
    if (sh) {
      title = `Go to ${sh.name}`; this.say('tool', `check_shelter → ${sh.name}`);
      const r = await this.env.route?.(sh).catch(() => null);
      if (r) { status = r; this.say('tool', `route → ${r}`); }
    }
    this.card({ id: nid, kind: 'plan', title, detail: got.map(g => `${g.from}: ${g.text}`).join('\n'), status, shelter: sh });
  }
}

/** Windows of this browser on this computer. */
export function windowLink() {
  const ch = new BroadcastChannel('highground-agents'), link = { send: m => ch.postMessage(m), onmessage: null };
  ch.onmessage = e => link.onmessage?.(e.data);
  return link;
}
