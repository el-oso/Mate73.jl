# Mate73.jl

[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://el-oso.github.io/Mate73.jl/dev/)
[![CI](https://github.com/el-oso/Mate73.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/el-oso/Mate73.jl/actions/workflows/CI.yml)
[![Coverage](https://coveralls.io/repos/github/el-oso/Mate73.jl/badge.svg?branch=master)](https://coveralls.io/github/el-oso/Mate73.jl?branch=master)

**This package reads and writes MATLAB `.mat` files of version 7.3. It uses only Julia code.
It does not use the HDF5 C library.**

MATLAB writes version 7.3 files when you use `save -v7.3`.

**Needs Julia 1.12 or newer.** That is the first release with the `juliac` tool, which is what
the small-program support is for.

## Example

```julia
using Mate73

d = matread("results.mat")             # every variable, in a Dict
d["A"]

matwrite("out.mat", "A" => d["A"], "label" => "hello")
```

One variable at a time:

```julia
f = matopen("results.mat")
keys(f)                                # the names of the variables
matsize(f, "A")                        # [128, 128]
A = matread(f, "A")                    # a Matrix{Float64}
```

## Two ways to read

**Use the short way. Give the type only if you build a small compiled program.**

| | short way | with the type |
|---|---|---|
| whole file | `matread(path)` | — |
| one variable | `matread(f, "A")` | `matread(f, "A", Matrix{Float64})` |
| one variable, no handle | — | `matread(path, "A", Matrix{Float64})` |
| works in a small program | no | yes |

Give a path instead of an open file when you want one variable and nothing else. Open the
file first when you want several, so it is read once rather than once for each variable.

The short way works out the type from the file, as MAT.jl does. It is the one to use in
ordinary Julia code.

The long way is for a tool named `juliac`. That tool builds a small program from Julia code.
Its option `--trim=safe` rejects any function that can return more than one type. So the
caller states the type instead.

A program that never calls the short way does not carry it. The build removes it.

## Reading several variables at once

**`@matload` gives you the short way and the fixed return type at the same time.**

You list the variables once. The macro writes one normal typed read for each line, with the
type written out. So it works inside a small compiled program.

```julia
v = @matload "results.mat" begin
    A::Matrix{Float64}          # an array
    n::Int64                    # a single number
    label::String               # one row of text
    gain = "cfg/gain"::Float64  # a field of a struct, under the name you choose
end

v.A
v.n
v.gain
```

You get a named tuple. Its type is known before the program runs.

The first item is a path or an open file. A path is opened once for the whole block. Give an
open file when you already have one:

```julia
f = matopen("results.mat")
v = @matload f A::Matrix{Float64}
```

A plain number type means a MATLAB scalar, which is a 1x1 array in the file. You get the
value. If the variable holds more than one value, this stops with an error.

The two line forms:

| you write | it reads |
|---|---|
| `name::Type` | the variable called `name` |
| `name = "a/path"::Type` | that path, under the name `name` |

The first item is a path, an open file, or a file and a mark. With `f, ref` every path in the
block starts at `ref`.

## Reading into your own types

**Give a struct type of your own, and a MATLAB struct comes back as that type, nested data and
all.** Nothing passes through `Dict{String,Any}`.

Think of a form with labelled boxes. You hand over the empty form; each box is filled from the
field of the same name, and a box may hold another whole form.

```julia
struct Limits
    lo::Float64
    hi::Float64
end

struct Settings
    gain::Float64          # a 1x1 in the file; the plain number comes back
    mode::String
    weights::Matrix{Float64}
    limits::Limits         # a struct inside the struct
end

s = matread(f, "cfg", Settings)
s.limits.hi
```

| you give | it reads |
|---|---|
| a struct type of your own | a struct or an object, one field per name |
| `Tuple{T1, T2, ...}` | a cell array, one type per item |
| `Array{T,N}` of your own struct | a cell array of structs, or a struct array |

Each field is read as the type it is declared with, so a field may be any type the typed reads
take, including another struct of your own, a tuple, or an array of structs. A field the file
holds but your type does not name is left unread. A field your type names but the file does not
hold stops with an error. Your type is built with its default constructor.

The types are stated, so this works inside a small compiled program, and `@matload` takes these
types too: `@matload f cfg::Settings`.

### Types from a template file: `@matstructs`

**Point the macro at one file, and every file shaped like it reads into concrete, nested types.**

Use it for a family of files that share one layout: one file per test run, per day of
measurements, or per run of a simulation. One of them is the template; the program then reads
all of them fully typed.

```julia
@matstructs Cfg "template.mat" "cfg"     # the types of one variable
@matstructs Lim "template.mat" "cfg/limits" # a field, or "cfg/runs/1" for one cell item
@matstructs Cfg "template.mat" unwrap    # the only variable, whatever it is called
@matstructs Run "template.mat"           # one field for every variable in the file
@matstructs Run ["a.mat", "b.mat"] "run" # what several templates agree on

cfg = matread(matopen("today.mat"), "cfg", Cfg)
run = matread("today.mat", Run)
cfg.limits.hi
run.cfg.runs[2].name
```

The template is read while the code is compiled, and the struct definitions its shape implies
are written where the macro stands. At run time only the typed reads are left, so the program
works inside a small compiled program and never holds a `Dict{String,Any}`.

| in the template | the field type |
|---|---|
| a struct | a struct of its own, such as `CfgLimits` |
| a cell of structs of one shape, or a struct array | an array of one struct |
| a cell whose items share one type | an array of that type, such as `Matrix{String}` |
| a cell of mixed items | a `Tuple` of their types |
| a 1x1 number | the number, such as `Float64` |
| anything else | its own type, such as `Matrix{Float64}` |

`unwrap` is for the common case of a file that wraps one struct in a name that changes from
file to file, such as the name the struct had in MATLAB or the name of the file. Naming that
variable in the macro would write it into the types, and then no other file would read into
them. `unwrap` drops that layer, so the types describe the struct itself and the name is given
at run time:

```julia
f = matopen("today.mat")
cfg = matread(f, only(keys(f)), Cfg)
```


### When one template is not enough

One template is one sample. A field that is empty in it cannot be described: a struct with no
fields and an empty cell hold nothing to take a type from. Such a field is **left out** of the
type, with a warning that names it, rather than guessed at. An empty array of numbers or text
is described, since it carries its own element type.

Give a list of templates to describe more. A field is then named only if **every** template
describes it, which keeps the type readable from every file of that shape.

- A field that one template lacks, or holds empty, is left out and named in the warning.
- A field two templates describe differently, a scalar in one and a matrix in the other, stops
  with an error. One field type cannot match both.
- Merging reaches into structs, but not into the items of a cell array.

Read a field the type leaves out where it is there:

```julia
f = matopen("today.mat")
run = matread(f, "run", Run)
opt = isempty(matkeys(f, "run/opt")) ? nothing : matread(f, "run/opt", Opt)
```

If a template is not representative, leaving it out of the list is the other answer.

To see or edit the definitions instead, `println(matstructs(matread("template.mat")["cfg"], :Cfg))`
writes the same definitions as code; `matstructs` also takes a `Dict` from MAT.jl or a nested
`NamedTuple`. `tostruct(Cfg, d)` converts a `Dict` or `NamedTuple` you already hold into those
types. From a `NamedTuple` it works inside a small compiled program; from a `Dict{String,Any}`
it cannot, since every value is `Any` until the program runs.


## What the check does

When you give the type, the package does 3 checks against the file:

1. the kind of number, such as a whole number or a decimal number
2. the width in bytes
3. the sign, for whole numbers

An empty array has no numbers to check, so its MATLAB class is compared with the type instead.

If a check fails, the package stops with an error. It does not read the bytes as the wrong
type.

Use `matclass` first if you do not know what is in the file. It gives a name for the type. It
gives `MAT_UNSUPPORTED` for a type this package does not read. It does not stop with an error.

## Order of the dimensions

**You get the same array that MATLAB shows. Nothing is turned around.**

MATLAB and Julia both put the first dimension down the columns. The file keeps the dimensions
in the opposite order. The two effects cancel.

## What this package reads and writes

**It reads far more than it writes.** The last column says whether `matwrite` can put the type
back.

| MATLAB type | you get | written |
|---|---|---|
| `double`, `single` | `Array{Float64,N}`, `Array{Float32,N}` | yes |
| `int8` to `int64`, `uint8` to `uint64` | `Array{T,N}` | yes |
| `logical` | `Array{Bool,N}` | yes |
| `char`, one row | `String` | yes |
| empty arrays | the shape stays, such as `0x3` | yes |
| `cell` | `Array{MatRef,N}`, one mark for each item | yes, from a `Tuple` or an `Array{Any,N}` |
| `struct` | fields by path; `matkeys` gives the names | yes, from a `NamedTuple` or a `Dict` |
| complex numbers | `Array{Complex{T},N}` | yes |
| `char`, any shape | `Array{Char,N}` | yes |
| struct arrays | each field is an `Array{MatRef,N}` | as a cell array of structs |
| `datetime` | `Array{DateTime,N}` | no |
| `string`, `categorical` | `Array{String,N}` | no |
| `table` | a `NamedTuple` of columns | as a struct of columns |
| objects of a class you wrote | properties by path | as a struct of properties |
| function handles | the values MATLAB stored, by path | as a struct of the stored values |
| objects of a class written before 2008 | properties by path | as a struct of properties |

## Boxes with mixed contents

**A cell array gives you marks, not values. You follow one mark at a time.**

Think of a cloakroom. You get a numbered ticket, not the coat. You hand back one ticket and
get one coat.

The items in a cell array can have different types. A function that returns all of them at
once would have no single type. So you get one mark for each item. The mark type is `MatRef`.

```julia
cells = matread(f, "c", Matrix{MatRef})
matclass(f, cells[1])                     # look before you choose a type
matread(f, cells[1], Matrix{Float64})     # follow the mark

matkeys(f, "s")                           # the field names of a struct
matread(f, "s/a", Matrix{Float64})        # one field, by path
```

A cell inside a cell gives you more marks. The steps stay the same.

A step of digits in a path is an index into a cell or struct array, counted as MATLAB counts:

```julia
matread(f, "runs/2/count", Float64)       # item 2 of the cell `runs`
matread(f, "runs/1,2/count", Float64)     # row 1, column 2, when one number is not enough
```

One element of a struct array is spread across its fields, so an index into one has to be
followed by a field name.

**A path can also start at a mark.** This is how you read a field of a struct held in a cell:

```julia
runs = matread(f, "runs", Matrix{MatRef})
one = runs[1, 1]

matread(f, one, "count", Float64)                # one number
matread(f, one, "inner/values", Matrix{Float64}) # a field of a field
matref(f, one, "inner")                          # step down without reading

v = @matload f, one begin                        # or read several at once
    count = "count"::Float64
    values = "inner/values"::Matrix{Float64}
end
```

## Objects of a class

**An object holds no data. It holds numbers that point into a table.**

Think of a library catalogue card. The card is not the book. The card tells you the shelf.

MATLAB keeps the table in a hidden part of the file. This package follows the numbers for you.
An object then behaves like a struct.

```julia
matobjectclass(f, "obj")                  # "TestClasses.BasicClass"
matkeys(f, "obj")                         # the property names
matread(f, "obj/a", Matrix{Float64})      # one property, by path
```

Properties added later with `addprop` are in the list too. An object held by another object
is found as well.

A `datetime`, a `string`, a `categorical` and a `table` are objects too, and the package knows
the rule for each.

A saved function handle holds no code. MATLAB stores a named handle such as `@sin` as the
name `sin`, and an anonymous one such as `@(x) x` as the text of the expression plus the
values it captured. It reads as a set of named values, like a struct. You can see what a file
referred to. You cannot call it from Julia.

## Tables

**A table reads as a named tuple of columns.**

A named tuple of vectors is already a column table, so anything that reads the Tables.jl
interface takes the result as it is. This package needs no dependency for that.

```julia
t = matread(f, "flights")     # every column, with the types taken from the file
t.Customer

using DataFrames
DataFrame(t)
```

For a small compiled program you state the columns and their types. Each type is the type of
a whole column, so it is a `Vector`:

```julia
t = matread(f, "flights", NamedTuple{
    (:FlightNum, :Customer),
    Tuple{Vector{Float64}, Vector{String}},
})
```

You may ask for some of the columns only, in any order.

## Writing

```julia
matwrite("out.mat", "A" => A, "flags" => flags, "label" => "hello")
```

**A named tuple becomes a struct. A tuple becomes a cell array. Both nest.**

```julia
matwrite(
    "run.mat",
    "cfg"  => (gain = 2.5, mode = "fast", limits = (1.0, 10.0)),
    "runs" => ([1.0 2.0], "second", (name = "third", ok = true)),
)
```

| you give | MATLAB sees |
|---|---|
| an `Array` of numbers or `Bool` | an array of the matching type |
| one number or `Bool` | a 1x1 array |
| a `String` | text |
| a `NamedTuple` | a struct, one field per name |
| a `Tuple` | a cell array of one row |

Every type above is settled while your program is compiled, so writing those works inside a
small compiled program, as reading does.


A result written from a named tuple reads back into one:

```julia
matwrite("out.mat", "gain" => 2.5, "label" => "run 3")

v = @matload "out.mat" begin
    gain::Float64
    label::String
end
```

Large arrays are compressed when that makes them smaller. To write larger files faster, use
`MatWriter(compress = false)`.

A name must be a letter, then letters, digits and underscores. A field name may also start with an
underscore. Any other name stops with an error.

### Writing back what you read

**A `Dict` becomes a struct. Any other array, such as `Array{Any}`, becomes a cell array of
the same shape.** These are what `matread(path)` and MAT.jl give back, so a file read either way
can be written again, unless it holds something from the table above that is not written, such as a
`datetime`:

```julia
matwrite("copy.mat", matread("original.mat"))
matwrite("copy.mat", MAT.matread("original.mat"))
```

Load MAT.jl with `import MAT`. Both packages export `matread`, `matwrite` and `matopen`, so after
`using MAT` and `using Mate73` together those names work only with the package in front.

| you give | MATLAB sees |
|---|---|
| an `AbstractDict` | a struct, one field per key; the fields of a plain `Dict` are sorted by name |
| any other array, such as `Array{Any}` | a cell array of the same shape |
| a `Char` or an `Array{Char}` | text, keeping its shape |
| a range, a view or a `BitArray` | an array of the matching type |

With MAT.jl loaded as well, its own types are written in a simpler form:

| MAT.jl gives | MATLAB sees |
|---|---|
| `MatlabStructArray` | a cell array of structs, of the same shape |
| `MatlabTable` | a struct with one field per column |
| `MatlabClassObject`, `MatlabOpaque`, `FunctionHandle` | a struct of their properties; the class is lost |

The type of each value inside a `Dict` or an `Array{Any}` is found only while the program
runs, so these cannot be used inside a small compiled program. Use a `NamedTuple` and a
`Tuple` there.

### From a JLD2 file

**With JLD2.jl loaded as well, an open JLD2 file is written as a MATLAB file, one variable for
each of its variables.**

```julia
using JLD2
jldopen(f -> matwrite("data.mat", f), "data.jld2")
```

| in the JLD2 file | MATLAB sees |
|---|---|
| a struct, whether or not its type is defined where you load it | a struct, one field per field |
| a group | a struct, one field per member |
| a `Dict` with `String` or `Symbol` keys | a struct, one field per key |
| a `Symbol` | text |
| anything `matwrite` takes | the same as `matwrite` |

The Julia type of a struct is lost; only its fields are written. A value with no MATLAB form,
such as `nothing` or an `Int128`, stops with an error that says where it is, as in
`cannot write cfg.z(1): Int128 has no MATLAB form`, rather than being left out.

## Where the package stops

**Read this part first: three limits can give you an answer that is not the one you expect.**

Everything else here is meant to work or to stop with an error. These 3 do neither.

**The order of more than 4000 struct fields.** A struct keeps the order of its fields, both when
written and when read. One with more than 4000 fields is written without it, so MATLAB lists them
alphabetically.

**Arrays of objects.** One variable can stand for many objects. This package uses the first
one. `matobjectclass`, `matkeys` and every property path describe that first object, and say
nothing about the rest.

**A MATLAB class with no rule of its own.** `datetime`, `string`, `categorical` and `table`
each have a rule that turns their stored parts into the value MATLAB shows. `duration` and
`calendarDuration` do not, so you get a `Dict` of their properties instead. That is the same
thing you get for a class you wrote yourself, which is the intended answer there and a partial
one here.

### What stops with an error

| you asked for | what happens |
|---|---|
| a sparse array | error |
| a `categorical` element MATLAB shows as `<undefined>` | error; there is no text to give |
| a property MATLAB keeps in the table rather than beside it | error |
| an empty `Tuple`, on write | error; an empty `Array{Any}` writes an empty cell |
| a soft or external link, which only other HDF5 tools write | error; `keys` lists it and `matclass` gives `MAT_UNSUPPORTED` |
| a compound that is not a complex number | error |
| text that is not valid UTF-8, on write | error |
| text above code point 65535, as `Array{Char,N}` | 2 units, not 1; the `String` method joins them |

### What is not built yet

- **Writing** `datetime`, `string` or `categorical`. All of these read.
- **Writing struct arrays, tables and objects as themselves.** They are written in the simpler
  form above, so MATLAB reads a cell array or a struct in their place.
- **Writing sparse arrays as sparse.** A sparse array is written as a full one.
- **The row names of a table.** Only the columns are read.
- **The value a class gives a property in its own definition.** An object that never set the
  property lists no property at all.
- **Calling a function handle.** The file holds a name, or the text of an expression, never
  code.

The package reads the shapes MATLAB writes. HDF5 that MATLAB would never write stops with an
error: superblock version 1, data layout versions from 4 on, shared header messages, and filters
other than deflate and shuffle.

MATLAB keeps 2 names for itself, `#refs#` and `#subsystem#`. They hold the contents of cells
and the object tables, so they are parts of other variables rather than variables of their
own, and `keys(f)` leaves them out. Both are still reachable by name if you want to look.
Writing a variable under a name that starts with `#` stops with an error, since a reader would
take it for one of these rather than for a variable.

## Tests

**Every value is compared against a second, independent reader.**

The tests use MAT.jl. That package reads through the HDF5 C library. It shares no code with
this one. The test files come from MATLAB itself.

Files that this package writes are read back through the same C library. That library checks
the internal totals in the file. It does not check the label MATLAB looks for in front, so it
can read a file that MATLAB refuses.

MATLAB itself therefore reads a written file too, in the build service, and compares every
value. It then saves the same values, and this package must read that file the same way. The
scripts are in `matlab/`.

## How this package was written

**Claude wrote much of this package, with a human directing and reviewing it.** The commit log
says which changes were assisted.

This is worth knowing because a reader deserves to judge the code on the right terms. The
answer to "is it correct?" does not rest on who typed it: every value is checked against a
second reader that shares no code with this one, and the file format work is checked against
files MATLAB itself wrote. Those checks are in the section above, and you can run them.

## The small-program check

**A test proves that this package works inside a small compiled program.**

Two checks run, and they cover different things.

1. `trim/trimcheck.jl` runs the compiler check on every entry point. It finds the same
   problems the real build finds.
2. `juliac/build.jl` builds a real program and runs it. This step also links the program and
   starts it. The first check does neither.

Run them yourself:

```
julia --project=. juliac/build.jl
```

The build fails unless the program prints the same answer as normal Julia code.
