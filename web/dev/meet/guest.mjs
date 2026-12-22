import { observeCaptions } from './captions.mjs';

export function meetingURL(input) {
  // Rebuild instead of forwarding query parameters, account selectors or fragments.
  const match = /^https:\/\/meet\.google\.com\/([a-z]{3}-[a-z]{4}-[a-z]{3})\/?(?:[?#].*)?$/.exec(input.trim());
  return match ? 'https://meet.google.com/' + match[1] : null;
}

export const demoURL = 'https://room.invalid/';
export const guestName = 'Sayzen Notetaker';
export class Guest {
  constructor(page, url) {
    this.page = page;
    this.url = url;
    this.leave = this.button(/^Leave call\b/i);
    this.page.setDefaultTimeout(2500);
  }

  button(name) { return this.page.getByRole('button', {name}); }

  pinned() {
    return !this.page.isClosed() && (this.url === demoURL ? this.page.url() === demoURL : meetingURL(this.page.url()) === this.url);
  }

  async admitted() {
    return this.pinned() && await this.leave.isVisible();
  }

  async enter() {
    await this.page.goto(this.url, {waitUntil:'domcontentloaded', timeout:20000});
    if (!this.pinned()) throw Error('redirect');
    const blocked = await this.page.evaluate(async () => {
      for (const name of ['microphone','camera']) {
        if ((await navigator.permissions.query({name})).state !== 'denied') return false;
      }
      return true;
    });
    if (!blocked) throw Error('permissions');
    const name = this.page.getByRole('textbox', {name:/^Your name$/i})
      .or(this.page.getByPlaceholder(/^Your name$/i));
    // Browser permission denial is the primary microphone/camera guard, including before prejoin.
    const dismiss = this.button(/^(Continue without microphone and camera|Continue without audio and video|Got it)$/i);
    await name.or(dismiss).first().waitFor({timeout:15000});
    if (await dismiss.isVisible()) await dismiss.click();
    await name.fill(guestName);
    const join = this.button(/^(Ask to join|Join now|Join)$/i);
    if (!this.pinned() || await name.inputValue() !== guestName) throw Error('guest');
    await join.click({timeout:6000});
  }

  async start() {
    if (!await this.admitted()) throw Error('admission');
    const on = this.button(/^Turn on captions\b/i);
    const off = this.button(/^Turn off captions\b/i);
    if (await on.isVisible()) await on.click();
    await off.waitFor({timeout:5000});
    if (!await this.admitted()) throw Error('left');
    this.reader = await this.leave.evaluateHandle(observeCaptions);
  }

  async read(wait = false) {
    if (!this.pinned()) throw Error('left');
    return this.reader.evaluate((drain, wait) => drain(wait), wait);
  }

  async send(text) {
    if (typeof text !== 'string' || !text.trim() || text.length > 500 || /[\p{Cc}\p{Cf}]/u.test(text)) throw Error('message');
    if (!await this.admitted()) throw Error('left');
    const box = this.page.locator('textarea[placeholder*="message" i], textarea[aria-label*="message" i], [contenteditable=true][aria-label*="message" i]');
    if (!await box.isVisible()) await this.button(/^(Chat with everyone|Chat with participants|In-call messages)\b/i).click();
    await box.waitFor();
    const value = () => box.evaluate(node => node.value ?? node.innerText);
    if ((await value()).trim()) throw Error('draft');
    await box.fill(text);
    if (!await this.admitted() || await value() !== text) throw Error('changed');
    await this.button(/^Send( a)? message$|^Send$/i).click();
    // A cleared draft is only evidence of submission. Do not retry an ambiguous send.
    if (await value()) throw Error('unknown');
  }
}
