# Durations

`Duration` prints signed, nonzero unit terms from weeks down to seconds. Seconds
carry a decimal fraction (`1min10.01s`); a duration below one second uses the largest
of `ms`, `us` or `ns` with a magnitude of at least one (`350ms`, `10.25us`). Zero is
`0s`. The empty format spec retains full nanosecond precision and spells minutes
`min`, so its output round-trips through `Duration.fromString`.

The compact spec is `tN[.P]`, with single digits `N=1..9` and `P=0..9`:

- `t2` keeps at most two nonzero unit terms: `1h2min3s` becomes `1h2m`, and `1h3s`
  remains `1h3s`. Omitted terms are truncated towards zero.
- `t2.1` additionally limits the fractional tail to one decimal place. Fractions
  round to nearest, with ties away from zero; trailing zeros are omitted and
  carries normalize the units before applying the term limit. For example,
  `59.999s` becomes `1m`.
- A decimal fraction belongs to its unit term: `10.01s` is one term. `P` counts
  fractional places in the displayed unit, not significant digits.

Every explicit compact spec abbreviates minutes to `m`. Compact output is for
display and cannot be relied on to round-trip; the parser accepts only `min`,
including in compounds (`3h10min5s`). Bare `m` denotes metres in untyped quantities.

Use `tformat("{0,t2.1}", duration)` or `Format(duration, "t2.1")`. Parsing accepts
one leading sign and ordered unit terms; the final term may have a decimal
fraction of up to nine digits. Arithmetic stays integer, with overflow rejected
before changing the value. Nanoseconds finer than the platform tick are subject
to its existing tick conversion. `parse_uint` supplies the numeric parts and
reports overflow with zero bytes consumed.

Fractional arithmetic and unit decomposition use 32-bit values after splitting
the whole seconds. Parsing and formatting share the existing decimal-power table.
