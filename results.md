# Results

TLC 2.19, 2026-12-18. `./run.sh NAME` writes out/NAME.txt.

| case | result | distinct states |
|---|---|---|
| `b_2234_orig` | Deadlock reached. | 25 |
| `b_2234_fix` | No error has been found. | 40 |
| `b_2234b_orig` | Deadlock reached. | 120 |
| `b_2234b_fix` | No error has been found. | 174 |
| `b_seek_orig` | Deadlock reached. | 189 |
| `b_seek_fix` | Invariant NoAbort is violated. | 223 |
| `b_seek_fixall` | No error has been found. | 306 |
| `b_mt_orig` | Invariant NoFalseError is violated. | 53 |
| `b_mt_fixall` | No error has been found. | 57 |
| `b_mteof_orig` | Deadlock reached. | 106 |
| `b_mteof_fix` | Deadlock reached. | 106 |
| `b_mteof_fixall` | No error has been found. | 113 |
| `b_oom_orig` | Invariant InOrder is violated. | 76 |
| `b_oom_fixall` | No error has been found. | 163 |
| `b_good_orig` | No error has been found. | 426 |
| `b_good_fixall` | No error has been found. | 426 |
| `b_good2_orig` | No error has been found. | 1,280 |
| `s_bad_orig1` | Invariant NoGoodChunkLost is violated. | 236 |
| `s_bad_orig2` | Invariant ErrnoSet is violated. | 1089 |
| `s_bad_fix` | No error has been found. | 706 |
| `s_io_orig` | Invariant NoGoodChunkLost is violated. | 88 |
| `s_io_fix` | No error has been found. | 101 |
| `s_good_orig` | No error has been found. | 182 |
| `s_spin_orig` | Invariant NoSpin is violated. | 38 |
| `s_good_fix` | No error has been found. | 177 |
| `s_errno_orig1` | Invariant ErrnoSet is violated. | 208 |
| `w_orig` | Invariant OutIsPrefix is violated. | 195 |
| `w_orig4` | Invariant OutIsPrefix is violated. | 276 |
| `w_lock` | No error has been found. | 281 |
| `w_drain` | No error has been found. | 107 |
| `w_skip` | No error has been found. | 139 |
