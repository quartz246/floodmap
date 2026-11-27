// Quick smoke: load a demo place, print the report and console errors.
import puppeteer from 'puppeteer-core';
const url = process.argv[2] || 'http://127.0.0.1:8192/app/?place=hoboken';
const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--use-angle=swiftshader', '--enable-unsafe-swiftshader'] });
const p = await b.newPage();
await p.setViewport({ width: 430, height: 932, deviceScaleFactor: 1 });
p.on('console', m => { const t = m.text(); if (/\[Flood\]|error|Error/i.test(t)) console.log('PAGE', m.type(), t.slice(0, 300)); });
p.on('pageerror', e => console.log('PAGEERR', e.message));
await p.goto(url);
await p.waitForFunction('window.__ready === true', { timeout: 60000 });
const r = await p.evaluate(() => { const r = floodTest.store.report; return r && { zone: r.zone?.zone, ground: r.ground?.ft, src: r.ground?.source, bfe: r.bfe?.ft, sc: r.scenarios.map(s => [s.kind, s.depthFt]) }; });
console.log('REPORT', JSON.stringify(r));
console.log('HERE', (await p.$eval('#tab-here', e => e.innerText)).replace(/\n+/g, ' | ').slice(0, 900));
await p.screenshot({ path: process.argv[3] || '/tmp/scratch/smoke.png' });
await b.close();
