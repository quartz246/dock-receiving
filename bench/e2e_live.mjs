import puppeteer from 'puppeteer-core';
const browser = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', args: ['--headless=new', '--no-sandbox', '--autoplay-policy=no-user-gesture-required'] });
const page = await browser.newPage();
await page.goto(process.argv[2] || 'http://127.0.0.1:8181/'); await new Promise(r => setTimeout(r, 5000));
for (const m of ['gemini-3.1-flash-live-preview', 'gemini-live-2.5-flash-native-audio', 'gemini-2.5-flash-native-audio-preview-12-2025', 'gemini-live-2.5-flash-preview'])
  console.log(JSON.stringify(await page.evaluate(m => window.dockTest.liveProbe(m), m)));
await browser.close();
