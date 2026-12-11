| model                          |       size |     params | backend    | threads |  fa |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | --------------: | -------------------: |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       2 |   1 |           pp512 |       253.16 ± 17.48 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       2 |   1 |            tg64 |         21.73 ± 1.55 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp512 |       344.97 ± 14.78 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            tg64 |         28.79 ± 2.15 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       4 |   1 |           pp512 |       496.77 ± 22.03 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       4 |   1 |            tg64 |         34.63 ± 1.33 |

build: 8820b08 (1)
