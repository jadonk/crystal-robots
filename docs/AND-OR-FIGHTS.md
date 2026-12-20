# Fights that changed when && and || began stopping early

In late December 2026, `&&` and `||` changed to stop early, as in Crystal: the right side runs only when the left doesn't decide the answer, and a skipped side costs no cycles. Fights that evaluate `&&` or `||` now take different cycles, and some end differently. This is the record of every example-robot fight that changed: each line-up below, run for seeds 1 to 20 with the default limit, by the command-line program built just before and just after the change.

A fight saved before the change (a battle or tournament link) may replay differently now. The battle and tournament pages say so.

## Summary

- counter vs rabbit vs rook vs sniper: 20 of 20 change, 10 with a different result
- counter vs rabbit: 0 of 20 change, 0 with a different result
- counter vs rook: 20 of 20 change, 3 with a different result
- counter vs sniper: 20 of 20 change, 2 with a different result
- rabbit vs rook: 20 of 20 change, 0 with a different result
- rabbit vs sniper: 20 of 20 change, 0 with a different result
- rook vs sniper: 20 of 20 change, 1 with a different result

## Every changed fight

| Line-up | Seed | Before | After |
| --- | --- | --- | --- |
| counter, rabbit, rook, sniper | 1 | 40620 cycles, survivor sniper: damage=43% | 34335 cycles, survivor sniper: damage=22% |
| counter, rabbit, rook, sniper | 2 | 34395 cycles, survivor sniper: damage=64% | 46650 cycles, survivor counter: damage=39% |
| counter, rabbit, rook, sniper | 3 | 33840 cycles, survivor sniper: damage=18% | 56730 cycles, survivor sniper: damage=89% |
| counter, rabbit, rook, sniper | 4 | 32430 cycles, survivor sniper: damage=28% | 49635 cycles, mutual destruction |
| counter, rabbit, rook, sniper | 5 | 56370 cycles, survivor counter: damage=31% | 28935 cycles, survivor sniper: damage=40% |
| counter, rabbit, rook, sniper | 6 | 84585 cycles, survivor sniper: damage=94% | 44370 cycles, survivor sniper: damage=15% |
| counter, rabbit, rook, sniper | 7 | 57135 cycles, survivor counter: damage=36% | 70755 cycles, survivor counter: damage=46% |
| counter, rabbit, rook, sniper | 8 | 81255 cycles, survivor counter: damage=73% | 72315 cycles, survivor counter: damage=99% |
| counter, rabbit, rook, sniper | 9 | 56670 cycles, survivor sniper: damage=60% | 64455 cycles, survivor counter: damage=50% |
| counter, rabbit, rook, sniper | 10 | 74070 cycles, survivor counter: damage=71% | 66735 cycles, survivor sniper: damage=64% |
| counter, rabbit, rook, sniper | 11 | 79890 cycles, survivor sniper: damage=85% | 51660 cycles, survivor counter: damage=55% |
| counter, rabbit, rook, sniper | 12 | 42030 cycles, survivor sniper: damage=72% | 27195 cycles, survivor sniper: damage=15% |
| counter, rabbit, rook, sniper | 13 | 98400 cycles, survivor sniper: damage=80% | 26640 cycles, survivor sniper: damage=32% |
| counter, rabbit, rook, sniper | 14 | 66870 cycles, survivor counter: damage=57% | 42810 cycles, survivor sniper: damage=64% |
| counter, rabbit, rook, sniper | 15 | 32790 cycles, survivor sniper: damage=44% | 34560 cycles, survivor sniper: damage=23% |
| counter, rabbit, rook, sniper | 16 | 61695 cycles, survivor counter: damage=85% | 29520 cycles, survivor sniper: damage=53% |
| counter, rabbit, rook, sniper | 17 | 81000 cycles, survivor counter: damage=46% | 50745 cycles, survivor sniper: damage=69% |
| counter, rabbit, rook, sniper | 18 | 48525 cycles, survivor sniper: damage=41% | 34650 cycles, survivor sniper: damage=43% |
| counter, rabbit, rook, sniper | 19 | 39420 cycles, survivor sniper: damage=27% | 30060 cycles, survivor sniper: damage=42% |
| counter, rabbit, rook, sniper | 20 | 44715 cycles, survivor counter: damage=40% | 27330 cycles, survivor sniper: damage=14% |
| counter, rook | 1 | 60315 cycles, survivor counter: damage=38% | 36480 cycles, survivor counter: damage=10% |
| counter, rook | 2 | 39135 cycles, survivor counter: damage=6% | 35175 cycles, survivor counter: damage=18% |
| counter, rook | 3 | 25875 cycles, survivor counter: damage=38% | 51300 cycles, survivor rook: damage=97% |
| counter, rook | 4 | 39585 cycles, survivor counter: damage=10% | 29265 cycles, survivor counter: damage=35% |
| counter, rook | 5 | 28905 cycles, survivor counter: damage=23% | 46860 cycles, survivor counter: damage=56% |
| counter, rook | 6 | 37785 cycles, survivor counter: damage=50% | 28800 cycles, survivor counter: damage=98% |
| counter, rook | 7 | 34485 cycles, survivor counter: damage=77% | 31500 cycles, survivor counter: damage=89% |
| counter, rook | 8 | 36000 cycles, survivor counter: damage=28% | 38070 cycles, survivor counter: damage=33% |
| counter, rook | 9 | 31425 cycles, survivor counter: damage=43% | 26460 cycles, survivor counter: damage=51% |
| counter, rook | 10 | 15525 cycles, survivor counter: damage=10% | 20580 cycles, survivor counter: damage=10% |
| counter, rook | 11 | 32550 cycles, survivor counter: damage=31% | 23115 cycles, survivor counter: damage=31% |
| counter, rook | 12 | 39240 cycles, survivor counter: damage=28% | 49395 cycles, survivor counter: damage=13% |
| counter, rook | 13 | 23700 cycles, survivor counter: damage=43% | 19425 cycles, survivor counter: damage=28% |
| counter, rook | 14 | 19965 cycles, survivor counter: damage=10% | 21360 cycles, survivor counter: damage=20% |
| counter, rook | 15 | 32565 cycles, survivor counter: damage=28% | 11970 cycles, survivor rook: damage=10% |
| counter, rook | 16 | 35070 cycles, survivor counter: damage=13% | 15675 cycles, survivor rook: damage=29% |
| counter, rook | 17 | 40500 cycles, survivor counter: damage=20% | 34050 cycles, survivor counter: damage=31% |
| counter, rook | 18 | 22725 cycles, survivor counter: damage=15% | 40560 cycles, survivor counter: damage=97% |
| counter, rook | 19 | 32295 cycles, survivor counter: damage=20% | 16125 cycles, survivor counter: damage=0% |
| counter, rook | 20 | 35490 cycles, survivor counter: damage=0% | 47100 cycles, survivor counter: damage=35% |
| counter, sniper | 1 | 82425 cycles, survivor sniper: damage=84% | 51915 cycles, survivor sniper: damage=25% |
| counter, sniper | 2 | 85125 cycles, survivor counter: damage=35% | 92595 cycles, survivor counter: damage=93% |
| counter, sniper | 3 | 26235 cycles, survivor sniper: damage=17% | 17325 cycles, survivor sniper: damage=0% |
| counter, sniper | 4 | 89295 cycles, survivor counter: damage=81% | 87795 cycles, survivor counter: damage=58% |
| counter, sniper | 5 | 99345 cycles, survivor counter: damage=40% | 78375 cycles, survivor counter: damage=28% |
| counter, sniper | 6 | 60300 cycles, survivor sniper: damage=54% | 54420 cycles, survivor sniper: damage=40% |
| counter, sniper | 7 | 54150 cycles, survivor counter: damage=63% | 51825 cycles, survivor counter: damage=50% |
| counter, sniper | 8 | 65205 cycles, survivor sniper: damage=63% | 75735 cycles, survivor sniper: damage=78% |
| counter, sniper | 9 | 49710 cycles, survivor sniper: damage=50% | 90810 cycles, survivor sniper: damage=79% |
| counter, sniper | 10 | 72135 cycles, survivor counter: damage=75% | 49380 cycles, survivor counter: damage=10% |
| counter, sniper | 11 | 59475 cycles, survivor sniper: damage=57% | 70845 cycles, survivor sniper: damage=76% |
| counter, sniper | 12 | 100200 cycles, survivor counter: damage=91% | 92595 cycles, survivor counter: damage=61% |
| counter, sniper | 13 | 58230 cycles, survivor counter: damage=38% | 43890 cycles, survivor sniper: damage=58% |
| counter, sniper | 14 | 66540 cycles, survivor counter: damage=15% | 90135 cycles, survivor sniper: damage=97% |
| counter, sniper | 15 | 78030 cycles, survivor sniper: damage=66% | 71205 cycles, survivor sniper: damage=79% |
| counter, sniper | 16 | 82575 cycles, survivor counter: damage=63% | 84180 cycles, survivor counter: damage=94% |
| counter, sniper | 17 | 24330 cycles, survivor counter: damage=0% | 68895 cycles, survivor counter: damage=58% |
| counter, sniper | 18 | 60030 cycles, survivor counter: damage=53% | 69300 cycles, survivor counter: damage=38% |
| counter, sniper | 19 | 95355 cycles, survivor counter: damage=63% | 58350 cycles, survivor counter: damage=48% |
| counter, sniper | 20 | 66780 cycles, survivor counter: damage=55% | 44715 cycles, survivor counter: damage=56% |
| rabbit, rook | 1 | 49830 cycles, survivor rook: damage=12% | 28155 cycles, survivor rook: damage=4% |
| rabbit, rook | 2 | 49665 cycles, survivor rook: damage=12% | 40020 cycles, survivor rook: damage=6% |
| rabbit, rook | 3 | 31380 cycles, survivor rook: damage=8% | 38640 cycles, survivor rook: damage=12% |
| rabbit, rook | 4 | 63705 cycles, survivor rook: damage=17% | 59955 cycles, survivor rook: damage=16% |
| rabbit, rook | 5 | 46830 cycles, survivor rook: damage=12% | 46635 cycles, survivor rook: damage=8% |
| rabbit, rook | 6 | 36105 cycles, survivor rook: damage=8% | 55140 cycles, survivor rook: damage=14% |
| rabbit, rook | 7 | 39270 cycles, survivor rook: damage=16% | 35490 cycles, survivor rook: damage=8% |
| rabbit, rook | 8 | 41100 cycles, survivor rook: damage=6% | 64905 cycles, survivor rook: damage=16% |
| rabbit, rook | 9 | 52860 cycles, survivor rook: damage=10% | 29085 cycles, survivor rook: damage=4% |
| rabbit, rook | 10 | 48480 cycles, survivor rook: damage=12% | 33120 cycles, survivor rook: damage=4% |
| rabbit, rook | 11 | 72735 cycles, survivor rook: damage=23% | 58695 cycles, survivor rook: damage=8% |
| rabbit, rook | 12 | 31170 cycles, survivor rook: damage=31% | 39360 cycles, survivor rook: damage=11% |
| rabbit, rook | 13 | 34755 cycles, survivor rook: damage=8% | 36660 cycles, survivor rook: damage=8% |
| rabbit, rook | 14 | 47700 cycles, survivor rook: damage=10% | 47070 cycles, survivor rook: damage=10% |
| rabbit, rook | 15 | 33045 cycles, survivor rook: damage=6% | 19920 cycles, survivor rook: damage=2% |
| rabbit, rook | 16 | 62205 cycles, survivor rook: damage=14% | 42480 cycles, survivor rook: damage=10% |
| rabbit, rook | 17 | 24345 cycles, survivor rook: damage=4% | 18735 cycles, survivor rook: damage=4% |
| rabbit, rook | 18 | 37995 cycles, survivor rook: damage=8% | 57240 cycles, survivor rook: damage=14% |
| rabbit, rook | 19 | 46005 cycles, survivor rook: damage=14% | 54300 cycles, survivor rook: damage=14% |
| rabbit, rook | 20 | 17445 cycles, survivor rook: damage=4% | 16140 cycles, survivor rook: damage=0% |
| rabbit, sniper | 1 | 66885 cycles, survivor sniper: damage=12% | 58470 cycles, survivor sniper: damage=14% |
| rabbit, sniper | 2 | 26370 cycles, survivor sniper: damage=4% | 25860 cycles, survivor sniper: damage=4% |
| rabbit, sniper | 3 | 27855 cycles, survivor sniper: damage=6% | 28320 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 4 | 19410 cycles, survivor sniper: damage=4% | 19380 cycles, survivor sniper: damage=4% |
| rabbit, sniper | 5 | 31215 cycles, survivor sniper: damage=6% | 30945 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 6 | 11550 cycles, survivor sniper: damage=0% | 11295 cycles, survivor sniper: damage=0% |
| rabbit, sniper | 7 | 22365 cycles, survivor sniper: damage=4% | 22005 cycles, survivor sniper: damage=4% |
| rabbit, sniper | 8 | 24150 cycles, survivor sniper: damage=6% | 25650 cycles, survivor sniper: damage=4% |
| rabbit, sniper | 9 | 26670 cycles, survivor sniper: damage=4% | 43200 cycles, survivor sniper: damage=10% |
| rabbit, sniper | 10 | 21885 cycles, survivor sniper: damage=2% | 21120 cycles, survivor sniper: damage=2% |
| rabbit, sniper | 11 | 51780 cycles, survivor sniper: damage=8% | 32385 cycles, survivor sniper: damage=10% |
| rabbit, sniper | 12 | 17685 cycles, survivor sniper: damage=0% | 17700 cycles, survivor sniper: damage=0% |
| rabbit, sniper | 13 | 37020 cycles, survivor sniper: damage=6% | 37740 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 14 | 20595 cycles, survivor sniper: damage=4% | 44370 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 15 | 38790 cycles, survivor sniper: damage=6% | 39015 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 16 | 38820 cycles, survivor sniper: damage=6% | 37200 cycles, survivor sniper: damage=2% |
| rabbit, sniper | 17 | 13425 cycles, survivor sniper: damage=0% | 13020 cycles, survivor sniper: damage=0% |
| rabbit, sniper | 18 | 21960 cycles, survivor sniper: damage=2% | 22035 cycles, survivor sniper: damage=2% |
| rabbit, sniper | 19 | 25185 cycles, survivor sniper: damage=6% | 25515 cycles, survivor sniper: damage=6% |
| rabbit, sniper | 20 | 34365 cycles, survivor sniper: damage=8% | 33945 cycles, survivor sniper: damage=6% |
| rook, sniper | 1 | 38385 cycles, survivor sniper: damage=46% | 28920 cycles, survivor sniper: damage=33% |
| rook, sniper | 2 | 41010 cycles, survivor rook: damage=56% | 73695 cycles, survivor sniper: damage=54% |
| rook, sniper | 3 | 38895 cycles, survivor sniper: damage=40% | 58515 cycles, survivor sniper: damage=42% |
| rook, sniper | 4 | 29790 cycles, survivor sniper: damage=32% | 31935 cycles, survivor sniper: damage=22% |
| rook, sniper | 5 | 28005 cycles, survivor sniper: damage=33% | 44355 cycles, survivor sniper: damage=21% |
| rook, sniper | 6 | 55830 cycles, survivor sniper: damage=51% | 56775 cycles, survivor sniper: damage=36% |
| rook, sniper | 7 | 46815 cycles, survivor sniper: damage=24% | 52935 cycles, survivor sniper: damage=56% |
| rook, sniper | 8 | 32100 cycles, survivor sniper: damage=25% | 26355 cycles, survivor sniper: damage=14% |
| rook, sniper | 9 | 30270 cycles, survivor sniper: damage=30% | 41280 cycles, survivor sniper: damage=37% |
| rook, sniper | 10 | 34425 cycles, survivor sniper: damage=49% | 37620 cycles, survivor sniper: damage=35% |
| rook, sniper | 11 | 46950 cycles, survivor sniper: damage=44% | 56400 cycles, survivor sniper: damage=35% |
| rook, sniper | 12 | 23310 cycles, survivor sniper: damage=26% | 41760 cycles, survivor sniper: damage=38% |
| rook, sniper | 13 | 39555 cycles, survivor sniper: damage=50% | 49035 cycles, survivor sniper: damage=82% |
| rook, sniper | 14 | 28965 cycles, survivor sniper: damage=37% | 42495 cycles, survivor sniper: damage=53% |
| rook, sniper | 15 | 28260 cycles, survivor sniper: damage=34% | 29070 cycles, survivor sniper: damage=30% |
| rook, sniper | 16 | 33600 cycles, survivor sniper: damage=33% | 31305 cycles, survivor sniper: damage=54% |
| rook, sniper | 17 | 98460 cycles, survivor sniper: damage=67% | 33495 cycles, survivor sniper: damage=16% |
| rook, sniper | 18 | 53595 cycles, survivor sniper: damage=22% | 54300 cycles, survivor sniper: damage=55% |
| rook, sniper | 19 | 20160 cycles, survivor sniper: damage=10% | 57555 cycles, survivor sniper: damage=53% |
| rook, sniper | 20 | 40785 cycles, survivor sniper: damage=59% | 39645 cycles, survivor sniper: damage=57% |
