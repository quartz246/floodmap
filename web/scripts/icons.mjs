// Render public/icon.svg to the PNG icons the web manifest lists (headless Chrome).
import puppeteer from 'puppeteer-core';
import fs from 'node:fs';
const svg = fs.readFileSync(new URL('../public/icon.svg', import.meta.url), 'utf8');
const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox'] });
const p = await b.newPage();
for (const s of [192, 512]) {
  await p.setViewport({ width: s, height: s });
  await p.setContent(`<style>body{margin:0}svg{width:${s}px;height:${s}px;display:block}</style>${svg}`);
  await p.screenshot({ path: new URL(`../public/icon-${s}.png`, import.meta.url).pathname, omitBackground: true });
}
await b.close();
console.log('icons written');
