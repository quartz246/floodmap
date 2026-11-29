import test from 'node:test';
import assert from 'node:assert/strict';
import { Agent, scrub, Rules } from '../src/agents.js';

const hub = () => { const all = []; return () => { const l = { onmessage: null, send: m => all.forEach(o => o !== l && queueMicrotask(() => o.onmessage?.(structuredClone(m)))) }; all.push(l); return l; }; };
const tick = ms => new Promise(r => setTimeout(r, ms));

test('personal details come out before anything is sent', () => {
  const c = scrub('This is Maria Lopez, call 201-555-0142. I need to charge my phone at 12 Garden St.');
  assert.ok(!/Maria|555|Garden/.test(c.text)); assert.deepEqual(c.removed.sort(), ['address', 'name', 'phone number']);
  assert.equal(scrub('I need to charge my phone, the power is out here.').text, 'I need to charge my phone, the power is out here.');
});

test('a need is answered from another owner\'s report and summed up as a public place', async () => {
  const link = hub(), shelters = [{ name: 'Wallace School', lat: 40.75, lon: -74.03 }];
  const a = new Agent(link(), { shelters: () => shelters, route: async () => '0.6 mi on foot, around the water' }, { settleMs: 30, id: 'N-AAAA' });
  const b = new Agent(link(), {}, { id: 'N-BBBB' });
  await tick(5);
  b.post('Wallace School has power, people are charging phones there.');
  b.post('Water is knee deep on River Road.');
  await tick(5);
  const nid = a.ask('I need to charge my phone, the power is out here.');
  await tick(80);
  const card = a.cards.find(c => c.id === nid);
  assert.equal(card.title, 'Go to Wallace School'); assert.equal(card.status, '0.6 mi on foot, around the water');
  assert.match(card.detail, /N-BBBB: Wallace School has power/);
  assert.ok(b.log.some(l => l.who === 'mine' && l.text.includes('my owner knows')));
});

test('answering can be switched off; an SOS is carried, not answered', async () => {
  const link = hub(), a = new Agent(link(), {}, { settleMs: 30, id: 'N-AAAA' }), b = new Agent(link(), {}, { id: 'N-BBBB' });
  await tick(5);
  b.post('The library has power for charging.'); b.shareReports = false; await tick(5);
  const n1 = a.ask('I need to charge my phone.'); await tick(60);
  assert.equal(a.cards.find(c => c.id === n1), undefined);
  const n2 = a.ask('My car is stuck in rising water.', true); await tick(20);
  assert.equal(a.cards.find(c => c.id === n2).title, 'SOS carried by 1 agent');
  assert.equal(Rules.need('The library is open with power').kind, 'report');
});
