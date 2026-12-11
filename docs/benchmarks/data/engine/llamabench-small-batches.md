`llama-bench -p 16,32,48,64,96,100,128,150,192,256,300 -n 0 -t 3 -r 5 -fa 1`（b12176、CPU、n_ubatch 512、`flock` で直列）。トラック 1b。

| model                          |       size |     params | backend    | threads |  fa |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | ------: | --: | --------------: | -------------------: |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            pp16 |        220.44 ± 7.67 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            pp32 |        297.79 ± 7.55 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            pp48 |        257.12 ± 2.03 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            pp64 |       320.98 ± 17.71 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |            pp96 |        361.74 ± 8.50 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp100 |       272.48 ± 10.61 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp128 |       321.64 ± 34.19 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp150 |       361.15 ± 11.96 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp192 |        372.42 ± 9.93 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp256 |       374.03 ± 13.92 |
| plamo3 ?B Q4_K - Medium        | 544.09 MiB |   890.34 M | CPU        |       3 |   1 |           pp300 |       348.15 ± 24.20 |

1 回の ubatch の時間はおよそ「約 40 ms ＋ 1 トークンあたり約 2.5 ms」（pp16 73 ms、pp64 199 ms、pp256 684 ms）。
40 ms は生成 1 トークン分（tg64 約 28 tok/s）とほぼ同じで、ubatch ごとに重み（544 MiB）を読み直す分と考えられる。
