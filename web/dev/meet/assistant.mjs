import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { evidence } from './evidence.mjs';

const binary = fileURLToPath(new URL('../../../dist/MeetLab.app/Contents/MacOS/Sayzen', import.meta.url));

// The dedicated debug build resolves the saved Assistant models and opens the sealed
// credential store. No API keys, meeting content in argv or general-purpose tool access.
function invoke(mode, input, signal, usage) {
  return new Promise((resolve, reject) => {
    const child = execFile(binary, ['--meet-lab', mode], {
      env:{HOME:process.env.HOME, PATH:'/usr/bin:/bin'}, signal,
      timeout:mode === 'selection' ? 5000 : 30000, maxBuffer:65536,
    }, (error, stdout, stderr) => {
      if (error) return reject(error);
      try {
        if (/^\d+ \d+ \d+ \d+$/.test(stderr)) usage?.(stderr.split(' ').map(Number));
        resolve(JSON.parse(stdout));
      } catch (error) { reject(error); }
    });
    child.stdin.on('error', reject);
    child.stdin.end(input);
  });
}

export async function configuredProvider(usage) {
  const selection = await invoke('selection');
  return {selection, generate:(payload, signal) => invoke('infer', JSON.stringify({...payload, selection}), signal, usage)};
}

export function addressed(text, spoken) {
  const match = /^(?:hey[, ]+)?@?say\s?zen(?: notetaker)?[\s,:!?–—-]+(.+)$/i.exec(text.trim());
  const question = match?.[1].trim();
  if (!question || question.length > 500) return '';
  if (spoken && !/^(?:who|when|what|why|how|which|where|is|are|can|could|would|will|did|do|does|please|summari[sz]e|recap|explain|remind|list|give|tell|help|clarify|share|suggest|draft|repeat)\b/i.test(question)) return '';
  if (spoken && /^(?:is|will|can|could|would|does|did) (?:taking|listening|join|take|record|write|hear|answer)\b/i.test(question)) return '';
  return question;
}

function publicText(text) {
  const answer = text.trim().replace(/\s+/gu, ' ');
  if (!answer || answer.length > 480 || /[\p{Cc}\p{Cf}@]|:\/\/|\b[\w-]+\.[a-z]{2,}\b/iu.test(answer)) throw Error('unsafe');
  return '↳ ' + answer;
}

export class Assistant {
  turns = new Map();
  handled = new Set();
  waiting = new Map();
  queue = [];
  revision = 0;
  attempts = 0;
  nextReply = 0;
  enabled = true;

  constructor({generate, send, show, settle = 1600, cooldown = 5000, interval = 180000}) {
    Object.assign(this, {generate, send, show, settle, cooldown, interval});
  }

  ingest(patch, messages = []) {
    for (const turn of patch) {
      this.turns.set(turn.id, turn);
      this.revision++;
      if (!this.enabled || this.handled.has(turn.id) || this.ended) continue;
      clearTimeout(this.waiting.get(turn.id));
      this.waiting.delete(turn.id);
      const question = addressed(turn.text, true);
      if (!question || /^(?:you|sayzen notetaker)$/i.test(turn.speaker)) continue;
      this.waiting.set(turn.id, setTimeout(() => {
        this.waiting.delete(turn.id);
        this.handled.add(turn.id);
        this.enqueue(question, turn);
      }, this.settle));
    }
    if (this.ended) return;
    if (this.enabled) for (const message of messages) {
      const question = addressed(message.text, false);
      if (question) this.enqueue(question, null, message.sender);
    }
    if (patch.length && !this.refresh) {
      this.refresh = setTimeout(() => {
        this.refresh = null;
        this.summarize();
      }, this.interval);
    }
  }

  enqueue(question, turn, asker = turn?.speaker) {
    if (this.queue.length >= 3 || this.attempts >= 60) return this.show({reply:'busy'});
    this.queue.push({question, turn, asker});
    this.pump();
  }

  async pump() {
    if (this.reply || !this.enabled || !this.queue.length || this.ended) return;
    const delay = this.nextReply - Date.now();
    if (delay > 0) {
      clearTimeout(this.timer);
      this.timer = setTimeout(() => this.pump(), delay);
      return;
    }
    const {question, turn, asker} = this.queue.shift();
    const request = this.reply = new AbortController();
    let sources = [];
    const valid = () => sources.every(row => this.turns.get(row.id) === row) && !request.signal.aborted && !this.ended && this.enabled &&
      (!turn || this.turns.get(turn.id)?.text === turn.text);
    try {
      if (!valid() || this.attempts >= 60) return;
      this.attempts++;
      this.nextReply = Date.now() + this.cooldown;
      this.show({reply:'answering'});
      const excerpts = evidence([...this.turns.values()], question);
      sources = excerpts.map(item => this.turns.get(item.id));
      const answer = await this.generate({question, asker, excerpts}, request.signal);
      if (!valid()) return;
      if (!await this.send(publicText(answer), valid)) throw Error('unconfirmed');
      this.show({reply:'answered'});
    } catch {
      if (valid()) this.show({reply:'replyFailed'});
    } finally {
      if (this.reply === request) {
        if (!valid() && !this.ended && this.enabled) this.show({reply:''});
        this.reply = null;
        this.pump();
      }
    }
  }

  setReplies(enabled) {
    this.enabled = enabled;
    if (!enabled) {
      for (const timer of this.waiting.values()) clearTimeout(timer);
      this.waiting.clear();
      clearTimeout(this.timer);
      this.queue = [];
      this.reply?.abort();
    }
    this.show({reply:enabled ? '' : 'muted'});
  }

  async summarize() {
    if (this.closed || !this.revision || this.finished === this.revision || this.summary) return;
    const revision = this.revision;
    const request = this.summary = new AbortController();
    this.show({recapStatus:'summarizing'});
    try {
      const excerpts = evidence([...this.turns.values()]);
      const text = await this.generate({question:'', excerpts}, request.signal);
      if (!this.closed && (!this.ended || this.revision === revision)) {
        this.show({recapStatus:'', recap:text, sources:excerpts});
        this.finished = revision;
      }
    } catch {
      if (!this.closed) this.show({recapStatus:'recapFailed'});
    } finally {
      this.summary = null;
      if (this.finalized && revision !== this.revision) this.summarize();
      else if (this.finalized) this.turns.clear();
    }
  }

  stop() {
    this.ended = true;
    this.setReplies(false);
    clearTimeout(this.refresh);
  }

  finish(patch) {
    this.finalized = true;
    this.ingest(patch);
    if (this.finished === this.revision || this.closed) this.turns.clear();
    else this.summarize();
  }

  close() {
    this.closed = true;
    this.stop();
    this.summary?.abort();
    this.turns.clear();
  }
}
