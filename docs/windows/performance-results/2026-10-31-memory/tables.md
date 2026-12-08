# Process memory and show latency evidence

Each cell is mean private MiB / working-set MiB / CPU percent (one logical core = 100%). Samples are Get-Process properties by PID; CPU uses TotalProcessorTime deltas.

## a-A

Duration 182.9 seconds. Executable SHA-256 `308D6C586A1F237889D52F0B7F933FC51BF74A05216180B1948F1A1363A24746`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 4604 | 37 | 29.85 | 80.85 | 0.068 |
| browser | 41416 | 37 | 43.52 | 140.55 | 0.094 |
| crashpad | 1732 | 37 | 3.00 | 16.08 | 0.000 |
| GPU | 624 | 37 | 156.95 | 180.24 | 0.000 |
| network | 4076 | 37 | 12.06 | 41.38 | 0.034 |
| utility | 24804 | 37 | 7.84 | 23.47 | 0.000 |
| index.html | 13784 | 37 | 42.25 | 98.46 | 0.393 |
| voice.html | 43180 | 37 | 28.07 | 70.98 | 0.009 |
| island.html | 16544 | 37 | 29.58 | 71.43 | 0.017 |
| toast.html | 25484 | 37 | 27.08 | 66.43 | 0.009 |
| utility | 40368 | 37 | 8.25 | 59.97 | 0.000 |
| Total | | | 388.47 | 849.84 | 0.624 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 75.2 | 26.5 | 28.2 | 28.2 |
| island | 223.4 | 25.7 | 45.6 | 45.6 |
| toast | 91.6 | 48.9 | 54.6 | 54.6 |
| noticeRepeats | 191.4 | 189.7 | 192.9 | 192.9 |
| approvalRepeats | 520.6 | 436.2 | 448.2 | 448.2 |

## a-A2

Duration 182.9 seconds. Executable SHA-256 `308D6C586A1F237889D52F0B7F933FC51BF74A05216180B1948F1A1363A24746`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 37552 | 37 | 29.89 | 80.96 | 0.137 |
| browser | 45200 | 37 | 43.55 | 137.43 | 0.197 |
| crashpad | 43844 | 37 | 3.08 | 16.86 | 0.009 |
| GPU | 30232 | 37 | 189.02 | 181.62 | 0.009 |
| network | 23336 | 37 | 12.02 | 41.33 | 0.009 |
| utility | 1040 | 37 | 7.85 | 23.51 | 0.000 |
| index.html | 19852 | 37 | 44.43 | 100.96 | 0.461 |
| voice.html | 4296 | 37 | 28.42 | 71.19 | 0.009 |
| island.html | 41740 | 37 | 29.70 | 71.49 | 0.009 |
| toast.html | 41176 | 37 | 26.99 | 66.39 | 0.009 |
| utility | 4964 | 37 | 8.24 | 59.96 | 0.000 |
| Total | | | 423.20 | 851.71 | 0.846 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 66.9 | 26.5 | 28.8 | 28.8 |
| island | 224.2 | 25.0 | 30.6 | 30.6 |
| toast | 77.7 | 49.6 | 56.4 | 56.4 |
| noticeRepeats | 191.3 | 190.6 | 193.7 | 193.7 |
| approvalRepeats | 462.5 | 434.8 | 449.0 | 449.0 |

## a-B

Duration 182.9 seconds. Executable SHA-256 `308D6C586A1F237889D52F0B7F933FC51BF74A05216180B1948F1A1363A24746`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 32544 | 37 | 30.31 | 81.25 | 0.111 |
| browser | 33820 | 37 | 42.79 | 137.41 | 0.068 |
| crashpad | 11916 | 37 | 3.01 | 16.09 | 0.000 |
| GPU | 9656 | 37 | 172.26 | 183.94 | 0.000 |
| network | 34748 | 37 | 12.02 | 41.32 | 0.009 |
| utility | 24748 | 37 | 7.85 | 23.47 | 0.009 |
| index.html | 41548 | 37 | 44.48 | 100.28 | 0.239 |
| voice.html | 13936 | 37 | 26.07 | 67.80 | 0.000 |
| island.html | 7468 | 37 | 28.66 | 71.41 | 0.000 |
| toast.html | 42516 | 37 | 24.34 | 65.13 | 0.000 |
| utility | 25880 | 37 | 8.24 | 59.94 | 0.000 |
| Total | | | 400.03 | 848.04 | 0.436 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 46.2 | 31.3 | 37.4 | 37.4 |
| island | 233.5 | 31.5 | 38.7 | 38.7 |
| toast | Failed / unavailable | | | |
| noticeRepeats | Failed / unavailable | | | |
| approvalRepeats | Failed / unavailable | | | |

## b-A2

Duration 182.9 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 21668 | 37 | 30.42 | 81.31 | 0.060 |
| browser | 45712 | 37 | 43.05 | 137.45 | 0.111 |
| crashpad | 24228 | 37 | 3.00 | 16.08 | 0.009 |
| GPU | 45424 | 37 | 161.22 | 181.73 | 0.009 |
| network | 3928 | 37 | 12.04 | 41.38 | 0.009 |
| utility | 18392 | 37 | 7.89 | 23.53 | 0.009 |
| index.html | 20616 | 37 | 43.52 | 100.28 | 0.376 |
| voice.html | 4996 | 37 | 28.49 | 71.23 | 0.017 |
| island.html | 39464 | 37 | 29.46 | 71.43 | 0.009 |
| toast.html | 41912 | 37 | 25.86 | 66.27 | 0.000 |
| utility | 24764 | 37 | 8.37 | 60.10 | 0.009 |
| Total | | | 393.32 | 850.79 | 0.615 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 70.4 | 28.2 | 28.4 | 28.4 |
| island | 219.8 | 25.3 | 27.1 | 27.1 |
| toast | 79.7 | 46.4 | 55.2 | 55.2 |
| noticeRepeats | 190.7 | 192.0 | 196.4 | 196.4 |
| approvalRepeats | 454.1 | 442.6 | 452.3 | 452.3 |

## b-B

Duration 182.9 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 34824 | 37 | 29.99 | 80.95 | 0.094 |
| browser | 33576 | 37 | 42.67 | 137.38 | 0.111 |
| crashpad | 23244 | 37 | 3.00 | 16.08 | 0.000 |
| GPU | 33272 | 37 | 156.66 | 179.42 | 0.017 |
| network | 32340 | 37 | 12.09 | 41.40 | 0.009 |
| utility | 19328 | 37 | 7.84 | 23.51 | 0.009 |
| index.html | 26452 | 37 | 43.45 | 99.42 | 0.496 |
| voice.html | 16552 | 37 | 27.98 | 34.08 | 0.068 |
| island.html | 9804 | 37 | 30.24 | 32.18 | 0.009 |
| toast.html | 5748 | 37 | 25.63 | 25.98 | 0.000 |
| utility | 29472 | 37 | 8.29 | 60.00 | 0.009 |
| Total | | | 387.83 | 730.41 | 0.821 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 63.4 | 29.8 | 37.7 | 37.7 |
| island | 227.6 | 34.6 | 40.7 | 40.7 |
| toast | Failed / unavailable | | | |
| noticeRepeats | Failed / unavailable | | | |
| approvalRepeats | Failed / unavailable | | | |

## base0

Duration 182.9 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 17520 | 37 | 30.09 | 81.10 | 0.094 |
| browser | 23316 | 37 | 41.98 | 137.30 | 0.111 |
| crashpad | 5636 | 37 | 3.01 | 16.08 | 0.000 |
| GPU | 25028 | 37 | 161.60 | 181.96 | 0.017 |
| network | 16084 | 37 | 12.10 | 41.39 | 0.026 |
| utility | 31088 | 37 | 7.87 | 23.50 | 0.009 |
| index.html | 31360 | 37 | 47.12 | 102.10 | 0.521 |
| voice.html | 14096 | 37 | 29.47 | 71.04 | 0.009 |
| island.html | 14216 | 37 | 29.61 | 71.21 | 0.009 |
| toast.html | 12032 | 37 | 27.17 | 66.45 | 0.009 |
| utility | 28924 | 37 | 8.28 | 60.04 | 0.000 |
| Total | | | 398.31 | 852.17 | 0.803 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 63.7 | 26.5 | 30.3 | 30.3 |
| island | 229.4 | 25.5 | 28.7 | 28.7 |
| toast | 78.7 | 47.5 | 59.8 | 59.8 |
| noticeRepeats | 191.5 | 188.5 | 192.8 | 192.8 |
| approvalRepeats | 445.6 | 436.2 | 449.8 | 449.8 |

## c-A2

Duration 183.1 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| browser | 25768 | 37 | 2.57 | 14.80 | 0.000 |
| Sayzen | 38216 | 37 | 29.99 | 81.06 | 0.102 |
| browser | 33140 | 37 | 43.73 | 140.63 | 0.102 |
| crashpad | 43000 | 37 | 3.00 | 16.08 | 0.009 |
| GPU | 35312 | 37 | 157.53 | 181.29 | 0.000 |
| network | 29928 | 37 | 12.07 | 41.35 | 0.017 |
| utility | 39520 | 37 | 7.85 | 23.51 | 0.000 |
| index.html | 39416 | 37 | 44.23 | 99.88 | 0.384 |
| voice.html | 42160 | 37 | 29.22 | 71.09 | 0.017 |
| island.html | 17924 | 37 | 28.62 | 71.53 | 0.017 |
| toast.html | 24600 | 37 | 27.03 | 66.40 | 0.009 |
| utility | 17416 | 37 | 8.28 | 60.03 | 0.000 |
| Total | | | 394.12 | 867.66 | 0.657 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 60.4 | 28.2 | 28.6 | 28.6 |
| island | 226.0 | 24.9 | 26.5 | 26.5 |
| toast | 76.4 | 44.9 | 51.8 | 51.8 |
| noticeRepeats | 189.9 | 187.0 | 187.3 | 187.3 |
| approvalRepeats | 447.0 | 437.7 | 445.5 | 445.5 |

## c-B

Duration 182.9 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 37552 | 37 | 30.06 | 80.99 | 0.137 |
| browser | 29068 | 37 | 43.40 | 140.07 | 0.120 |
| crashpad | 41208 | 37 | 3.00 | 16.08 | 0.000 |
| GPU | 10248 | 37 | 158.90 | 182.42 | 0.026 |
| network | 5960 | 37 | 12.03 | 41.34 | 0.026 |
| utility | 21548 | 37 | 7.87 | 23.51 | 0.000 |
| index.html | 25676 | 37 | 44.27 | 100.24 | 0.436 |
| voice.html | 25176 | 37 | 28.51 | 69.79 | 0.000 |
| island.html | 22692 | 37 | 28.68 | 70.75 | 0.000 |
| toast.html | 8972 | 37 | 26.90 | 66.42 | 0.000 |
| utility | 15052 | 37 | 8.28 | 59.99 | 0.000 |
| Total | | | 391.91 | 851.60 | 0.744 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 70.7 | 29.0 | 41.1 | 41.1 |
| island | 242.9 | 34.4 | 35.7 | 35.7 |
| toast | Failed / unavailable | | | |
| noticeRepeats | 37.8 | 24.8 | 24.9 | 24.9 |
| approvalRepeats | 459.5 | 442.7 | 446.6 | 446.6 |

## d-A2

Duration 182.9 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 17044 | 37 | 30.16 | 81.06 | 0.145 |
| browser | 11280 | 37 | 41.97 | 137.42 | 0.179 |
| crashpad | 26752 | 37 | 3.01 | 16.08 | 0.000 |
| GPU | 15080 | 37 | 157.67 | 184.26 | 0.017 |
| network | 40080 | 37 | 12.09 | 41.45 | 0.009 |
| utility | 8428 | 37 | 7.92 | 23.66 | 0.009 |
| index.html | 6780 | 37 | 44.22 | 100.47 | 0.367 |
| voice.html | 45616 | 37 | 29.43 | 71.38 | 0.000 |
| island.html | 27384 | 37 | 29.78 | 71.84 | 0.009 |
| toast.html | 24872 | 37 | 27.09 | 66.51 | 0.000 |
| utility | 12496 | 37 | 8.37 | 60.17 | 0.009 |
| Total | | | 391.71 | 854.29 | 0.744 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 64.4 | 28.2 | 29.1 | 29.1 |
| island | 229.6 | 27.0 | 36.9 | 36.9 |
| toast | 77.4 | 41.4 | 55.9 | 55.9 |
| noticeRepeats | 193.9 | 187.7 | 188.4 | 188.4 |
| approvalRepeats | 451.6 | 434.4 | 437.4 | 437.4 |

## d-B

Duration 182.6 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 21608 | 37 | 30.29 | 81.11 | 0.128 |
| browser | 25460 | 37 | 41.48 | 138.23 | 0.103 |
| crashpad | 14056 | 37 | 3.01 | 16.08 | 0.000 |
| GPU | 16688 | 37 | 148.07 | 171.11 | 0.000 |
| network | 26768 | 37 | 11.96 | 41.26 | 0.009 |
| utility | 20700 | 37 | 7.84 | 23.45 | 0.000 |
| index.html | 34452 | 37 | 43.70 | 100.50 | 0.368 |
| voice.html | 43656 | 37 | 29.21 | 70.96 | 0.017 |
| island.html | 13060 | 37 | 29.51 | 71.47 | 0.017 |
| utility | 33996 | 37 | 8.22 | 55.94 | 0.000 |
| Total | | | 353.30 | 770.12 | 0.642 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 66.1 | 26.5 | 26.8 | 26.8 |
| island | 226.0 | 26.2 | 27.2 | 27.2 |
| toast | Failed / unavailable | | | |
| noticeRepeats | 193.3 | 189.4 | 191.1 | 191.1 |
| approvalRepeats | 442.1 | 443.4 | 445.8 | 445.8 |

## e-a-A2

Duration 182.7 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 35188 | 37 | 30.07 | 80.50 | 0.128 |
| browser | 1968 | 37 | 41.07 | 135.23 | 0.094 |
| crashpad | 5792 | 37 | 2.99 | 16.05 | 0.000 |
| GPU | 16088 | 37 | 155.09 | 179.03 | 0.017 |
| network | 20224 | 37 | 11.53 | 40.53 | 0.000 |
| utility | 25228 | 37 | 7.52 | 22.96 | 0.000 |
| index.html | 31212 | 37 | 40.90 | 96.68 | 0.436 |
| voice.html | 8740 | 37 | 28.63 | 70.21 | 0.009 |
| island.html | 14456 | 37 | 28.75 | 70.47 | 0.009 |
| toast.html | 6780 | 37 | 26.13 | 65.22 | 0.009 |
| utility | 12856 | 37 | 8.01 | 59.54 | 0.000 |
| Total | | | 380.68 | 836.42 | 0.701 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 62.1 | 26.6 | 29.4 | 29.4 |
| island | 213.2 | 26.3 | 29.9 | 29.9 |
| toast | 76.0 | 41.8 | 48.8 | 48.8 |
| noticeRepeats | 187.7 | 189.1 | 190.7 | 190.7 |
| approvalRepeats | 449.3 | 434.6 | 437.4 | 437.4 |

## e-a-B

Duration 182.8 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 24368 | 37 | 30.04 | 81.00 | 0.077 |
| browser | 27708 | 37 | 41.88 | 137.33 | 0.111 |
| crashpad | 34932 | 37 | 3.01 | 16.08 | 0.009 |
| GPU | 40368 | 37 | 190.71 | 214.20 | 0.026 |
| network | 31220 | 37 | 12.13 | 41.46 | 0.000 |
| utility | 13096 | 37 | 7.91 | 23.57 | 0.000 |
| index.html | 29308 | 37 | 39.27 | 93.81 | 0.043 |
| voice.html | 26720 | 37 | 29.36 | 71.27 | 0.009 |
| island.html | 24492 | 37 | 29.70 | 71.71 | 0.009 |
| toast.html | 13668 | 37 | 27.34 | 66.75 | 0.009 |
| utility | 38584 | 37 | 8.32 | 60.05 | 0.000 |
| Total | | | 419.66 | 877.25 | 0.291 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 59.9 | 25.7 | 27.0 | 27.0 |
| island | 223.6 | 22.3 | 24.6 | 24.6 |
| toast | 81.9 | 41.1 | 43.2 | 43.2 |
| noticeRepeats | 192.8 | 186.7 | 188.2 | 188.2 |
| approvalRepeats | 447.6 | 431.2 | 433.1 | 433.1 |

## e-A

Duration 182.8 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 1800 | 37 | 30.22 | 80.84 | 0.111 |
| browser | 12396 | 37 | 40.35 | 135.33 | 0.137 |
| crashpad | 26176 | 37 | 3.00 | 16.06 | 0.000 |
| GPU | 23108 | 37 | 159.60 | 181.80 | 0.017 |
| network | 39084 | 37 | 11.57 | 40.63 | 0.026 |
| utility | 22788 | 37 | 7.58 | 23.06 | 0.009 |
| index.html | 39412 | 37 | 42.47 | 98.11 | 0.573 |
| voice.html | 35572 | 37 | 28.54 | 70.14 | 0.009 |
| island.html | 21944 | 37 | 31.56 | 73.30 | 0.034 |
| toast.html | 45356 | 37 | 26.52 | 65.59 | 0.009 |
| utility | 16944 | 37 | 8.08 | 59.64 | 0.009 |
| Total | | | 389.49 | 844.50 | 0.932 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 59.5 | 25.0 | 27.1 | 27.1 |
| island | 229.0 | 24.6 | 28.6 | 28.6 |
| toast | 72.0 | 36.4 | 38.5 | 38.5 |
| noticeRepeats | 186.5 | 185.9 | 185.9 | 185.9 |
| approvalRepeats | 449.1 | 430.2 | 430.2 | 430.2 |

## e-b-A2

Duration 183.0 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 8376 | 37 | 30.02 | 81.00 | 0.128 |
| browser | 34588 | 37 | 42.32 | 137.81 | 0.154 |
| crashpad | 39324 | 37 | 3.00 | 16.08 | 0.000 |
| GPU | 16572 | 37 | 156.85 | 180.67 | 0.000 |
| network | 42968 | 37 | 12.07 | 41.37 | 0.034 |
| utility | 24520 | 37 | 7.87 | 23.54 | 0.000 |
| index.html | 15868 | 37 | 44.75 | 100.97 | 0.521 |
| voice.html | 29308 | 37 | 31.96 | 73.85 | 0.017 |
| island.html | 20024 | 37 | 32.35 | 74.29 | 0.026 |
| toast.html | 33400 | 37 | 27.02 | 66.35 | 0.000 |
| utility | 23524 | 37 | 8.31 | 60.10 | 0.000 |
| Total | | | 396.51 | 856.03 | 0.880 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 61.1 | 23.6 | 31.8 | 31.8 |
| island | 225.2 | 25.4 | 26.1 | 26.1 |
| toast | 73.2 | 41.7 | 49.0 | 49.0 |
| noticeRepeats | 194.4 | 189.4 | 192.4 | 192.4 |
| approvalRepeats | 443.6 | 423.1 | 429.2 | 429.2 |

## e-b-B

Duration 182.8 seconds. Executable SHA-256 `3DC6E902C3EE8AFBD01BCB90221C954037C1C40B498FFD451E3021979B08A8E5`.

| Process | PID | Samples | Private MiB | WS MiB | CPU % |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sayzen | 31648 | 37 | 30.28 | 81.05 | 0.171 |
| browser | 33900 | 37 | 43.55 | 140.39 | 0.137 |
| crashpad | 23472 | 37 | 3.01 | 16.09 | 0.000 |
| GPU | 36416 | 37 | 190.37 | 214.13 | 0.026 |
| network | 33624 | 37 | 12.10 | 41.38 | 0.017 |
| utility | 42736 | 37 | 7.88 | 23.53 | 0.000 |
| index.html | 41620 | 37 | 37.79 | 37.35 | 0.051 |
| voice.html | 17132 | 37 | 30.89 | 73.80 | 0.009 |
| island.html | 42216 | 37 | 28.67 | 71.66 | 0.009 |
| toast.html | 21564 | 37 | 27.07 | 66.45 | 0.026 |
| utility | 37376 | 37 | 8.28 | 60.00 | 0.000 |
| Total | | | 419.88 | 825.82 | 0.445 |

| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |
| --- | ---: | ---: | ---: | ---: |
| pill | 53.1 | 24.1 | 27.3 | 27.3 |
| island | 227.4 | 25.9 | 26.3 | 26.3 |
| toast | 68.6 | 38.3 | 42.9 | 42.9 |
| noticeRepeats | 190.9 | 185.7 | 185.8 | 185.8 |
| approvalRepeats | 449.7 | 440.6 | 447.9 | 447.9 |
