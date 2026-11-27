import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--autoplay-policy=no-user-gesture-required'] });
const page = await browser.newPage();
page.on('console', m => { if (/error|warn/.test(m.type())) console.log('PAGE', m.type(), m.text().slice(0, 200)); });
await page.goto('http://127.0.0.1:8181/'); await new Promise(r => setTimeout(r, 4000));
console.log(await page.evaluate(async () => {
  const n = await window.dockTest.loadBank();
  const ids = ['major_damage', 'heavy', 'z_cage', ...window.dockTest.codeClips('DC-02')];
  const c = new AudioContext(); let total = 0, missing = [];
  for (const id of ids) { if (id === '_pause') continue; const r = await fetch(`/voice/${id}.wav`); if (!r.ok) { missing.push(id); continue; } total += (await c.decodeAudioData(await r.arrayBuffer())).duration; }
  await window.dockTest.announce(ids, 'test', { force: true });
  return `bank=${n} clips; line "${ids.join(' ')}" = ${total.toFixed(2)} s audio; missing=${missing}`;
}));
await browser.close();
