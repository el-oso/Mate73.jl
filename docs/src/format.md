# The format

**A version 7.3 `.mat` file is an HDF5 file with a MATLAB label in front and MATLAB notes
beside each array.**

HDF5 is a general file format for arrays. It says how the bytes are stored. It does not say
what MATLAB means by them. The notes beside each array carry that meaning. Their names all
start with `MATLAB_`.

## What this package reads and writes

**It reads far more than it writes.** The last column says whether `matwrite` can put the type
back.

| MATLAB type | you get | written |
|---|---|---|
| `double`, `single` | `Array{Float64,N}`, `Array{Float32,N}` | yes |
| `int8` to `int64`, `uint8` to `uint64` | `Array{T,N}` | yes |
| `logical` | `Array{Bool,N}` | yes |
| `char`, one row | `String` | yes |
| empty arrays | the shape stays, so a `0x3` stays `0x3` | yes |
| `cell` | `Array{MatRef,N}`, one mark for each item | yes, from a `Tuple` or an `Array{Any,N}` |
| `struct` | fields by path; `matkeys` gives the names | yes, from a `NamedTuple` or a `Dict` |
| complex numbers | `Array{Complex{T},N}` | yes |
| `char`, any shape | `Array{Char,N}`, as 16-bit units | yes |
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

The items in a cell array can have different types. The same is true for each field of a
struct array. A function that returned all of them at once would have no single type. So you
get one mark for each item. The mark type is [`MatRef`](@ref).

```julia
cells = matread(f, "c", Matrix{MatRef})
matclass(f, cells[1])                      # look before you choose a type
matread(f, cells[1], Matrix{Float64})      # follow the mark

matkeys(f, "s")                            # the field names of a struct
matread(f, "s/a", Matrix{Float64})         # one field, by path
```

A cell inside a cell gives you more marks. The steps stay the same. Paths can also go deeper,
such as `"s/inner/a"`.

### A path that starts at a mark

**A path can start at a mark instead of at the top of the file.**

This matters for a cell of structs, which is a common shape. The cell gives you a mark for
each struct. From there you name the field you want:

```julia
runs = matread(f, "runs", Matrix{MatRef})
one = runs[1, 1]

matread(f, one, "count", Float64)                # one number
matread(f, one, "inner/values", Matrix{Float64}) # a field of a field
matread(f, one, "parts/name", Matrix{MatRef})    # a cell field, so more marks
```

The path works the same way it does at the top of the file. It goes down as many steps as you
write. Every type the 2-argument form takes is taken here as well, and the checks are the same
ones.

A plain number type means a MATLAB scalar. You get the value, not the 1x1 array.

[`matref`](@ref) steps down without reading, for a place you want to use more than once:

```julia
inner = matref(f, one, "inner")
matread(f, inner, "values", Matrix{Float64})
matread(f, inner, "extra", Matrix{Float64})
```

## Objects of a class

**An object holds no data. It holds numbers that point into a table.**

Think of a library catalogue card. The card is not the book. The card tells you the shelf.

MATLAB keeps that table in a hidden entry named `#subsystem#`. MathWorks does not publish the
layout of the table. People worked it out by reading files. The notes they wrote are
[here](https://github.com/foreverallama/matio/blob/main/docs/subsystem_data_format.md).

This package follows the numbers for you. An object then behaves like a struct.

```julia
matobjectclass(f, "obj")             # "TestClasses.BasicClass", with the namespace
matkeys(f, "obj")                    # the property names
matread(f, "obj/a", Matrix{Float64}) # one property, by path
```

Properties added later with `addprop` are in the list too. Each one is itself a small object.
It holds the name you gave and the value. This package follows that step as well.

`matclass` still reports `MAT_UNSUPPORTED` for an object. That function answers one question:
is this a plain array? An object is not. Ask `matobjectclass` instead.

An object held by another object is found too. MATLAB writes the note that marks an object
only at the top level. Inside the hidden entry it writes none, so the only mark left is the
tag the index array starts with. This package reads that tag, as MATLAB does.

### Dates

A MATLAB `datetime` is an object too, but this package knows the rule for it. Its `data`
property counts milliseconds from 1 January 1970, so it reads as a `DateTime`:

```julia
using Dates
t = matread(f, "when", Matrix{DateTime})   # or matread(f, "when")
```

A time zone on the MATLAB side is not applied. MATLAB may store a step smaller than a
millisecond, which a `DateTime` cannot hold, and that part is dropped.

### Text held as a `string`

A MATLAB `string` is an object as well, and this package knows its rule too.

A `string` is not a `char`. MATLAB keeps a `char` array as text beside the array. It keeps a
`string` array as one block of numbers, holding in order: a version, the number of
dimensions, the dimensions, the length of each piece of text, and then all the text back to
back as 16-bit units.

```julia
names = matread(f, "names", Matrix{String})   # or matread(f, "names")
```

You get one `String` for each element, in the shape MATLAB used.

A `categorical` reads as text too. MATLAB keeps a list of the choices and one number for each
element, counting into that list. You get the text of the choice.

### Tables

**A table reads as a named tuple of columns.**

Think of a filing cabinet. Each drawer has a label on the front and holds one kind of paper.
You take out a whole drawer, not one sheet.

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

You may ask for some of the columns only, in any order. A name the table does not have stops
with an error.

### Function handles

**A saved function handle holds no code. It holds the name, or the text you typed.**

Think of a phone number written on a card. The card does not ring. Someone has to dial it.

MATLAB stores a named handle such as `@sin` as the name `sin`. It stores an anonymous handle
such as `@(x) x` as the text of the expression, together with the values it captured when you
made it. It also stores the folder MATLAB was installed in.

So you can read what a saved file referred to. You cannot call it from Julia; there is nothing
to call.

A handle reads as a set of named values, like a struct:

```julia
matkeys(f, "h")                            # ["function_handle", "matlabroot", ...]
matread(f, "h/function_handle/function", String)
```

`matobjectclass` gives an empty string for a handle. A handle carries the note that marks an
object, but it is not a `classdef` instance, so it has no class name in the hidden table.

## Empty arrays

**An empty array keeps its shape.**

MATLAB does not store zero items. It stores a short list of the dimensions, with a note named
`MATLAB_empty`. So a `0x3` array stays a `0x3` array.

## Two notes do the work

HDF5 cannot tell a true-or-false value from a small whole number. They have the same bytes.
Two MATLAB notes settle it:

- `MATLAB_class` gives the MATLAB type name, such as `double`.
- `MATLAB_int_decode` marks `logical` with a 1 and `char` with a 2.

If you read a `logical` array as `UInt8`, the package stops with an error. The reverse also
stops. Neither case is a silent success.

## How the bytes are stored

**Two programs write this format in 2 different shapes. This package reads both.**

| | MATLAB writes | The HDF5 C library writes |
|---|---|---|
| Superblock | version 0 | version 2 |
| Object headers | version 1 | version 2 |
| Groups | local heap and a version 1 tree | link messages, in a heap past 8 of them |

MATLAB writes the left column. The HDF5 C library writes the right column. HDF5.jl, MAT.jl and
this package all write the right column. This package never uses the heap. MATLAB reads both.

The bytes of an array sit in one of 3 layouts:

- **compact**, inside the header, for very small arrays
- **contiguous**, in one block
- **chunked**, in blocks, and often compressed

**Most real arrays use the chunked layout.** MATLAB compresses anything above a few hundred
bytes. Only the smallest variables are compact. This package reads chunked data with the
deflate and shuffle filters.

## What this package writes

`matwrite` writes the same shape as the HDF5 C library:

- a 512-byte block in front, holding the MATLAB label
- superblock version 2
- version 2 object headers
- a root group made of link messages
- arrays in one block each, or in blocks of about 64 KB compressed with deflate, when that is
  smaller; each block is also shuffled first where that helps
- the `MATLAB_` notes beside each array

Version 2 parts each carry a running total of their own bytes. The HDF5 C library checks these
totals. A wrong total is rejected. It is not accepted quietly.

### What you can write

| you give | MATLAB sees |
|---|---|
| an `Array` of numbers or `Bool` | an array of the matching type |
| one number or `Bool` | a 1x1 array |
| a `String` | text |
| a `NamedTuple` | a struct, one field per name |
| a `Tuple` | a cell array of one row |

**A named tuple becomes a struct. A tuple becomes a cell array. Both nest.**

```julia
matwrite(
    "run.mat",
    "cfg"  => (gain = 2.5, mode = "fast", limits = (1.0, 10.0)),
    "runs" => ([1.0 2.0], "second", (name = "third", ok = true)),
)
```

Every type above is settled while your program is compiled, so writing those works inside a
small compiled program, as reading does.


A struct is a group holding one member for each field, so a struct inside a struct is a group
inside a group.

A cell holds no values. It holds the address of each item, as a library catalogue card holds a
shelf number. The items themselves are written in a hidden entry named `#refs#`, which is where
MATLAB puts them too. An item must be linked under some name, or nothing could walk to it.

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

Everything else on this page is meant to work or to stop with an error. These 3 do neither.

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

You will see these. They do not pass silently.

| you asked for | what happens |
|---|---|
| a sparse array | error |
| a `categorical` element MATLAB shows as `<undefined>` | error; there is no text to give |
| a property MATLAB keeps in the table rather than beside it | error; only a property with an address can be followed |
| an empty `Tuple`, on write | error; an empty `Array{Any}` writes an empty cell |
| a soft or external link, which only other HDF5 tools write | error; `keys` lists it and `matclass` gives `MAT_UNSUPPORTED` |
| a compound that is not a complex number | error |
| text that is not valid UTF-8, on write | error |
| text above code point 65535, as `Array{Char,N}` | 2 units, not 1; the `String` method joins them |

The last row is the one to watch. MATLAB keeps text as 16-bit units and `Array{Char,N}` gives
you those units one for one, so a rare character arrives as a pair. Ask for a `String` and the
pair is joined for you. MAT.jl gives one `String` for each row instead; this package gives what
MATLAB stored.

### What is not built yet

Nothing here is a decision against the feature. It is work not done.

- **Writing** `datetime`, `string` or `categorical`. All of these read.
- **Writing struct arrays, tables and objects as themselves.** They are written in the simpler
  form above, so MATLAB reads a cell array or a struct in their place.
- **Writing sparse arrays as sparse.** A sparse array is written as a full one.
- **The row names of a table.** Only the columns are read.
- **The value a class gives a property in its own definition.** An object that never set the
  property lists no property at all.
- **Calling a function handle.** The file holds a name, or the text of an expression, never
  code. Turning either into something callable is a job for another tool.

Sparse arrays are the one item with a condition attached. `SparseArrays` looks up files on
disk when it loads, and a small compiled program stops before it runs if it cannot find them.
So sparse support has to arrive as an optional dependency, off the path every other read takes.

### Limits of the reader itself

The package reads the shapes MATLAB writes. Another tool can write HDF5 that MATLAB never
would, and those stop with an error: superblock version 1, data layout versions from 4 on, shared
header messages, and filters other than deflate and shuffle.

Two limits are fixed in the code: 32 dimensions for one array, which is also HDF5's own, and 4
filters for one array.
MATLAB stays far below both.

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
the running totals and the structure. A bad file fails there. A file cannot pass by being
wrong in the same way twice.
