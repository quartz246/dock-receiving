// The front page: the video, then one of three ways into a warehouse. No login: a warehouse is its 26-character code,
// the same code the phone apps show (Settings). "Sample" means no code: the shared demo data.
import { doc, getDocFromServer, setDoc } from 'firebase/firestore';
import { db, cloudEnabled, signIn, warehouseCode } from './firebase.js';

const VIDEO_ID = '2zN3VuHst-Y';
const REPO = 'https://github.com/quartz246/dock-receiving';
const $ = id => document.getElementById(id);
const A = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';          // the apps' alphabet: no I, L, O, U
const grouped = c => c.match(/.{1,5}/g).join('-');
const clean = raw => String(raw || '').toUpperCase().replace(/^.*FIREDOCK:/, '').replace(/O/g, '0').replace(/[IL]/g, '1').replace(/[^0-9A-Z]/g, '');
const note = t => { $('note').textContent = t; };
const go = () => { location.href = 'receiving.html'; };

$('video').src = 'https://www.youtube-nocookie.com/embed/' + VIDEO_ID + '?rel=0&playsinline=1&modestbranding=1';
$('get').href = REPO;

function show() {
  const c = warehouseCode();
  $('haveOne').hidden = !c; $('sample').classList.toggle('plain', !!c); document.querySelector('.copy p').hidden = !!c;
  if (c) $('myCode').textContent = grouped(c);
}
$('joinOpen').onclick = () => { $('joinBox').hidden = false; $('joinOpen').parentElement.hidden = true; $('code').focus(); };
$('joinCancel').onclick = () => { $('joinBox').hidden = true; $('joinOpen').parentElement.hidden = false; note(''); };
show();

$('enter').onclick = go;
$('sample').onclick = () => { localStorage.removeItem('warehouse.code'); go(); };
$('create').onclick = async () => {
  if (!cloudEnabled) return note('This build has no Firebase project.');
  $('create').disabled = true; note('Creating the warehouse…');
  try {
    await signIn();
    const r = crypto.getRandomValues(new Uint8Array(26)), c = Array.from(r, b => A[b & 31]).join('');
    await setDoc(doc(db, 'warehouses', c, 'meta', 'info'), { v: 1, created: new Date().toISOString() });
    localStorage.setItem('warehouse.code', c);
    console.log(`[Dock] warehouse created id=${c.slice(0, 4)}… code_length=${c.length}`);
    show(); note('Ready. Keep the code: it is the only way in.');
  } catch (e) { note('Could not create a warehouse: a connection is needed. (' + (e.code || e.message) + ')'); }
  $('create').disabled = false;
};
$('join').onclick = async () => {
  const c = clean($('code').value);
  if (c.length !== 26) return note(`A warehouse code has 26 letters and digits. This one has ${c.length}.`);
  note('Checking the code…');
  try {
    await signIn();
    if (!(await getDocFromServer(doc(db, 'warehouses', c, 'meta', 'info'))).exists()) return note('No warehouse has this code. It may have been replaced.');
    localStorage.setItem('warehouse.code', c); $('code').value = ''; $('joinCancel').click(); show(); note('This browser is now in that warehouse.');
  } catch (e) { note('Could not join: a connection is needed. (' + (e.code || e.message) + ')'); }
};
