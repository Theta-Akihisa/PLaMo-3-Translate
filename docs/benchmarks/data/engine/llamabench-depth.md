| model                          |       size |     params | backend    | threads |  fa |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | --------------: | -------------------: |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            tg64 |         28.43 ± 0.77 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |     tg64 @ d512 |         27.16 ± 0.34 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |    tg64 @ d1024 |         24.44 ± 0.86 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |    tg64 @ d2048 |         22.65 ± 1.74 |

build: 8820b08 (1)
