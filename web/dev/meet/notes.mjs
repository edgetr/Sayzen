// Live meeting notes without a model: rules that point at the turns worth a second look.
//
// Every string in `decisions`, `actions` and `questions` is the id of a turn that was really said. Nothing is
// paraphrased and nobody is named as an owner, so the worst mistake is pointing at the wrong turn, never a made-up fact.
// When a sentence is hedged, conditional, reported or disputed it is left out: a missing line is still in the transcript.
//
// English only. The rules read three things: what a sentence says, what the next few replies do with it (accept, object),
// and whether it is taken back afterwards.

/** @typedef {{id: string, speaker: string, text: string, start: number, end: number}} Turn */
/** @typedef {{decisions: string[], actions: string[], questions: string[], speakers: {name: string, ids: string[]}[]}} Notes */

const JOIN_SECONDS = 1.5;
const REPLY = { utterances: 3, seconds: 30 };
const TAKE_BACK = { utterances: 3, seconds: 45 };
// Captions are other people's text, so every step has a limit: a long or repetitive meeting costs time in proportion to
// its length, never its square.
const REVISION_TURNS = 6;
const REVISION_CHARS = 2000;
const GUARD_CHARS = 240;
const TAKE_BACK_ITEMS = 64;

const regex = (source, flags = "gi") => new RegExp(source.replace(/\s*\n\s*/g, ""), flags);

// Words that may sit between "I'll" and its verb. "not", "probably" and "try to" are missing on purpose.
const GAP = String.raw`(?:[\s,]+(?:uh|um|er|just|also|then|now|please|definitely|certainly|go ahead and|go and)){0,4}[\s,]+`;

// Work someone can be asked about later. A list, because "I'll be honest" and "I'll say this" look just like promises.
const WORK = String.raw`(?:follow up|look into|reach out|set up|take care of|work on|write up|put together|get back to
|clean up|circle back|add(?!\s+that\b)|ask|book|build|call(?!\s+(?:it|this|that)\b)|check|confirm|contact|create|deploy
|document|draft|email|file|finish|fix|handle|implement|investigate|invite|make sure|merge|message|open(?!\s+(?:with|by)\b)|order
|organi[sz]e|prepare|publish|record|remove|rename|research|review|revise|rewrite|schedule|send|share|ship|submit|test
|update|upload|verify|write)`;
const PHRASAL = /^(?:follow up|reach out|circle back)$/i;

// Things a group settles.
const CHOICE = String.raw`(?:not\s+)?(?:go with|stick with|switch to|adopt|build|cancel|choose|cut|delay|drop|hire
|keep(?!\s+(?:going|moving|it moving)\b)|launch|merge|move(?!\s+(?:on|along|forward|to the next)\b)|pick|postpone|release|remove
|schedule|ship|skip(?!\s+(?:to|ahead)\b)|use)`;

const DECIDED = regex(String.raw`\bwe(?:'ve|\s+have)?(?:\s+(?:just|now|finally|all|already))*\s+
(?:decided|agreed|chose|chosen|settled\s+on|signed\s+off\s+on)\b(?!\s+(?:to\s+disagree|(?:on\s+)?nothing)\b)
|\bwe(?:'re|\s+are)\s+going\s+with\b
|\b(?:the|our|final)\s+decision(?:\s+is\b|:)
(?!\s+(?:still|not|pending|open|up|yours|theirs|hard|difficult|unclear|due|tomorrow|next|made|being)\b)`);
const PROPOSED = regex(String.raw`\b(?:let's|(?:i\s+)?(?:propose|suggest|recommend)\s+(?:that\s+)?we|(?:should|shall)\s+we
|we\s+should|why\s+don't\s+we|how\s+about\s+we|we(?:'ll|\s+will))(?:\s+probably)?${GAP}${CHOICE}\b`);

const PROMISED = regex(String.raw`\bi(?:'ll|\s+will|'m\s+going\s+to|\s+am\s+going\s+to|'m\s+gonna)${GAP}(${WORK})\b
|\b(?:i|we|someone|somebody)(?:'ll|\s+will)?\s+(?:still\s+|really\s+)?(?:must|(?:need|needs|have|has)\s+to)${GAP}(${WORK})\b
|\bplease${GAP}(${WORK})\b`);
// An offer ("I can send it", "let me check") is a promise only when it says when.
const OFFERED = regex(String.raw`\b(?:i\s+can|let\s+me)${GAP}(${WORK})\b`);
const LISTED = regex(String.raw`\b(?:action\s+items?|to-?dos?|next\s+steps?)(?:\s+(?:is|are|for)\b|:)
(?!\s+(?:done|complete|completed|finished|closed|unclear|not|still|what)\b)`);
const REQUESTED = regex(String.raw`\b(?:can|could|would|will)\s+(?:you|someone|somebody|anyone)${GAP}(${WORK})\b`);
const DEADLINE = regex(String.raw`\b(?:today|tonight|tomorrow|this\s+(?:morning|afternoon|evening|week)|next\s+(?:week|month)
|(?:mon|tues|wednes|thurs|fri|satur|sun)day|by\s+(?:the\s+)?(?:end|noon|eod|\d)|after\s+(?:this|the)\s+(?:call|meeting))\b`, "i");

// Said about the call itself, over before the notes are read.
const MOMENTARY = /\b(?:(?:my|your|the|his|her|their) screen|(?:un)?muted?|a (?:sec|second|moment)|real quick|right back|some thoughts|some context)\b/i;

// Read in the words leading up to a match, so "we decided not to ship" stays a decision.
const UNSURE = regex(String.raw`\b(?:if|unless|whether|maybe|perhaps|might|possibly|probably|suppose|imagine|pretend|hypothetically
|wish|doubt|joking|no(?!\s*,|\s+problem\b)|not\s+(?:sure|certain|saying|that)
|(?:don't|didn't|doesn't|do\s+not|did\s+not|never)\s+(?:think|believe|say|mean|remember|recall)(?!\s*,)
|(?<!\b(?:as|like)\s+(?:i|we)\s+)(?:say|said|says|told|asked|thought|wrote))\b`, "i");
const RECOUNTED = regex(String.raw`\b(?:i\s+think|i\s+guess|i\s+believe|last\s+(?:week|month|quarter|year|time)|yesterday|previously
|originally|initially|when|after|since|before|until|once|how|why|what|where|reason|the\s+way)\b`, "i");
const RELATIVE = /\b(?:what|how|why|where|everything|anything)\b/i;
const HEDGED_END = /,?\s+(?:i think|i guess|i suppose|maybe|probably|or something|or not)\s*[.!…]*\s*$/i;
// Only a promise is undone by a condition after it: "we decided to ship unless legal says no" was still decided.
const CONDITIONAL = /\bunless\b|\bif (?:possible|(?:i|we) (?:have|get|find) (?:the )?(?:time|a chance))\b/i;
const NEW_CLAUSE = /[;—]|\b(?:but|however|though|(?<!\bif )so)\b/gi;

const LEAD = /^(?:[\s,.!]*\b(?:so|and|but|ok|okay|well|um|uh|er|hey|hi|right|yes|yeah|yep|alright|all right|now|sorry|great|cool|sure|perfect)\b[\s,.!]*)+/i;
const WH_QUESTION = /^(?:who|what|when|where|why|how|which)(?:'s|'re)?\s+(?:\w+\s+)?(?:is|are|was|were|do|does|did|can|could|should|will|would|have|has)\s+(?:we|you|i|they|it|he|she|there|this|that)\b/i;
const POLAR_QUESTION = /^(?:is|are|do|does|did|can|could|should|will|would|have|has)\s+(?:we|you|i|they|it|he|she|there|this|that|the|anyone|anybody|someone|somebody|everyone)\b/i;
const ASKING = /^(?:can|could|would|will)\s+(?:you|we|someone|somebody|anyone)\b/i;
const SMALL_TALK = regex(String.raw`\b(?:(?:hear|see)\s+(?:me|us|my|the\s+screen|it\s+(?:ok|okay|now))|(?:am\s+i|you're|are\s+you)\s+(?:on\s+)?mute[d]?
|how(?:'s|\s+is|\s+are)\s+(?:it\s+going|you|everyone|everybody|things)(?:\s+(?:doing|today|all))*(?=\s*\?)
|make(?:s)?\s+sense|know\s+what\s+i\s+mean|(?:get|getting)\s+started|(?:everyone|everybody|all)\s+here|who\s+just\s+joined
|(?:say|repeat)\s+that(?:\s+again)?|what\s+was\s+that|any\s+(?:other\s+)?questions|is\s+this\s+(?:thing\s+)?(?:on|working))(?!\w)`, "i");

const AGREES = regex(String.raw`^(?:agreed|i\s+agree|no\s+objections|(?:that\s+)?sounds\s+(?:good|great)|(?:that\s+)?works\s+for\s+me|that\s+works
|let's\s+do\s+(?:it|that)|i'm\s+(?:good|happy|fine|on\s+board)\s+with\s+(?:that|it)|i'm\s+on\s+board|go\s+for\s+it
|(?:that's|it's)\s+(?:settled|decided|agreed))\b`, "i");
const ACCEPTS = /^\s*(?:yes|yeah|yep|sure|ok|okay|absolutely|of course|will do|happy to|on it|no problem|got it|i'll|i will|i can)\b/i;
const OBJECTS = regex(String.raw`^\s*(?:no|nope|hmm)\b(?!\s+(?:problem|objections?|concerns?|worries))
|\b(?:disagree|not\s+sure|not\s+yet|hold\s+on|wait|let's\s+not|rather\s+not|but|unless|(?:yes|yeah|sure|ok|okay|only),?\s+if|can't|cannot|won't|couldn't|maybe
|(?:don't|do\s+not)\s+(?:think|agree|want|like|know|have\s+time))\b`, "i");

const TAKES_BACK = regex(String.raw`\b(?:scratch\s+that|strike\s+that|(?:scrap|(?<!don't\s)forget)\s+(?:that|it)(?=\s*(?:[,.!;]|$))
|i\s+take\s+(?:that|it)\s+back|never\s*mind(?=\s*(?:[,.!;]|$))|no,?\s+wait|wait,?\s+no\b(?!\s+one)|actually,?\s+no\b(?!\s+one)
|(?:actually|sorry),?\s+i\s+(?:can't|cannot|won't))(?!\w)`);
const DISPUTES = regex(String.raw`\b(?:didn't|did\s+not|haven't|have\s+not|never)\s+(?:actually\s+|really\s+)?(?:agreed?|decided?)
\s+(?:(?:to|on)\s+)?(?:that|this|it)\b|\b(?:that|this|it)(?:'s|\s+is|\s+was)(?:\s+not|n't)\s+(?:\w+\s+)?(?:decided|agreed|final|settled)\b`, "i");
const CORRECTS = /^(?:actually|on second thought|correction)\b(?!.*\balso\b)|\binstead\b/i;

const WORD = /[\p{L}\p{N}']+/gu;
const NAMED = regex(String.raw`(?<![\p{L}'-])(\p{Lu}[\p{L}'-]{1,40})(?:'ll|\s+will|\s+is\s+going\s+to|\s+(?:needs|has)\s+to)${GAP}(${WORK})\b`, "gu");

const wordsOf = text => text.toLowerCase().match(WORD) ?? [];
const different = (a, b) => a !== "" && b !== "" && a !== b;
const nearby = (earlier, later, limit) =>
  later.index - earlier.index <= limit.utterances && later.start - earlier.end <= limit.seconds;

/** True when two captions of one speaker are the same words at the same time, so the later one is a revision. */
function revises(later, earlier) {
  if (later.speaker === "" || later.speaker !== earlier.speaker) return false;
  if (later.start !== earlier.start && !(later.start < earlier.end && earlier.start < later.end)) return false;
  const [a, b] = [earlier, later].map(turn => wordsOf(turn.text.slice(0, REVISION_CHARS)));
  const left = new Map();
  for (const word of b) left.set(word, (left.get(word) ?? 0) + 1);
  let shared = 0;
  for (const word of a) {
    const count = left.get(word);
    if (!count) continue;
    left.set(word, count - 1);
    shared += 1;
  }
  return shared >= 0.6 * Math.min(a.length, b.length);
}

/** The turns as last heard: one per id, without the drafts a later caption replaced. */
function settle(turns) {
  const latest = new Map();
  for (const turn of turns) latest.set(turn.id, turn);
  const kept = [];
  for (const { id, speaker, text, start, end } of latest.values()) {
    const turn = {
      id, start, end, speaker: String(speaker ?? "").trim(),
      text: String(text ?? "").replace(/[\u2018\u2019]/g, "'").replace(/\s+/g, " ").replace(/[.?!…,]{4,}/g, run => run.slice(-3)).trim(),
    };
    if (!/[\p{L}\p{N}]/u.test(turn.text)) continue;
    for (let index = Math.max(0, kept.length - REVISION_TURNS); index < kept.length; index += 1) {
      if (!revises(turn, kept[index])) continue;
      kept.splice(index, 1);
      break;
    }
    kept.push(turn);
  }
  return kept;
}

/** Joins a sentence that captions cut in two, so "I don't think" still guards the "we decided that" after it. */
function utterancesOf(turns) {
  const utterances = [];
  for (const turn of turns) {
    const last = utterances.at(-1);
    const continues = last && turn.speaker !== "" && last.speaker === turn.speaker
      && turn.start - last.end <= JOIN_SECONDS && last.unfinished;
    if (continues) {
      last.parts.push({ at: last.text.length + 1, id: turn.id });
      last.text += ` ${turn.text}`;
      last.end = turn.end;
    } else {
      utterances.push({
        index: utterances.length, speaker: turn.speaker, text: turn.text, start: turn.start, end: turn.end,
        parts: [{ at: 0, id: turn.id }],
      });
    }
    utterances.at(-1).unfinished = !/[.?!…]["')\]]*$/.test(turn.text);
  }
  return utterances;
}

function* sentencesOf(text) {
  for (const match of text.matchAll(/\S[\s\S]*?(?:[.?!…]+["')\]]*(?=\s|$)|$)/g)) yield { at: match.index, text: match[0] };
}

/** The last few words before a match in its own clause: far enough for "I don't think", not a whole unpunctuated speech. */
function leadingTo(sentence, index) {
  const before = sentence.slice(Math.max(0, index - GUARD_CHARS), index).split(NEW_CLAUSE).at(-1);
  return before.trim().split(/\s+/).slice(-8).join(" ");
}

function isQuestion(sentence) {
  const text = sentence.replace(LEAD, "");
  if (/\?["')\]]*$/.test(sentence)) return true;
  if (WH_QUESTION.test(text) || ASKING.test(text)) return true;
  return !/[.!…]["')\]]*$/.test(sentence) && POLAR_QUESTION.test(text);
}

/** Whether at least `count` words follow `from`, without reading further than that. */
function hasWords(text, count, from = 0) {
  WORD.lastIndex = from;
  while (count > 0 && WORD.test(text)) count -= 1;
  WORD.lastIndex = 0;
  return count === 0;
}

const worthAsking = sentence => hasWords(sentence.replace(LEAD, ""), 3) && !SMALL_TALK.test(sentence);

/** The first match that nothing before it in its clause puts in doubt. */
function firstMatch(sentence, pattern, guards, accepts) {
  pattern.lastIndex = 0;
  for (let match; (match = pattern.exec(sentence));) {
    if (!accepts(match)) continue;
    const before = leadingTo(sentence, match.index);
    if (!guards.some(guard => guard.test(before))) return match;
  }
}

/** First names in the call: "Maya will send …" is somebody's work, "the server will send …" isn't. */
function firstNames(turns) {
  const names = new Set();
  for (const speaker of new Set(turns.map(turn => turn.speaker))) {
    const first = speaker.split(/\s+/, 1)[0];
    if (/^\p{Lu}[\p{L}'-]+$/u.test(first) && !/^(?:You|They|We|It|He|She|Unknown|Speaker|Guest)$/.test(first)) names.add(first);
  }
  return names;
}

/** What one sentence says on its own, before anybody has answered it. */
function readSentence(sentence, names) {
  const found = [];
  const add = (kind, match, extra) => found.push({ kind, at: match.index, ...extra });
  const endOf = match => match.index + match[0].length;
  const says = (match, count = 1) => hasWords(sentence, count, endOf(match));
  const complete = match => says(match) || PHRASAL.test(match.slice(1).findLast(Boolean) ?? "");
  const momentary = MOMENTARY.test(sentence);
  const question = isQuestion(sentence);

  const proposal = firstMatch(sentence, PROPOSED, [UNSURE], match => says(match));
  if (proposal && !momentary && !HEDGED_END.test(sentence)) add("proposal", proposal);

  if (question) {
    const request = firstMatch(sentence, REQUESTED, [UNSURE], complete);
    if (request && !momentary) add("request", request);
    if (worthAsking(sentence)) found.push({ kind: "question", at: sentence.length - sentence.trimStart().length });
    return found;
  }
  if (HEDGED_END.test(sentence)) return found;

  const decision = firstMatch(sentence, DECIDED, [UNSURE, RECOUNTED], match => says(match));
  if (decision) add("decision", decision);

  if (momentary || CONDITIONAL.test(sentence)) return found;
  const promise = [UNSURE, RELATIVE];
  const action = [
    firstMatch(sentence, PROMISED, promise, complete),
    firstMatch(sentence, NAMED, promise, match => names.has(match[1]) && complete(match)),
    DEADLINE.test(sentence) ? firstMatch(sentence, OFFERED, promise, complete) : undefined,
  ].filter(Boolean).sort((a, b) => a.index - b.index)[0]
    ?? firstMatch(sentence, LISTED, [UNSURE], match => says(match, 2));
  if (action) add("action", action, { bare: /^\s*(?:it|that|this|them|those)\s*[.!,…]*\s*$/i.test(sentence.slice(endOf(action), endOf(action) + 40)) });
  return found;
}

/**
 * Finds the turns that carry decisions, actions and questions. Pass the whole transcript so far, in order; a turn whose
 * caption was corrected can be passed again under the same id, and the last one counts.
 *
 * - decisions: said outright ("we decided…"), or proposed and then agreed to by someone else with nobody objecting.
 * - actions: a promise, a stated need, or a request someone took on. Never says whose it is.
 * - questions: asked, not "still open": the rules can't tell whether an answer settled one.
 * - speakers: the names as captioned, in the order they first spoke; "" when a caption had no name.
 *
 * @param {Turn[]} turns
 * @returns {Notes}
 */
export function buildNotes(turns) {
  const settled = settle(turns);
  const names = firstNames(settled);
  /** Everything found so far, oldest first. Items of one sentence share `sentence` and are taken back together. */
  const items = [];
  let sentenceCount = 0;

  /** What the last few utterances left open to a reply. */
  const repliable = utterance => {
    let first = items.length;
    while (first > 0 && utterance.index - items[first - 1].utterance.index <= REPLY.utterances) first -= 1;
    return items.slice(first).filter(item => nearby(item.utterance, utterance, REPLY));
  };
  const lastItem = (utterance, accepts) => {
    for (let index = items.length - 1; index >= Math.max(0, items.length - TAKE_BACK_ITEMS); index -= 1) {
      if (utterance.index - items[index].utterance.index > TAKE_BACK.utterances) return undefined;
      if (nearby(items[index].utterance, utterance, TAKE_BACK) && accepts(items[index])) return items[index];
    }
  };
  const takeBack = item => {
    if (!item) return;
    let end = items.lastIndexOf(item) + 1;
    let first = end - 1;
    while (items[first - 1]?.sentence === item.sentence) first -= 1;
    while (items[end]?.sentence === item.sentence) end += 1;
    items.splice(first, end - first);
  };

  for (const utterance of utterancesOf(settled)) {
    // First, what this does to what was just said.
    const sentences = [...sentencesOf(utterance.text)];
    const agrees = () => sentences.some(({ text }) => AGREES.test(text.replace(LEAD, "")) && !text.endsWith("?"));
    const open = repliable(utterance);
    if (open.length && OBJECTS.test(utterance.text)) {
      for (const item of open) if (item.kind === "proposal") item.contested = true;
    } else {
      const asked = open.findLast(item => item.kind === "request" || item.kind === "proposal");
      const answered = asked && different(asked.utterance.speaker, utterance.speaker);
      if (answered && asked.kind === "proposal" && agrees()) asked.accepted = utterance;
      if (answered && asked.kind === "request" && ACCEPTS.test(utterance.text)) asked.accepted = utterance;
    }

    // Then, what it says itself. A sentence is cut where the speaker takes something back.
    const { parts } = utterance;
    let part = 0;
    for (const sentence of sentences) {
      let from = 0;
      const pieces = [];
      for (const match of sentence.text.matchAll(TAKES_BACK)) {
        pieces.push({ at: from, text: sentence.text.slice(from, match.index), takenBack: true });
        from = match.index + match[0].length;
      }
      pieces.push({ at: from, text: sentence.text.slice(from), takenBack: false });

      for (const piece of pieces) {
        sentenceCount += 1;
        while (parts[part + 1]?.at <= sentence.at + piece.at) part += 1;
        if (DISPUTES.test(piece.text)) {
          takeBack(lastItem(utterance, item => item.kind === "decision" || (item.kind === "proposal" && item.accepted)));
        }
        const corrects = CORRECTS.test(piece.text.replace(LEAD, ""));
        const before = corrects ? lastItem(utterance, item => item.kind === "decision" || item.kind === "proposal") : undefined;
        for (const { at, ...item } of readSentence(piece.text, names)) {
          let said = part;
          while (parts[said + 1]?.at <= sentence.at + piece.at + at) said += 1;
          const replaces = item.kind === "decision" || item.kind === "proposal" ? before : undefined;
          items.push({ ...item, id: parts[said].id, utterance, sentence: sentenceCount, replaces });
        }
        if (piece.takenBack) {
          takeBack(lastItem(utterance, item => item.utterance === utterance
            || (utterance.speaker !== "" && item.utterance.speaker === utterance.speaker)));
        }
      }
    }
  }

  const isDecided = item => item.kind === "decision" || (item.kind === "proposal" && item.accepted && !item.contested);
  const isTaken = item => item.kind === "action" || (item.kind === "request" && item.accepted);
  const replaced = new Set(items.filter(isDecided).map(item => item.replaces));
  const resolved = new Set(items.filter(item => item.kind !== "question" && (isDecided(item) || isTaken(item))).map(item => item.sentence));
  // "Sure, I'll send it" adds nothing to the request it answers.
  const answers = new Set(items.filter(item => item.kind === "request" && item.accepted).map(item => item.accepted));
  const ids = accepts => [...new Set(items.filter(accepts).map(item => item.id))];

  const speakers = new Map();
  for (const { speaker, id } of settled) {
    if (!speakers.has(speaker)) speakers.set(speaker, []);
    speakers.get(speaker).push(id);
  }

  return {
    decisions: ids(item => isDecided(item) && !replaced.has(item)),
    actions: ids(item => isTaken(item) && !(item.bare && answers.has(item.utterance))),
    questions: ids(item => item.kind === "question" && !resolved.has(item.sentence)),
    speakers: [...speakers].map(([name, spoken]) => ({ name, ids: spoken })),
  };
}
