# Sayzen 2.1.0 local release candidate

The installed test build is **2.1.0.4**, built from application code at `39088ec` and installed through Sayzen’s signed local Sparkle feed. Nothing was published or merged. The feed remains on this Mac until the owner merges the change and runs the documented cleanup.

## Verification

- The final Swift suite passed 577 tests, with four environment-dependent skips and no failures. The signed-app cache probe ran separately from those skipped tests.
- TypeScript checking and the web production build passed. The signed package passed `verify-package.py` and strict code-signature verification, with the existing Keychain helper unchanged.
- Both independent source reviews passed after their findings were repaired. Coverage includes cancellation and late callbacks, coding delivery and refused handoffs, exact approval ownership, private-result retention, model selection and speech echo suppression.
- In the installed app, six independent Sayzen workers completed arithmetic, translation and drafting fixtures. A correction returned to the first task and produced its Turkish result. A harmless `sleep 15` task also completed through Sayzen’s native tool path. Settings toggled between shared and split model roles, and History retained completed turns.
- Native Liquid Glass rendering, reopening the island, starting and ending listening, Home and Assistant settings were checked in the installed app. The current accent and design language were preserved.
- The overlay simulator verified the black MacBook island and external-display layout, a correction, completion out of order, unchanged selection, scrolling to task 10, and English/Turkish states in light/dark appearance.

## Anthropic cache evidence

The signed app used synthetic prompts and a synthetic tool; it accessed no files or personal services for the probe. [The report](cache-report.json) records seven successful requests, including stable-prefix reads, growing conversation reads with changing timestamps, and a cached tool loop. The final probe’s estimated cost was **$0.00101704**. Earlier probes cost an estimated $0.00104410 and $0.00104662, for a probe total of $0.00310776. Normal UI task runs were not separately metered.

The estimate uses [Anthropic’s Haiku 5.5 prices](https://platform.claude.com/docs/en/models/haiku-5-5/overview). Cache hits depend on matching prefixes, minimum prompt size and expiry; the implementation does not claim that every request will hit cache.

## Evidence

[Installed-app walkthrough](walkthrough.mp4) shows the final app, model controls, completed fixture work and the compact listening island. It is a silent recording rather than a headset or distant-room demonstration.

![Installed model settings](models.png)

![Installed Home after the live correction](home.png)

![Installed Liquid Glass island](native-island.png)

The next images are **overlay simulator evidence**, not recordings of physical hover or a second hardware display.

![Correction stays in task 3](simulator-correction.jpg)

![Completion out of order preserves task 3](simulator-completion.jpg)

![The bounded task rail scrolls beyond five](simulator-scroll.jpg)

![Turkish labels in dark appearance](simulator-tr-dark.jpg)

## Remaining hardware checks

Physical pointer hover could not be certified through the automation cursor. Wake-word recognition, spoken Stop, interruption through a Bluetooth headset and use from another room still need a physical user test. Speech and Stop ownership paths have unit coverage, but those tests are not hardware acceptance. OpenAI/OpenRouter role choices were checked in settings and source, while live requests in this run used Anthropic. No live coding-agent job was launched; coding handoff behavior was checked through source review and tests. Context-dependent held Commands retain their existing foreground picture, selection and approval path.
