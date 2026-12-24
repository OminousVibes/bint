# bint

[![CI](https://github.com/OminousVibes/bint/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/OminousVibes/bint/actions/workflows/ci.yml)

Arbitrary-precision signed integer library for Luau.

`bint` stores integers as little-endian base-`2^24` limbs, so values can grow without fixed-width overflow. It supports idiomatic operators (`+`, `-`, `*`, `//`, `%`, `^`, comparisons), plus a lower-level `core` API with mutating and non-mutating functions.

`v0.4.0` adds a `tuning` API for runtime dispatch control, restructures internals into a clearly-scoped `internals` export, splits the schoolbook multiplication path for better small-operand performance, retunes dispatch thresholds, and fixes Luau strict-mode operator overloads in TypeScript declarations.

Latest release: `0.4.0`.

## Features

- Arbitrary-precision signed integers.
- Constructors from Lua numbers, strings (base 2-36), and raw limb arrays.
- Conversion to/from strings and byte strings (little/big endian).
- Floor and truncated division APIs.
- Integer exponentiation and integer square root.
- Multiple multiplication/division algorithms chosen by operand size.
- Luau + TypeScript declaration file support (`src/index.d.ts`).

## Usage

```luau
local mod = require(path.to.bint)
local bint = mod.bint
local core = mod.core

local a = bint("123456789012345678901234567890")
local b = bint.from_int(42)

local sum = a + b
local prod = a * b
local q, r = core.divmod(a, b) -- floor division

print(sum:to_string()) -- method form
print(bint.to_string(prod)) -- function form
print(q, r)
```

`bint(v)` is an alias for `bint.new(v)`.

For `roblox-ts` / TypeScript users, the standard non-mutating arithmetic/comparison operations are also available as instance methods (for example `a:add(b)`, `a:mul(b)`, `a:divmod(b)`), which avoids relying on Luau operator metamethod syntax in typed code. Mutating operations remain on `core`.

## API summary

### Constructors

- `bint.from_int(n: number): Bint` (converts the current Luau `number` value)
- `bint.from_string(s: string, base?: number): Bint`
- `bint.from_limbs(limbs: {number}, signum?: -1 | 0 | 1): Bint`
- `bint.zero(): Bint`
- `bint.one(): Bint`
- `bint.new(v: Bint | number | string): Bint`
- `bint(v)` (callable module alias)

### Conversion helpers

- `bint.to_string(a: Bint, base?: number): string`
- `bint.to_number(a: Bint): number`
- `bint.to_sci(a: Bint): (number, number)` — lossy scientific notation `(coefficient, exponent)`
- `bint.to_le(a: Bint, trim?: boolean): string`
- `bint.to_be(a: Bint, trim?: boolean): string`
- `bint.from_le(s: string): Bint`
- `bint.from_be(s: string): Bint`

### `core` operations

`core` provides low-level signed arithmetic on canonical `Bint` values. No input coercion or validation is performed — arguments must already be `Bint` instances. Reach for `core` when you need mutating operations (`_mut` variants) or want to avoid repeated allocation; use the `bint` class for everyday ergonomic use.

- Comparison: `cmp`, `eq`, `lt`, `le`
- Sign: `abs`, `abs_mut`, `neg`, `neg_mut`
- Arithmetic: `add`, `add_mut`, `sub`, `sub_mut`, `mul`, `mul_mut`
- Division (floor): `divmod`, `idiv`, `mod`
- Division (truncated): `tdivmod`, `tdiv`, `tmod`
- Other: `pow`, `sqrt`, `lshift`, `rshift`, `lshift_words`, `rshift_words`

### `tuning`

Runtime control over algorithm dispatch crossover points. All changes take effect immediately and apply to every subsequent operation.

- `tuning.get_thresholds(): BintThresholds` — returns the current configuration.
- `tuning.set_thresholds(config: BintThresholds)` — atomically updates all thresholds; rejects missing keys, NaN, and out-of-range values.
- `tuning.reset_thresholds()` — restores built-in defaults.

`BintThresholds` fields (all in limb counts unless noted):

| Field | Default | Description |
|---|---|---|
| `mul_split_thr` | 33 | min limbs to switch from unsplit to split schoolbook (must be ≤ 33) |
| `karatsuba_thr` | 36 | min limbs to enter Karatsuba |
| `toom3_thr` | 128 | min limbs to enter Toom-3 |
| `sqrt_kar_thr` | 4 | min limbs to enter Karatsuba sqrt |
| `burnikel_dispatch_thr` | 72 | divisor must have more limbs than this to enter Burnikel-Ziegler |
| `burnikel_leaf_thr` | 80 | recursion leaf size for Burnikel-Ziegler |
| `burnikel_off` | 24 | numerator must exceed the divisor by more limbs than this to enter Burnikel-Ziegler |

`Infinity` is accepted for `karatsuba_thr`, `toom3_thr`, `sqrt_kar_thr`, `burnikel_dispatch_thr`, and `burnikel_off` to disable that tier.

### `internals` (unstable)

Low-level access for benchmarking and testing. Marked `@internal` — the shape may change between releases without a semver bump.

## Operator behavior

Supported metamethods:

- `+`, `-`, `*`, `//`, `%`, `^`, unary `-`
- `==`, `<`, `<=`
- `tostring(x)` and `x:to_string()`
- `#x` returns decimal digit count of magnitude

`/` is intentionally unsupported and throws an error. Use `//` for integer division.

## Semantics and caveats

- `bint.from_int(n)` converts the already-represented Luau `number` exactly; Luau numbers are IEEE-754 doubles, so integer literals above `2^53` may already be rounded. Use `bint.from_string(...)` for exact large integer literals.
- `bint.from_string` / `bint.to_string` support bases `2..36`.
- `core.divmod` and `//` use floor division semantics.
- `core.tdivmod` uses truncated (toward zero) semantics.
- `core.rshift(a, n)` uses arithmetic (sign-preserving) semantics, equivalent to `floor(a / 2^n)`.
- `core.lshift_words` / `core.rshift_words` are limb-count shifts (base-`2^24` words), not bit shifts.
- `core.sqrt(a)` returns `0` for `a <= 0`.
- `bint.to_le`/`bint.to_be` serialize magnitude only (sign is not encoded).
- `bint.to_number` is exact only up to magnitude `2^53`.
- `bint.to_sci` is lossy by design; useful for display/formatting, not exact arithmetic.

## Running tests

Tool versions are pinned in `mise.toml`. Install them with [mise](https://mise.jdx.dev) by running `mise install`.

```bash
lune run libs/specs                       # full suite (all tags)
lune run libs/specs --tag fast            # quick local validation
lune run libs/specs --tag full            # CI-style: fast + full tests
lune run libs/specs --tag stress          # everything including slow/deep checks
lune run libs/specs --list-tags           # show available tags and counts
```

## Benchmarks

`bench/cmp.luau` compares bint with [helloGMP](https://github.com/zenithhhhchannhhhh/helloGMP), [AptInt](https://github.com/fosterchild1/AptInt) and [BigNum](https://github.com/RoStrap/Math/blob/master/BigNum.lua). Those libraries are not part of this repository, so download them first.

```bash
lune run bench/setup       # download the other libraries at pinned commits
lune run bench/cmp.luau    # run the comparison
```

### Results

| Operation | Input | bint | helloGMP | AptInt | BigNum |
|---|---|---:|---:|---:|---:|
| Add | two 1,024-digit numbers | **1.25 µs** | 1.96 µs | 1.34 µs | 7.79 µs |
| Subtract | two 1,024-digit numbers | **1.19 µs** | 4.18 µs | 1.39 µs | 9.74 µs |
| Multiply | two 1,024-digit numbers | **67.4 µs** | 127 µs | 74.1 µs | 740 µs |
| Divide | 1,024 digits ÷ 256 digits | 55.8 µs | **47.7 µs** | 59.8 µs | 52.3 ms |
| Power | 1,024 digits, to the 10th power | **2.01 ms** | 7.38 ms | 4.14 ms | 34.7 ms |
| Integer square root | 1,024 digits | **219 µs** | 6.71 ms | **217 µs** | – |
| Parse decimal | 1,024 digits | 72.7 µs | **12.6 µs** | 71.8 µs | – |
| Format decimal | 1,024 digits | 71.9 µs | **15.5 µs** | 73.6 µs | 111 ms |
| Write bytes | 1,024 digits (about 425 bytes) | **1.31 µs** | 1.67 ms | – | – |
| Read bytes | about 425 bytes (1,024 digits) | **331 ns** | 45.8 µs | – | – |
| Scientific notation | 1,024 digits | **87.2 ns** | 15.7 µs | – | 112 ms |

Lower is better. **Bold** marks the fastest library, or several when they are too close to separate: within 5%, or the winner changed between runs. A dash means the benchmark does not cover that case.

Average of two runs at commit `beb84b4` on an Apple M4 with Lune 0.11.2 and native code generation. Expect different numbers on other devices, in Roblox, and in interpreted code.

- helloGMP stores numbers in base 10^7, so decimal text needs almost no conversion. Its byte results use its general base converter.
- AptInt failed 6 of the 20 correctness checks in `bench/cmp.luau`: all four integer square roots, one large multiplication and one power. Its times for those operations may include wrong results.
- BigNum has a fixed width, so the benchmark widens it to fit. It is left out of sizes where a single call takes too long.

<details>
<summary>Results for every size, from 1 to 32,768 digits</summary>

A 1,024-digit number is about 3,400 bits, or 142 limbs in bint.

#### Add

| Digits in each number | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | **157 ns** | 223 ns | **157 ns** | 1.24 µs |
| 16 | **189 ns** | 329 ns | **189 ns** | 1.24 µs |
| 64 | **268 ns** | 490 ns | **264 ns** | 1.19 µs |
| 256 | **412 ns** | 879 ns | 450 ns | 2.07 µs |
| 1,024 | **1.25 µs** | 1.96 µs | 1.34 µs | 7.79 µs |
| 4,096 | **3.73 µs** | 5.93 µs | 4.65 µs | 33.6 µs |
| 16,384 | **26.1 µs** | **24.2 µs** | 30.4 µs | 137 µs |
| 32,768 | 55.2 µs | **47.1 µs** | 61.4 µs | 284 µs |

#### Subtract

| Digits in each number | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | **181 ns** | 464 ns | 216 ns | 1.91 µs |
| 16 | **206 ns** | 692 ns | 257 ns | 1.92 µs |
| 64 | **288 ns** | 1.04 µs | 330 ns | 1.83 µs |
| 256 | **476 ns** | 1.75 µs | **460 ns** | 2.77 µs |
| 1,024 | **1.19 µs** | 4.18 µs | 1.39 µs | 9.74 µs |
| 4,096 | **4.67 µs** | 14.3 µs | 5.33 µs | 39.6 µs |
| 16,384 | **28.7 µs** | 51.7 µs | **29.6 µs** | 158 µs |
| 32,768 | **54.4 µs** | 101 µs | 60.3 µs | 318 µs |

#### Multiply

| Digits in each number | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | **159 ns** | 262 ns | **156 ns** | 1.46 µs |
| 16 | **262 ns** | 509 ns | **264 ns** | 2.23 µs |
| 64 | **502 ns** | 989 ns | 532 ns | 5.49 µs |
| 256 | 5.40 µs | 5.08 µs | **4.02 µs** | 50.5 µs |
| 1,024 | **67.4 µs** | 127 µs | 74.1 µs | 740 µs |
| 4,096 | **581 µs** | 1.26 ms | 651 µs | 11.5 ms |
| 16,384 | 5.69 ms | 11.7 ms | **5.04 ms** | 179 ms |
| 32,768 | **14.8 ms** | 35.4 ms | 16.5 ms | – |

#### Divide

| Digits (dividend ÷ divisor) | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 4 ÷ 1 | **226 ns** | 385 ns | 277 ns | 5.14 µs |
| 64 ÷ 16 | **799 ns** | 1.70 µs | 918 ns | 258 µs |
| 256 ÷ 64 | **2.95 µs** | 5.67 µs | 3.45 µs | 681 µs |
| 1,024 ÷ 256 | 55.8 µs | **47.7 µs** | 59.8 µs | 52.3 ms |
| 4,096 ÷ 1,024 | **643 µs** | **657 µs** | 935 µs | – |
| 16,384 ÷ 4,096 | **5.00 ms** | 9.84 ms | 6.55 ms | – |
| 32,768 ÷ 8,192 | **13.8 ms** | 38.6 ms | 17.3 ms | – |

#### Power (`a^10`)

| Digits in `a` | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | **580 ns** | 1.99 µs | 771 ns | 25.7 µs |
| 16 | **1.65 µs** | 6.56 µs | 3.42 µs | 36.2 µs |
| 64 | **11.5 µs** | 53.2 µs | 26.5 µs | 209 µs |
| 256 | **210 µs** | 695 µs | 436 µs | 2.41 ms |
| 1,024 | **2.01 ms** | 7.38 ms | 4.14 ms | 34.7 ms |
| 4,096 | **18.1 ms** | 78.5 ms | 35.6 ms | – |

#### Integer square root

| Digits | bint | helloGMP | AptInt |
|---:|---:|---:|---:|
| 1 | **1.61 µs** | 5.04 µs | 13.0 µs |
| 16 | **18.5 µs** | 219 µs | 25.4 µs |
| 64 | **18.2 µs** | 1.50 ms | 67.7 µs |
| 256 | **37.9 µs** | 455 µs | 127 µs |
| 1,024 | **219 µs** | 6.71 ms | **217 µs** |
| 4,096 | **1.32 ms** | 114 ms | 1.73 ms |
| 16,384 | **11.0 ms** | 1.32 s | 12.4 ms |
| 32,768 | **33.9 ms** | 7.64 s | **33.0 ms** |

#### Parse decimal text

| Digits | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | 357 ns | **335 ns** | 353 ns | 3.00 µs |
| 16 | 672 ns | **558 ns** | **570 ns** | 529 µs |
| 64 | 1.82 µs | **1.25 µs** | 1.53 µs | 60.4 ms |
| 256 | 8.20 µs | **3.41 µs** | 7.26 µs | – |
| 1,024 | 72.7 µs | **12.6 µs** | 71.8 µs | – |
| 4,096 | 966 µs | **48.4 µs** | 983 µs | – |
| 16,384 | 14.6 ms | **193 µs** | 14.8 ms | – |
| 32,768 | 57.7 ms | **380 µs** | 58.7 ms | – |

#### Format as decimal text

| Digits | bint | helloGMP | AptInt | BigNum |
|---:|---:|---:|---:|---:|
| 1 | 369 ns | **133 ns** | 333 ns | 1.04 µs |
| 16 | 507 ns | **426 ns** | 479 ns | 81.9 µs |
| 64 | **1.32 µs** | **1.29 µs** | **1.35 µs** | 399 µs |
| 256 | 7.20 µs | **4.03 µs** | 7.22 µs | 3.21 ms |
| 1,024 | 71.9 µs | **15.5 µs** | 73.6 µs | 111 ms |
| 4,096 | 976 µs | **62.1 µs** | 993 µs | – |
| 16,384 | 14.9 ms | **244 µs** | 15.3 ms | – |
| 32,768 | 58.8 ms | **490 µs** | 60.6 ms | – |

#### Write big-endian bytes

| Digits | bint | helloGMP |
|---:|---:|---:|
| 4 | **144 ns** | 17.6 µs |
| 64 | **220 ns** | 40.9 µs |
| 256 | **414 ns** | 174 µs |
| 1,024 | **1.31 µs** | 1.67 ms |
| 4,096 | **4.65 µs** | 23.1 ms |
| 16,384 | **16.9 µs** | 358 ms |
| 32,768 | **32.8 µs** | 1.44 s |

#### Read big-endian bytes

| Digits (approximate) | bint | helloGMP |
|---:|---:|---:|
| 4 | **200 ns** | 23.6 µs |
| 64 | **197 ns** | 23.6 µs |
| 256 | **234 ns** | 28.2 µs |
| 1,024 | **331 ns** | 45.8 µs |
| 4,096 | **732 ns** | 150 µs |
| 16,384 | **2.25 µs** | 2.25 ms |
| 32,768 | **4.64 µs** | 18.4 ms |

#### Convert to scientific notation

| Digits | bint | helloGMP | BigNum |
|---:|---:|---:|---:|
| 1 | **24.0 ns** | 359 ns | 976 ns |
| 16 | **30.6 ns** | 807 ns | 88.4 µs |
| 64 | **33.8 ns** | 1.64 µs | 404 µs |
| 256 | **94.7 ns** | 4.39 µs | 3.27 ms |
| 1,024 | **87.2 ns** | 15.7 µs | 112 ms |
| 4,096 | **71.6 ns** | 62.1 µs | – |
| 16,384 | **104 ns** | 241 µs | – |
| 32,768 | **222 ns** | 473 µs | – |

</details>

## Changelog format

This repository uses the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) structure.
