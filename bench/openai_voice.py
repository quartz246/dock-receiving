"""Narration in a ChatGPT (OpenAI TTS) voice, British accent. Reads OPENAI_API_KEY from an env file; never prints it.
Usage: python3 openai_voice.py <envfile> <narration.json> <outDir> [voice] [ids...]"""
import json, os, sys, urllib.request, urllib.error, wave, io, re
envf, lines, out = sys.argv[1:4]
voice = sys.argv[4] if len(sys.argv) > 4 else 'fable'
only = set(sys.argv[5:])
key = next(l.split('=', 1)[1].strip().strip('"\'') for l in open(envf) if l.startswith('OPENAI_API_KEY='))
os.makedirs(out, exist_ok=True)
INSTR = ("British English accent (Received Pronunciation). Warm, confident product-demo narrator, natural pace, "
         "clear consonants. Say every word exactly as written. Spell letter codes letter by letter.")
for l in json.load(open(lines)):
    if only and l['id'] not in only: continue
    body = {"model": "gpt-4o-mini-tts", "voice": voice, "input": l['text'], "instructions": INSTR, "response_format": "wav"}
    req = urllib.request.Request("https://api.openai.com/v1/audio/speech", json.dumps(body).encode(),
                                 {"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    try:
        data = urllib.request.urlopen(req, timeout=120).read()
    except urllib.error.HTTPError as e:
        print(l['id'], 'HTTP', e.code, e.read()[:200].decode(errors='replace')); continue
    w = wave.open(io.BytesIO(data)); rate, ch, sw = w.getframerate(), w.getnchannels(), w.getsampwidth(); pcm = w.readframes(w.getnframes())
    o = wave.open(os.path.join(out, l['id'] + '.wav'), 'wb'); o.setnchannels(ch); o.setsampwidth(sw); o.setframerate(rate); o.writeframes(pcm); o.close()
    print(l['id'], f"{len(pcm) / (rate * ch * sw):.1f}s", rate, 'Hz', ch, 'ch')
