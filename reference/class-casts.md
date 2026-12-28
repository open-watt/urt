# Class casts

Class identity conversions and upcasts use the static source and target types.
Downcasts require a `Source.dyn_cast!Target(source)` contract; there is no fallback
to compiler `TypeInfo`. The contract must return a value convertible to the
target type, preserve qualifiers, and be `nothrow @nogc`. An incompatible object
returns null. Null inputs bypass the contract at runtime, but still require a
valid contract at compile time.

A hierarchy can expose its existing checked cast function with an inherited
alias on its root class:

```d
alias dyn_cast = application.types.checked_cast;
```

The function takes the source reference explicitly, so application metadata and
ancestry checks stay in the application. The contract must not implement itself
with the same D downcast, which would recurse.

`Throwable` supplies no downcast contract. All Makefile targets default to
`NOEXCEPTIONS=1`; LDC also uses `--fno-exceptions`. Compiler-generated throw
entry points terminate, and Windows retains stack-trace capture and symbol
resolution. Setting `NOEXCEPTIONS=0` includes the unsupported legacy exception
runtime and fails at its `Throwable`-to-`Error` cast.

Class-to-interface dynamic casts remain unsupported by this class-cast contract.
