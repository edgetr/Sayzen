import { expect, test } from "vitest";
import { mapConcurrent } from "./asyncWork";

function held<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

test("bounded reads refill free slots and return input order after out of order completion", async () => {
  const gates = Array.from({ length: 6 }, () => held<number>());
  const started: number[] = [];
  const work = mapConcurrent([0, 1, 2, 3, 4, 5], index => { started.push(index); return gates[index].promise; }, 2);
  expect(started).toEqual([0, 1]);
  gates[1].resolve(10);
  await Promise.resolve();
  expect(started).toEqual([0, 1, 2]);
  gates.forEach((gate, index) => gate.resolve(index * 10));
  expect(await work).toEqual([0, 10, 20, 30, 40, 50]);
});

test("a failed read leaves queued work alone and waits for active reads to settle", async () => {
  const gates = [held<number>(), held<number>()];
  const started: number[] = [];
  let settled = false;
  const work = mapConcurrent([0, 1, 2, 3], index => { started.push(index); return gates[index].promise; }, 2)
    .catch(error => { settled = true; return error; });
  gates[0].reject("refused");
  await Promise.resolve();
  expect(settled).toBe(false);
  expect(started).toEqual([0, 1]);
  gates[1].resolve(1);
  expect(await work).toBe("refused");
  expect(started).toEqual([0, 1]);
});
