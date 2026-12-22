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
    this.denied = page.getByText(/you can['’]t join this video call/i).first();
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
    const name = this.page.getByRole('textbox', {name:/^(?:Enter )?your name$/i})
      .or(this.page.getByPlaceholder(/^(?:Enter )?your name$/i));
    // Browser permission denial is the primary microphone/camera guard, including before prejoin.
    const dismiss = this.button(/^(Continue without microphone and camera|Continue without audio and video|Got it)$/i);
    const guest = this.button(/^Continue as guest$/i);
    // Meet can offer anonymous entry on a separate screen before asking for a name.
    for (let step = 0; step < 3; step++) {
      await name.or(dismiss).or(guest).or(this.denied).first().waitFor({timeout:15000});
      if (!this.pinned()) throw Error('redirect');
      if (await this.denied.isVisible()) throw Error('denied');
      if (await dismiss.isVisible()) {
        await dismiss.click();
        await dismiss.waitFor({state:'hidden'});
      } else if (await guest.isVisible()) {
        await guest.click();
        await guest.waitFor({state:'hidden'});
      } else break;
    }
    await name.fill(guestName);
    const join = this.button(/^(Ask to join|Join now|Join)$/i);
    if (!this.pinned() || await name.inputValue() !== guestName) throw Error('guest');
    await join.click({timeout:6000});
  }

  async start(replies) {
    if (!await this.admitted()) throw Error('admission');
    const on = this.button(/^Turn on captions\b/i);
    const off = this.button(/^Turn off captions\b/i);
    if (await on.isVisible()) await on.click();
    await off.waitFor({timeout:5000});
    if (!await this.admitted()) throw Error('left');
    this.reader = await this.leave.evaluateHandle(observeCaptions);
    if (replies) {
      try {
        const box = await this.openChat();
        this.chat = await box.evaluateHandle(observeChat);
      } catch { /* Chat can be disabled by the host. Keep taking notes. */ }
    }
  }

  async read(wait = false) {
    if (!this.pinned()) throw Error('left');
    const batch = await this.reader.evaluate((drain, wait) => drain(wait), wait);
    if (wait && this.chat) batch.messages = await this.chat.evaluate(drain => drain()).catch(() => []);
    return batch;
  }

  async openChat() {
    const box = this.page.locator('textarea[placeholder*="message" i], textarea[aria-label*="message" i], [contenteditable=true][aria-label*="message" i]');
    if (!await box.isVisible()) await this.button(/^(Chat with everyone|Chat with participants|In-call messages)\b/i).click();
    await box.waitFor();
    return box;
  }

  async send(text, valid = () => true) {
    if (typeof text !== 'string' || !text.trim() || text.length > 500 || /[\p{Cc}\p{Cf}]/u.test(text)) throw Error('message');
    if (!await this.admitted()) throw Error('left');
    const box = await this.openChat();
    if (!valid()) throw Error('cancelled');
    const value = () => box.evaluate(node => node.value ?? node.innerText);
    if ((await value()).trim()) throw Error('draft');
    await box.fill(text);
    if (!await this.admitted() || await value() !== text) throw Error('changed');
    const submit = this.button(/^Send( a)? message$|^Send$/i);
    await submit.waitFor();
    if (!valid()) {
      if (await value() === text) await box.fill('');
      throw Error('cancelled');
    }
    await submit.click({timeout:600});
    // A cleared draft is only evidence of submission. Do not retry an ambiguous send.
    if (await value()) throw Error('unknown');
  }
}

// A bounded tail of the visible chat. Seed it on open so that earlier questions
// don't become new requests. Keep ordinary messages inside the room.
function observeChat(box) {
  const seen = new Set(), nodes = new WeakSet();
  function drain() {
    const messages = [];
    if (!box.isConnected || !box.checkVisibility()) return messages;
    const rows = document.querySelectorAll('[data-message-id], [role=log][aria-label*="message" i] [data-sender-id]');
    for (let i = Math.max(0, rows.length - 32); i < rows.length; i++) {
      const row = rows[i];
      if (row.closest('[data-message-id]') && !row.hasAttribute('data-message-id')) continue;
      if (!row.hasAttribute('data-message-id') && row.querySelector('[data-message-id]')) continue;
      const id = row.dataset.messageId;
      if (nodes.has(row) || (id && seen.has(id))) continue;
      const body = row.querySelector('[data-message-text], [dir=auto]:last-child') ?? row;
      const text = body.innerText?.trim();
      if (!text) continue;
      nodes.add(row);
      if (id) seen.add(id);
      if (seen.size > 1024) seen.delete(seen.values().next().value);
      if (row.closest('[data-is-self="true"]') || /^(you|sayzen notetaker)$/i.test(row.dataset.senderName)) continue;
      if (text.length <= 540 && /^(?:hey[, ]+)?@?say\s?zen\b/i.test(text)) messages.push({text, sender:row.dataset.senderName?.slice(0,150)});
    }
    return messages;
  }
  drain();
  return drain;
}
