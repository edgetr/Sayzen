# Contributing

Thanks for helping. Sayzen is licensed under the Apache License 2.0, and contributions come in under the same licence (section 5 of the licence).

## Sign off your commits

Every commit needs a `Signed-off-by` line, which certifies the [Developer Certificate of Origin](https://developercertificate.org): that you wrote the change, or otherwise have the right to submit it under this project's licence. `git commit -s` adds it, using your Git name and email.

## Before you open a pull request

- Read [AGENTS.md](AGENTS.md). It holds the project's rules for people and coding agents alike, and maps each area to the file you need to read before changing it.
- Keep a change to one thing, with a short imperative subject and a body that says why.
- Run the checks for what you touched: `swift build && swift test` for the Mac engine; `cd web && npx tsc --noEmit -p . && npm run build` for the pages; `cd windows && cargo test` for the Windows engine.
- Say what you checked and what you didn't (unit tests, the browser mock, the installed app).
- Only bring in your own work. Don't copy code, strings, sounds or icons from another app.
- After a dependency changes, regenerate `THIRD_PARTY_NOTICES.md` with `python3 scripts/third-party-notices.py`.

Pull requests are squash-merged.

## Security issues

Don't open a public issue. See [SECURITY.md](SECURITY.md).
