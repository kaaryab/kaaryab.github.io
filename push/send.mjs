// Kara notifications: asks the database what is due, and sends it. Runs on GitHub every 10 minutes in the daytime (see .github/workflows/notify.yml).
// Nothing personal is printed. The database already marked these as sent, so a phone never gets the same thing twice.
import webpush from 'web-push';
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';
const URLDB = (process.env.SUPABASE_DB_URL || '').replace(/[\r\n]/g, '').trim(),   // a pasted secret often ends with a hidden line break
  PRIV = (process.env.VAPID_PRIVATE_KEY || '').trim(), here = new URL('.', import.meta.url);
if (!URLDB || !PRIV) { console.log('Notifications are not set up yet (a secret is missing).'); process.exit(0); }
const names = JSON.parse(fs.readFileSync(new URL('names.json', here), 'utf8')), pub = JSON.parse(fs.readFileSync(new URL('../push-key.json', here), 'utf8')).key;
webpush.setVapidDetails('mailto:support@karajobs.org', pub, PRIV);
const sql = q => { try { return execFileSync('psql', ['-d', URLDB, '-At', '-v', 'ON_ERROR_STOP=1', '-c', q], { encoding: 'utf8', maxBuffer: 1 << 26, stdio: ['ignore', 'pipe', 'pipe'] }).trim(); }
  catch (e) { console.log('The database did not answer: ' + String((e && e.stderr) || '').split('\n')[0].replace(/postgres(ql)?:\/\/\S+/g, '[address hidden]').slice(0, 160)); process.exit(1); } };   // never prints the address
const fa = n => String(n).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);
export function words(m) {
  const l = ['fa', 'ps', 'en'].includes(m.lang) ? m.lang : 'fa', T = (names.trades[m.trade] || names.trades.other)[l], P = (names.provinces[m.province] || names.provinces.kabul)[l], N = l === 'en' ? String(m.n) : fa(m.n), one = m.n === 1;
  const w = { fa: { jobs: one ? [`🔔 کار تازه: ${T}`, `در ${P}. ببینید و مستقیم زنگ بزنید.`] : [`🔔 ${N} کار تازه برای شما`, `${T} و کارهای دیگر در ${P}. ببینید و زنگ بزنید.`], workers: [`👷 ${N} ${T} تازه در ${P}`, 'پروفایل‌ها را ببینید و مستقیم زنگ بزنید.'], still: ['کارگر پیدا کردید؟', `اگر بله، اعلان «${T}» را ببندید تا دیگر زنگ نزنند.`], ask: ['یک سوال دربارهٔ اعلان شما', `جواب بدهید تا اعلان «${T}» نشر شود.`], ready: [one ? '✋ یک نفر آماده است' : `✋ ${N} نفر آماده‌اند`, `برای اعلان «${T}». پروفایل‌ها را ببینید و انتخاب کنید.`], callme: ['👍 کارفرما گفت: به من زنگ بزنید', `${T} در ${P}. شماره برای شما باز شد.`] },
    ps: { jobs: one ? [`🔔 نوی کار: ${T}`, `په ${P} کې. وګورئ او نېغ زنګ ووهئ.`] : [`🔔 ${N} نوي کارونه ستاسو لپاره`, `${T} او نور کارونه په ${P} کې.`], workers: [`👷 ${N} نوي کارګر (${T}) په ${P} کې`, 'پروفایلونه وګورئ او نېغ زنګ ووهئ.'], still: ['کارګر مو وموند؟', `که هو، د «${T}» اعلان وتړئ چې نور زنګ ونه وهي.`], ask: ['ستاسو د اعلان په اړه یوه پوښتنه', `ځواب ورکړئ چې د «${T}» اعلان خپور شي.`], ready: [one ? '✋ یو کس چمتو دی' : `✋ ${N} کسان چمتو دي`, `د «${T}» اعلان لپاره. پروفایلونه وګورئ او وټاکئ.`], callme: ['👍 کارفرما وویل: ما ته زنګ ووهئ', `${T} په ${P} کې. شمېره درته خلاصه شوه.`] },
    en: { jobs: one ? [`🔔 New job: ${T}`, `In ${P}. See it and call directly.`] : [`🔔 ${N} new jobs for you`, `${T} and more in ${P}.`], workers: [`👷 ${N} new in ${P}: ${T}`, 'See the profiles and call directly.'], still: ['Did you find someone?', `If yes, close your “${T}” job so people stop calling.`], ask: ['A question about your job post', `Answer it so “${T}” can go live.`], ready: [one ? '✋ One person is ready' : `✋ ${N} people are ready`, `For your “${T}” job. See the profiles and choose.`], callme: ['👍 The employer says: call me', `${T} in ${P}. The number is open for you.`] } }[l][m.kind];
  return { t: w[0], b: w[1], u: m.url, g: 'kara-' + m.kind, l, q: m.quiet ? 1 : 0 };
}
// Started by hand (kara-test.sh): a test message, only to profiles whose name starts with «تست» or «test», however it was typed
if (process.env.GITHUB_EVENT_NAME === 'workflow_dispatch') {
  const T = JSON.parse(sql("select coalesce(json_agg(json_build_object('endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth)), '[]') from public.push_subs p join public.workers w on w.id = p.worker_id where regexp_replace(translate(lower(w.name), 'كيىـ', 'کیی'), '[[:space:]\u200c\u200e\u200f]', '', 'g') ~ '^(تست|test|tist)'") || '[]'); let y = 0, codes = []; const all = sql('select count(*) from public.push_subs');
  for (const m of T.slice(0, 10)) { try { await webpush.sendNotification({ endpoint: m.endpoint, keys: { p256dh: m.p256dh, auth: m.auth } }, JSON.stringify({ t: '✅ خبرهای کارا کار می‌کند', b: 'این یک پیام آزمایشی است.', u: '#home', g: 'kara-test', l: 'fa' }), { TTL: 3600, urgency: 'high', timeout: 15000 }); y++; } catch (e) { codes.push(e && e.statusCode ? e.statusCode : 'no connection'); } }
  console.log(`TEST: phones ${T.length} · sent ${y}` + (codes.length ? ' · problem ' + codes.join(', ') : '') + ` · phones with the bell on: ${all}`);
}
const list = JSON.parse(sql('select private.push_due()') || '[]'), gone = []; let ok = 0, bad = 0, i = 0;
await Promise.all(Array.from({ length: 20 }, async () => {
  while (i < list.length) {
    const m = list[i++];
    try { await webpush.sendNotification({ endpoint: m.endpoint, keys: { p256dh: m.p256dh, auth: m.auth } }, JSON.stringify(words(m)), { TTL: 86400, urgency: ['ask', 'ready', 'callme'].includes(m.kind) ? 'high' : 'normal', topic: 'kara-' + m.kind, timeout: 15000 }); ok++; }
    catch (e) { if (e && (e.statusCode === 404 || e.statusCode === 410)) gone.push(Number(m.id)); else bad++; }
  }
}));
if (gone.length) sql(`select private.push_gone(array[${gone.join(',')}]::bigint[])`);
console.log(`due ${list.length} · sent ${ok} · phones that left ${gone.length} · failed ${bad}`);
