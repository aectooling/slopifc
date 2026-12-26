# Comparing units with offsets

The comparator resolves both project units and explicit property units from
the SI base outwards. Each prefix maps a local value `x` to `S * x + B` in
SI. Kelvin starts at `S = 1`, `B = 0`. Celsius starts at `S = 1`, `B = 273.15`.

IFC defines a conversion with factor `f` and offset `o` by
`local = component / f + o`. Substituting the component value gives the
following update for each declaration.

```text
S' = S * f
B' = B - S' * o
```

An omitted or zero offset leaves the SI origin unchanged. Each nonzero
offset uses the scale at its own declaration. Later factors have no effect
on that contribution, even when they complete an identity product.

## Decimal factors and temperature

The comparator uses the decimal digits in the STEP file for affine
arithmetic. Multiplying `0.3333333333333333` by three gives
`0.9999999999999999`. Multiplying that result by
`10^16` makes the difference from unity worth one SI unit. Cancelling
translations does not change the meaning of those digits.

There is one convention for `THERMODYNAMICTEMPERATUREUNIT`. The usual
Fahrenheit and Rankine scale is written as `0.5555555555555556` kelvin
per degree. The comparator treats this spelling as exactly `5/9`. It
likewise recognizes exact multiples of that decimal by `2^a * 10^b` for
integer exponents, including `0.2777777777777778` and `1.1111111111111112`.
This makes half, double and SI-prefixed degrees consistent in either
factor order. The rule applies to each individual factor, independent of
the unit name, offset and surrounding factors. Nearby decimal spellings,
other rounded fractions and factors in other dimensions remain literal.

With this convention the Fahrenheit definitions based on Kelvin and
Celsius agree exactly because `459.67 / 1.8 = 273.15 - 32 / 1.8`.

## Comparison limits

Scales use the existing relative tolerance of `1e-12`. SI origins compare
as exact ratios. The comparator bounds the conversion depth at eight and
uses signed 128-bit decimal coefficients for affine calculations. It marks
a unit unresolved if an exact intermediate exceeds that bound, a scale or
offset is unrepresentable, or adding a nonzero shift loses either
contribution in binary64. A later cancellation cannot repair that prefix.

For example, multiplying a 38-digit offset by a literal 16-digit factor
such as `0.3333333333333333` or `0.1111111111111111` can require 53 or
54 significant digits. Such a conversion is unresolved. Inferring a
reciprocal to fit the coefficient would discard the declared remainder.
