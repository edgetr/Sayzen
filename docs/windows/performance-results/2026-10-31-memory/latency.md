# Corrected show checks

Bridge request to visible DOM plus a frame, in milliseconds; not DWM presentation. Cells show first / maximum repeat. Five shows each for pill/island/toast, three each for notice/approval. CDP context destruction during navigation is retried without resetting the request clock. Notices are dismissed with their button before the next fixture.

| Policy | Pill | Island | Toast | Notice | Approval |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0 | 67.6 / 26.8 | 223.0 / 29.1 | 83.5 / 45.7 | 191.0 / 187.8 | 454.8 / 458.1 |
| a | 60.9 / 45.9 | 228.4 / 38.0 | Timed out (>10,000) | 33.9 / 25.1 | 454.8 / 430.5 |
| b | 70.8 / 52.1 | 231.7 / 34.4 | Timed out (>10,000) | 39.3 / 83.0 | 442.3 / 428.0 |
| c | 57.9 / 37.3 | 240.8 / 35.7 | Timed out (>10,000) | 40.9 / 28.9 | 459.5 / 432.2 |
| d | 64.8 / 28.4 | 228.2 / 27.9 | 715.2 / 48.5 | 194.5 / 188.1 | 448.8 / 446.5 |
| e-a | 64.0 / 29.9 | 227.0 / 28.0 | 80.0 / 47.4 | 187.3 / 189.2 | 442.7 / 434.5 |
| e-b | 63.8 / 31.1 | 223.4 / 27.6 | 78.8 / 45.1 | 187.9 / 188.7 | 444.7 / 429.5 |