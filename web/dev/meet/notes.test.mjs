// node --test dev/meet/notes.test.mjs   (from web/; no dependencies, every conversation is made up)
import assert from "node:assert/strict";
import { test } from "node:test";
import { buildNotes } from "./notes.mjs";

/** "Maya: text" lines, three seconds each with a second between them; ids are t1, t2, … */
const talk = (...lines) => lines.map((line, index) => {
  const [, speaker, text] = line.match(/^([^:]*): ?(.*)$/s);
  return { id: `t${index + 1}`, speaker, text, start: index * 4, end: index * 4 + 3 };
});
const notes = (...lines) => buildNotes(talk(...lines));

/** Where a sentence said alone ends up. */
const kindsOf = text => {
  const found = notes(`Maya: ${text}`);
  return ["decisions", "actions", "questions"].filter(kind => found[kind].length).join("+") || "nothing";
};
const table = (name, expected, sentences) => test(name, () => {
  for (const sentence of sentences) assert.equal(kindsOf(sentence), expected, sentence);
});

table("decisions said outright", "decisions", [
  "We decided to ship on Friday.",
  "We decided not to ship on Friday.",
  "Okay, so we've agreed on the smaller plan.",
  "We’re going with Postgres.",
  "The decision is to keep the old pricing.",
  "No, we decided to ship on Friday.",
  "We decided to ship on Friday unless legal says no.",
  "Not everyone loves it, but we decided to use Postgres.",
]);

table("decisions that aren't", "nothing", [
  "We haven't decided on a date.",
  "I don't think we decided that.",
  "I think we agreed on Friday.",
  "We decided on Friday, I think.",
  "Maybe we decided too early.",
  "When we decided to ship, the tests were red.",
  "Last year we decided to use Postgres.",
  "He said we decided to ship.",
  "Customers say we agreed to refunds.",
  "We are not going with Postgres.",
  "We agreed to disagree.",
  "The decision is still open.",
  "If we decided to ship, support would need a week.",
  "We decided",
]);

table("a proposal alone decides nothing", "nothing", [
  "Let's go with Postgres.",
  "We should ship on Friday.",
  "I propose we use the smaller plan.",
]);

table("actions", "actions", [
  "I'll send the deck tomorrow.",
  "I will, um, update the docs.",
  "I'm not sure about legal, so I'll ask them.",
  "I don't have it here, I'll send it tonight.",
  "I'll check that we don't lose any data.",
  "We need to fix the login page.",
  "Please review the draft by Friday.",
  "Action item: write the launch post.",
  "I can send the numbers tomorrow.",
  "I'll follow up.",
  "No problem, I'll send the deck.",
  "I'll make sure the docs get updated.",
  "We'll need to update the docs.",
  "I'll check if the backups work.",
]);

table("actions that aren't", "nothing", [
  "I won't send the deck.",
  "I'll not send the deck.",
  "I'll probably send the deck.",
  "Maybe I'll send the deck.",
  "If it breaks, I'll fix the build.",
  "I'll send the deck if I have time.",
  "I'll fix the build unless Omar does.",
  "I never said I'll send the deck.",
  "We don't need to update the docs.",
  "I'll be honest, this is late.",
  "I'll add that this is late.",
  "I'll share my screen.",
  "Let me check the numbers.",
  "The server will send an email.",
  "There are no action items for this week.",
  "I'll send",
]);

table("questions", "questions", [
  "Who owns the billing page?",
  "We agreed on Friday, right?",
  "Did we decide on a date?",
  "So how do we handle refunds",
  "How do we handle refunds.",
  "Can you send the deck by Friday?",
  "Is version 2.1 out yet?",
]);

table("small talk and look-alikes aren't questions", "nothing", [
  "Can you hear me?",
  "Can everyone see my screen?",
  "How are you?",
  "Hey, how is everyone doing today?",
  "Right?",
  "Does that make sense?",
  "What is important is the launch.",
  "What we do is simple.",
]);

test("a proposal someone else agrees to is a decision, and no longer a question", () => {
  assert.deepEqual(notes("Maya: Let's go with Postgres.", "Omar: Agreed.").decisions, ["t1"]);
  const asked = notes("Maya: Should we go with Postgres?", "Omar: Yeah, let's do that.");
  assert.deepEqual([asked.decisions, asked.questions], [["t1"], []]);
  for (const reply of ["Yeah, I think that's right. Agreed.", "No objections.", "Sounds good. Can you check if it scales?"]) {
    assert.deepEqual(notes("Maya: We should probably go with Postgres.", `Omar: ${reply}`).decisions, ["t1"], reply);
  }
});

test("agreement has to be somebody else's, explicit, soon and unopposed", () => {
  const undecided = {
    self: ["Maya: Let's go with Postgres.", "Maya: Agreed."],
    unnamed: [": Let's go with Postgres.", ": Agreed."],
    backchannel: ["Maya: Let's go with Postgres.", "Omar: Yeah."],
    hedged: ["Maya: Let's go with Postgres.", "Omar: Sounds good, but legal has to look."],
    opposedLater: ["Maya: Let's go with Postgres.", "Omar: Agreed.", "Lena: I disagree."],
    asked: ["Maya: Let's go with Postgres.", "Omar: Agreed?"],
  };
  for (const [name, lines] of Object.entries(undecided)) assert.deepEqual(notes(...lines).decisions, [], name);
  const [proposal, reply] = talk("Maya: Let's go with Postgres.", "Omar: Agreed.");
  assert.deepEqual(buildNotes([proposal, { ...reply, start: 300, end: 301 }]).decisions, []);
});

test("agreement goes to the latest proposal only", () => {
  const found = notes("Maya: Let's go with Postgres.", "Lena: Let's use SQLite.", "Omar: Sounds good.");
  assert.deepEqual(found.decisions, ["t2"]);
});

test("a request is an action once someone takes it on, a question until then", () => {
  const taken = notes("Maya: Can you send the deck by Friday?", "Omar: Sure, I'll send it.");
  assert.deepEqual([taken.actions, taken.questions], [["t1"], []]);
  const more = notes("Maya: Can you send the deck?", "Omar: Yes, I'll send it with the numbers tomorrow.");
  assert.deepEqual(more.actions, ["t1", "t2"]);
  for (const reply of ["No, I'm out.", "Sorry, I can't.", "Sure, but not this week.", "Yes, if I find it.", "What deck?"]) {
    const refused = notes("Maya: Can you send the deck by Friday?", `Omar: ${reply}`);
    assert.deepEqual([refused.actions, refused.questions[0]], [[], "t1"], reply);
  }
});

test("work for a named person counts only when they are in the call", () => {
  assert.deepEqual(notes("Maya Lind: Omar will send the deck.", "Omar Reyes: Hello.").actions, ["t1"]);
  assert.deepEqual(notes("Maya Lind: Zoe will send the deck.", "Omar Reyes: Hello.").actions, []);
  assert.deepEqual(notes("You: You will send an email here.", "Omar (Guest): Hello.").actions, []);
});

test("things taken back are dropped", () => {
  assert.deepEqual(notes("Maya: We decided to ship on Friday.", "Maya: Scratch that.").decisions, []);
  assert.deepEqual(notes("Maya: I'll send the deck.", "Omar: Thanks.", "Maya: Actually, I can't.").actions, []);
  assert.deepEqual(notes("Maya: We decided on Postgres. I'll send the deck. Scratch that, I'll send the notes.").decisions, ["t1"]);
  assert.deepEqual(notes("Maya: I'll send the deck, no wait, it's already out.").actions, []);
  assert.deepEqual(notes("Maya: Who owns billing now?", "Maya: Never mind.").questions, []);
  // Only the speaker can take their own words back this way.
  assert.deepEqual(notes("Maya: I'll send the deck.", "Omar: Never mind.").actions, ["t1"]);
});

test("a disputed or replaced decision goes, an unrelated open point doesn't touch it", () => {
  assert.deepEqual(notes("Maya: We decided to ship on Friday.", "Omar: We never agreed on that.").decisions, []);
  assert.deepEqual(notes("Maya: We decided on Postgres.", "Maya: We haven't decided on hosting.").decisions, ["t1"]);
  assert.deepEqual(notes("Maya: We're going with Postgres.", "Omar: Actually, we're going with SQLite.").decisions, ["t2"]);
  // An alternative nobody has taken up doesn't undo what was decided.
  assert.deepEqual(notes("Maya: We're going with Postgres.", "Omar: Let's use SQLite instead.").decisions, ["t1"]);
});

test("a revised caption replaces the earlier one, same id or not", () => {
  const draft = { id: "a", speaker: "Maya", text: "We decided to ship on Friday.", start: 0, end: 2 };
  const final = { ...draft, text: "We haven't decided to ship on Friday.", end: 3 };
  assert.deepEqual(buildNotes([draft, final]), { decisions: [], actions: [], questions: [], speakers: [{ name: "Maya", ids: ["a"] }] });
  assert.deepEqual(buildNotes([draft, { ...final, id: "b" }]),
    { decisions: [], actions: [], questions: [], speakers: [{ name: "Maya", ids: ["b"] }] });
  // The same words again later, or from someone else at the same moment, are not a revision.
  assert.deepEqual(buildNotes([draft, { ...draft, id: "b", start: 5, end: 7 }]).decisions, ["a", "b"]);
  assert.deepEqual(buildNotes([draft, { ...draft, id: "b", speaker: "Omar" }]).decisions, ["a", "b"]);
});

test("a sentence cut across captions is read whole", () => {
  const split = (first, second) => buildNotes([
    { id: "a", speaker: "Maya", text: first, start: 0, end: 2 },
    { id: "b", speaker: "Maya", text: second, start: 2.2, end: 4 },
  ]);
  assert.deepEqual(split("I don't think", "we decided to ship.").decisions, []);
  assert.deepEqual(split("I'll send", "the deck tomorrow.").actions, ["a"]);
  assert.deepEqual(split("The tests are green and", "we decided to ship.").decisions, ["b"]);
});

test("long, repetitive captions take time in proportion to their length", () => {
  const repeated = ["please ", "scratch that ", "i'll send it ", "we decided to ship ", "let's just ", "ok ok ", "if ", ".\" ", "?!", ", ", "   "];
  // One speaker who never finishes a sentence: everything is read as a single one.
  const nonstop = (phrase, count) => Array.from({ length: count }, (_, index) => ({
    id: String(index), speaker: "Maya", text: phrase.repeat(Math.ceil(8000 / phrase.length)), start: index * 4, end: index * 4 + 3.9,
  }));
  const began = performance.now();
  for (const phrase of repeated) buildNotes(nonstop(phrase, 100));
  // Everybody new: names are looked up, not tried one by one.
  buildNotes(Array.from({ length: 10_000 }, (_, index) => ({
    id: String(index), speaker: `Guest${"abcdefghij"[index % 10]} ${index}`, text: "We need to fix the login page.", start: index, end: index + 1,
  })));
  // About 0.3 s on a Mac; anything quadratic takes minutes.
  assert.ok(performance.now() - began < 5000);
});

test("speakers keep their names, in the order they spoke, and are never guessed", () => {
  assert.deepEqual(notes("Omar: Hello.", "Maya: Hello.", ": Hello.", "Omar : Welcome.").speakers, [
    { name: "Omar", ids: ["t1", "t4"] }, { name: "Maya", ids: ["t2"] }, { name: "", ids: ["t3"] },
  ]);
  assert.deepEqual(buildNotes([]), { decisions: [], actions: [], questions: [], speakers: [] });
});

test("a whole meeting, live: always real ids, input untouched, right at the end", () => {
  const turns = talk(
    "Maya Lind: Hi, can everyone hear me?",
    "Omar Reyes: Yes. How's it going?",
    "Maya Lind: Good. So, last week we decided to look at two databases.",
    "Lena Park: I compared them. Postgres costs more but we know it.",
    "Maya Lind: Should we go with Postgres?",
    "Omar Reyes: Yeah, sounds good.",
    "Lena Park: Agreed.",
    "Maya Lind: Great. Who writes the migration plan?",
    "Lena Park: I'll draft the plan by Thursday.",
    "Maya Lind: Omar, can you check the backup costs?",
    "Omar Reyes: Sure, will do.",
    "Omar Reyes: If they're high, I'll ask for a discount.",
    "Maya Lind: And we haven't decided on the launch date.",
    "Lena Park: I might send some options.",
    "Maya Lind: Okay, thanks everyone.",
  );
  const before = structuredClone(turns);
  for (let count = 0; count <= turns.length; count += 1) {
    const known = new Set(turns.slice(0, count).map(turn => turn.id));
    const { speakers, ...lists } = buildNotes(turns.slice(0, count));
    for (const ids of Object.values(lists)) {
      assert.equal(new Set(ids).size, ids.length);
      for (const id of ids) assert.ok(known.has(id));
    }
    assert.deepEqual(new Set(speakers.flatMap(speaker => speaker.ids)), known);
  }
  assert.deepEqual(turns, before);
  const { decisions, actions, questions } = buildNotes(turns);
  assert.deepEqual({ decisions, actions, questions }, { decisions: ["t5"], actions: ["t9", "t10"], questions: ["t8"] });
});
