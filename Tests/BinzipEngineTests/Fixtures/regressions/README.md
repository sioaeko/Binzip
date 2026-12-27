# Deflate length-limit regression

`deflate-length-limit.bin` is synthetic input (16,526 bytes), not user data.
The 2026-10-22 Windows CLI creates an unencrypted, unsplit ZIP from it that
Bandizip 7.43 rejects with `0xa0000016: Data Error - This file is broken`.
Python zlib rejects it with `invalid code lengths set`.

Reproduce the input using Python 3:

```python
import random
from pathlib import Path
r = random.Random(8308)
n = r.randint(2, 256)
size = r.randint(300, 35000)
weights = [1 + r.randrange(2 ** r.randrange(1, 17)) for _ in range(n)]
Path('deflate-length-limit.bin').write_bytes(bytes(r.choices(range(n), weights=weights, k=size)))
```

The length limiter formerly shortened deep codes to the limit, then lengthened
individual codes until they no longer overlapped. This could leave an incomplete
tree, rejected by independent Deflate readers. Regression tests require exact
Kraft equality for multiple symbols and decoding with independent zlib readers.
