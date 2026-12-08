/** Independent reads with a bounded number of workers and stable result order. All active reads settle
 *  before a failure is returned, and a failure prevents queued reads from starting. */
export async function mapConcurrent<Input, Output>(inputs: Input[], operation: (input: Input) => Promise<Output>, limit = 4): Promise<Output[]> {
  if (!Number.isInteger(limit) || limit < 1) throw new Error("A positive concurrency limit is required.");
  const output = new Array<Output>(inputs.length);
  let next = 0;
  let failed = false;
  const workers = await Promise.allSettled(Array.from({ length: Math.min(limit, inputs.length) }, async () => {
    while (!failed && next < inputs.length) {
      const index = next++;
      try { output[index] = await operation(inputs[index]); }
      catch (error) { failed = true; throw error; }
    }
  }));
  for (const worker of workers) if (worker.status === "rejected") throw worker.reason;
  return output;
}
