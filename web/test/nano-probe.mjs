// Probe (and if needed download) Gemini Nano in the bench Chrome profile.
import puppeteer from 'puppeteer-core';
import http from 'node:http';
const srv = http.createServer((q, s) => { s.setHeader('content-type', 'text/html'); s.end('<b>probe</b>'); }).listen(8766);
const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile',
  args: ['--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--no-first-run', '--headless=new', '--no-sandbox', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl'] });
const p = await b.newPage();
p.on('console', m => console.log('PAGE', m.text()));
await p.goto('http://localhost:8766/');
const r = await p.evaluate(async (dl) => {
  const out = {};
  const A = o => LanguageModel.availability(o).catch(e => 'ERR ' + e.message);
  out.textOnly = await A({ expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }] });
  out.textImage = await A({ expectedInputs: [{ type: 'text' }, { type: 'image' }], expectedOutputs: [{ type: 'text', languages: ['en'] }] });
  out.bare = await A({});
  if (dl && out.textOnly !== 'available') {
    const t0 = performance.now();
    try { const s = await LanguageModel.create({ expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }], monitor(m) { m.addEventListener('downloadprogress', e => console.log('dl', (e.loaded * 100).toFixed(1))); } });
      out.created = await s.prompt('Say OK.'); out.createMs = Math.round(performance.now() - t0); s.destroy(); } catch (e) { out.err = e.name + ' ' + e.message; }
    out.after = await A({ expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }] });
  }
  return out;
}, process.argv.includes('--download'));
console.log(JSON.stringify(r));
await b.close(); srv.close();
