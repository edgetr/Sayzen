import { chromium } from 'playwright';
import { fileURLToPath } from 'node:url';
import { readFile } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { Guest, demoURL, meetingURL } from './guest.mjs';
import { Assistant } from './assistant.mjs';
import { Timeline } from './captions.mjs';

const notebook = 'https://notebook.invalid/';
const local = name => new URL(name, import.meta.url);
const strings = JSON.parse(await readFile(local('../../../i18n/en/meetLab/strings.json')));
const files = new Map([
  ['', ['notebook.html','text/html; charset=utf-8']],
  ['style.css', ['style.css','text/css']],
  ['view.mjs', ['view.mjs','text/javascript']],
  ['notes.mjs', ['notes.mjs','text/javascript']],
  ['geist.woff2', ['../../node_modules/@fontsource-variable/geist/files/geist-latin-wght-normal.woff2','font/woff2']],
]);

// No listening port. The notebook and meeting never share an origin, cookie jar or JS binding.
async function serve(route) {
  const url = route.request().url();
  const asset = url.startsWith(notebook) && files.get(url.slice(notebook.length));
  if (!asset) return route.abort();
  return route.fulfill({body:await readFile(local(asset[0])), contentType:asset[1], headers:{
    'Cache-Control':'no-store',
    'Content-Security-Policy':"default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  }});
}

export async function launch({demo = true, headless = false, manual = false, provider = null} = {}) {
  const env = {};
  for (const key of ['HOME','TMPDIR','USER','LANG','PATH','__CF_USER_TEXT_ENCODING']) {
    if (process.env[key]) env[key] = process.env[key];
  }
  // Chrome uses only the final disable-features switch. Keep sandboxing, HTTPS
  // upgrades and storage partitioning. Skip unneeded browser UI and prewarming.
  const disabled = ['WebUIOmniboxPopup', 'OmniboxPopupWebUI', 'InitialWebUI', 'SpareRendererForSitePerProcess',
    'DialMediaRouteProvider', 'MediaRouter', 'LensOverlay', 'Translate', 'OptimizationHints', 'NetworkTimeServiceQuerying'];
  const browser = await chromium.launch({
    channel:'chrome', chromiumSandbox:true, headless, env,
    ignoreDefaultArgs:['--disable-popup-blocking', '--disable-client-side-phishing-detection'],
    args:['--window-size=1120,880', '--mute-audio', '--disk-cache-size=1048576', '--media-cache-size=1048576',
      '--disable-features=' + disabled.join(',')],
  });
  try {
    const ui = await browser.newContext({serviceWorkers:'block', acceptDownloads:false, viewport:null});
    await ui.route('**/*', serve);
    const page = await ui.newPage();
    const session = new Session(browser, page, demo, manual);
    session.provider = provider;
    browser.on('disconnected', () => session.assistant?.close());
    page.on('close', () => session.assistant?.close());
    await page.exposeBinding('command', ({frame}, op, value) => {
      if (frame !== page.mainFrame() || frame.url() !== notebook) return false;
      return session.command(op, value);
    });
    page.on('close', () => browser.close().catch(() => {}));
    page.on('crash', () => browser.close().catch(() => {}));
    // A reload would orphan the controls and the in-memory notebook.
    page.on('framenavigated', frame => {
      if (frame === page.mainFrame() && session.state !== 'entry') browser.close().catch(() => {});
    });
    await page.goto(notebook);
    await page.waitForFunction(() => !!window.update);
    return session;
  } catch (error) {
    await browser.close();
    throw error;
  }
}

class Session {
  state = 'entry';
  timeline = new Timeline();
  constructor(browser, page, demo, manual) {
    Object.assign(this, {browser, page, demo, manual});
  }

  update(status, patch = [], active = []) {
    const elapsed = this.began == null ? undefined : (performance.now() - this.began) / 1000;
    return this.page.evaluate(value => window.update(value), {state:this.state, status, patch, elapsed, active});
  }

  async command(op, value) {
    if (op === 'init') return {demo:this.demo, strings, selection:this.provider?.selection};
    if (op === 'replies' && this.state === 'active') this.assistant?.setReplies(value === true);
    if (op === 'leave') return this.stop('stopped');
    if (op === 'join' && this.state === 'entry') {
      const url = this.demo ? demoURL : meetingURL(value);
      if (!url) return this.update('invalid');
      this.state = 'opening';
      this.run(url).catch(error => this.stop(error.message === 'denied' ? 'denied' :
        this.state === 'opening' ? 'failed' : 'interrupted'));
    }
    if (op === 'start' && this.state === 'ready') {
      this.state = 'starting';
      await this.update('starting');
      try {
        const ai = this.provider && value?.ai === true;
        const replies = ai && value.replies === true;
        await this.guest.start(replies);
        if (this.state !== 'starting') return;
        if (ai) {
          this.assistant = new Assistant({
            generate:this.provider.generate,
            send:(text, valid) => this.send(text, valid),
            show:data => this.page.evaluate(data => window.assistantUpdate(data), data).catch(() => {}),
          });
          this.assistant.setReplies(replies && !!this.guest.chat);
          if (replies && !this.guest.chat) this.assistant.show({reply:'noChat'});
        }
        this.began = this.lastChange = performance.now();
        this.state = 'active';
        await this.update('listening');
      } catch {
        if (this.state !== 'starting') return;
        this.state = 'ready';
        await this.update('unavailable');
      }
    }
    if (op === 'send') return this.send(value);
    return false;
  }

  async send(value, valid = () => true) {
    const allowed = () => ['ready','active'].includes(this.state) && valid();
    if (!allowed() || this.sending) return false;
    this.sending = true;
    try { await this.guest.send(value, allowed); return true; }
    catch { return false; }
    finally { this.sending = false; }
  }

  async run(url) {
    await this.update('opening');
    const context = await this.browser.newContext({permissions:[], serviceWorkers:'block', acceptDownloads:false, locale:'en-US',
      viewport:{width:960, height:650}, deviceScaleFactor:1});
    this.context = context;
    if (this.state === 'ended') return context.close();
    if (this.demo) {
      await context.route('**/*', route => route.request().url() === demoURL
        ? route.fulfill({path:fileURLToPath(local('room.html')), contentType:'text/html; charset=utf-8'})
        : route.abort());
      if (this.manual) await context.addInitScript(() => { window.manual = true; });
    }
    const room = await context.newPage();
    context.on('page', popup => { if (popup !== room) popup.close().catch(() => {}); });
    // Deny on every origin in this context, even when the browser has a default grant.
    const cdp = await context.newCDPSession(room);
    const {targetInfo} = await cdp.send('Target.getTargetInfo');
    for (const name of ['microphone','camera']) {
      await cdp.send('Browser.setPermission', {permission:{name},setting:'denied',browserContextId:targetInfo.browserContextId});
    }
    // The permission overrides are scoped to this CDP session. Keep it until context.close().
    this.guest = new Guest(room, url);
    room.on('close', () => this.stop('interrupted'));
    await this.guest.enter();
    if (this.state === 'ended') return;
    await this.update('waiting');
    await this.page.bringToFront();
    const deadline = performance.now() + 120000;
    while (!await this.guest.admitted()) {
      if (await this.guest.denied.isVisible()) return this.stop('denied');
      if (performance.now() > deadline || !this.guest.pinned()) return this.stop('failed');
      await delay(500);
    }
    if (this.state === 'ended') return;
    this.state = 'ready';
    await this.update('ready');
    while (this.state !== 'ended') {
      if (this.state === 'active') {
        // A caption wakes the reader. Throttle partial words, sleep through silence.
        await this.collect();
        await delay(300);
      } else {
        await delay(900);
      }
      if (this.state === 'ended') return;
      if (this.state !== 'active' && (!this.lastChecked || performance.now() - this.lastChecked >= 1500)) {
        this.lastChecked = performance.now();
        if (!await this.guest.admitted()) return this.stop('ended');
      }
    }
  }

  async collect() {
    this.pendingRead = this.guest.read(true);
    const batch = await this.pendingRead;
    this.pendingRead = null;
    if (this.state !== 'active' || !this.guest.pinned()) return;
    const now = performance.now();
    const {patch, full} = this.timeline.apply(batch, (now - this.began) / 1000);
    if (patch.length) this.lastChange = now;
    if (batch.inCall && !batch.overflow && !full) this.assistant?.ingest(patch, batch.messages);
    const status = now - this.lastChange > 30000 ? 'stalled' : this.timeline.turns.size ? 'taking' : 'listening';
    const label = batch.active.join(', ');
    if (patch.length || this.lastStatus !== status || label !== this.lastLabel) {
      this.lastStatus = status;
      this.lastLabel = label;
      await this.update(status, patch, batch.active);
    }
    if (!batch.inCall && !await this.guest.admitted()) return this.stop('ended');
    if (batch.overflow || full) await this.stop('full');
  }

  async stop(status) {
    if (this.state === 'ended') return;
    const active = this.state === 'active';
    this.state = 'ended';
    this.assistant?.stop();
    let patch = [];
    try {
      if (active && this.guest.pinned()) {
        const pending = this.pendingRead;
        const batch = await this.guest.read();
        // A concurrent reader may already have drained the last correction.
        for (const part of [await pending, batch]) {
          if (part) patch.push(...this.timeline.apply(part, (performance.now() - this.began) / 1000).patch);
        }
      }
    } catch { status = 'interrupted'; }
    await this.context?.close().catch(() => {});
    this.timeline.turns.clear();
    this.context = this.guest = this.pendingRead = null;
    this.assistant?.finish(patch);
    if (['failed','denied'].includes(status) && !this.began) this.state = 'entry';
    await this.update(status, patch).catch(() => {});
  }
}
