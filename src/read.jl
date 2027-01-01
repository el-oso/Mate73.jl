# The reading API. A caller states the type it expects, so every read has a concrete return
# type — `--trim=safe` rejects a call whose return type is only known from the file.

"""
    MatClass

The MATLAB type of a variable, taken from the note beside it in the file.

`MAT_UNSUPPORTED` covers everything this package does not read, a link to a path among them. So
you can look through a whole file and skip what you cannot use. Nothing stops with an error.
"""
@enum MatClass::UInt8 begin
    MAT_UNSUPPORTED
    MAT_DOUBLE
    MAT_SINGLE
    MAT_INT8
    MAT_INT16
    MAT_INT32
    MAT_INT64
    MAT_UINT8
    MAT_UINT16
    MAT_UINT32
    MAT_UINT64
    MAT_LOGICAL
    MAT_CHAR
    MAT_CELL
    MAT_STRUCT
end

# A static ladder rather than a lookup table: the result is then a compile-time-known enum
# rather than a value fetched from a container.
function classof(s::String)
    s == "double" && return MAT_DOUBLE
    s == "single" && return MAT_SINGLE
    s == "int8" && return MAT_INT8
    s == "int16" && return MAT_INT16
    s == "int32" && return MAT_INT32
    s == "int64" && return MAT_INT64
    s == "uint8" && return MAT_UINT8
    s == "uint16" && return MAT_UINT16
    s == "uint32" && return MAT_UINT32
    s == "uint64" && return MAT_UINT64
    s == "logical" && return MAT_LOGICAL
    s == "char" && return MAT_CHAR
    s == "cell" && return MAT_CELL
    s == "struct" && return MAT_STRUCT
    return MAT_UNSUPPORTED
end

"""
    MatFile

An open MATLAB file, with the names of its variables and the place of each one.

Make one with [`matopen`](@ref).
"""
struct MatFile
    h5::H5File
    names::Vector{String}
    addrs::Vector{Int}
    # The subsystem is parsed on first use and kept here. A vector of at most one element is
    # the cache: an immutable file object with a mutable field would not be concrete.
    mcos::Vector{McosState}
    lock::ReentrantLock   # held while `mcos` is filled, so several tasks can read one file
end

"""
Read an array at a reference, skipping the MATLAB class checks. Used for the subsystem, whose
cells are not MATLAB values in their own right. The rank is given rather than taken from the
file so that the return type is concrete.
"""
function readarray(f::MatFile, r::MatRef, ::Type{Array{T, N}}) where {T, N}
    oi = objinfo(f.h5, r.addr)
    oi.nd == N || error("subsystem cell has rank ", oi.nd, ", not ", N)
    return readvalues(f, oi, "subsystem cell", Array{T, N})
end

"""
    matopen(path) -> MatFile

Open a MATLAB `.mat` file of version 7.3 and read the list of variable names in it.

Only the parts of the file you read are loaded, except on Windows, where the whole file is loaded
at once. That lets you replace or delete the file while it is open here.
"""
function matopen(path::String)
    try
        h5 = open_h5(path)
        names, addrs = rootentries(h5)
        return MatFile(h5, names, addrs, McosState[], ReentrantLock())
    catch e
        damaged(e)
    end
end

"""
The names of the variables in the file. The two names MATLAB keeps for itself, `#refs#` and
`#subsystem#`, hold the parts of other variables rather than variables of their own, so they
are left out.
"""
Base.keys(f::MatFile) = String[name for name in f.names if !startswith(name, "#")]

"""
    matread(path, name, T) -> T

Open a file and read one variable from it, in one step.

Use this when you want a single variable. Use [`matopen`](@ref) first when you want more than
one, so that the file is read once instead of once per variable.

```julia
A = matread("results.mat", "A", Matrix{Float64})
```

You state the type, so this works inside a small compiled program. The values are copied out
of the file, so the result stays valid once nothing refers to the file any more.
"""
matread(path::String, key::String, ::Type{T}) where {T} = matread(matopen(path), key, T)

"""
    matref(f, parent, path) -> MatRef

Find what `path` names below `parent`, and give back a mark for it without reading it.

`parent` marks a struct, an object, or one item of a cell or struct array. Use this to step
down to a place you want to read from more than once, or to a cell you mean to walk.

```julia
items = matread(f, "runs", Matrix{MatRef})
parts = matref(f, items[1], "parts")     # a struct two steps down
matread(f, parts, "name", String)
```
"""
matref(f::MatFile, parent::MatRef, path::String) = MatRef(lookup(f, parent, path))

"""
    matread(f, parent, path, T) -> T

Read what `path` names below `parent`, as type `T`.

`parent` marks a struct, an object, or one item of a cell or struct array. A cell array gives
you one mark for each item, so this is how you read a field of the struct behind one of them.

```julia
runs = matread(f, "runs", Matrix{MatRef})
one = runs[1, 1]

n = matread(f, one, "count", Float64)                 # one number
v = matread(f, one, "inner/values", Matrix{Float64})  # a field of a field
names = matread(f, one, "parts/name", Matrix{MatRef})
```

`path` goes down as many steps as you write, with `/` between them. Every type the 3-argument
form takes is taken here as well, a plain number type among them.

You state the type, so this works inside a small compiled program.
"""
function matread(f::MatFile, parent::MatRef, path::String, ::Type{T}) where {T}
    return matread(f, MatPath(lookup(f, parent, path), path), T)
end

"""
Address of the object at `path`. A path may descend through groups with `/`, which is how a
struct's fields are reached: `matread(f, "s/a", Matrix{Float64})`. A step of digits is an
index into a cell or struct array: `matread(f, "runs/2/a", Matrix{Float64})`.
"""
lookup(f::MatFile, path::String) = walkpath(f, -1, f.names, f.addrs, path)

"""
Address of the object at `path`, starting from the object `parent` points at rather than from
the top of the file.

`parent` may be a struct, an object, or one item of a cell or struct array. The path then
means the same thing it means at the top of the file.
"""
function lookup(f::MatFile, parent::MatRef, path::String)
    names, addrs = groupentries(f.h5, parent.addr)
    return walkpath(f, parent.addr, names, addrs, path)
end

"""
One step of a path read as subscripts, or `nothing` when the step is a name.

A step of digits, or of digits separated by commas, indexes a cell or struct array: `"1"`,
`"2,3"`. No MATLAB field name starts with a digit, so nothing a name could be is taken for an
index.
"""
function indexstep(part::AbstractString)
    isempty(part) && return nothing
    isdigit(first(part)) || return nothing
    subs = Int[]
    for s in split(part, ',')
        n = tryparse(Int, s)
        isnothing(n) && return nothing
        push!(subs, n)
    end
    return subs
end

"""
The 1-based position `subs` names in an array of `dims`, in the order MATLAB counts.

One subscript counts straight through, as MATLAB's `a(7)` does. Any other number of them must
match the number of dimensions.
"""
function linearindex(subs::Vector{Int}, dims::Vector{Int}, part::AbstractString, path::String)
    n = prod(dims)
    all(>=(1), subs) || error(
        "index \"", part, "\" in \"", path, "\" counts from 1, so 0 and below name nothing",
    )
    shape = join(dims, "x")
    if isone(length(subs))
        subs[1] <= n || error(
            "index \"", part, "\" in \"", path, "\" is past the end of a ", shape,
            ", which holds ", n, " items",
        )
        return subs[1]
    end
    length(subs) == length(dims) || error(
        "index \"", part, "\" in \"", path, "\" gives ", length(subs),
        " subscripts for a ", shape, "; give one, or give all ", length(dims),
    )
    lin = 1
    stride = 1
    for k in eachindex(dims)
        subs[k] <= dims[k] || error(
            "index \"", part, "\" in \"", path, "\" is outside a ", shape,
        )
        lin += (subs[k] - 1) * stride
        stride *= dims[k]
    end
    return lin
end

"""
Does this object header describe a list of marks: a cell array, or one field of a struct
array? Both hold one mark per item, so both are indexed the same way.
"""
ismarklist(oi::ObjInfo) = oi.dt_class == DT_REFERENCE && !isgroup(oi)

"""
Does this object header describe one field of a struct array? Such a field has no MATLAB class
of its own, which is what tells it apart from a cell array held by a single struct.
"""
ismarkfield(oi::ObjInfo) = ismarklist(oi) && isempty(oi.mclass)

"""
Is the group `oi` describes a struct array rather than a single struct? A struct array keeps
one list of marks per field, where a single struct keeps each field's value itself.
"""
function isstructarraygroup(f::MatFile, oi::ObjInfo)
    nms, ads = groupentries(f.h5, oi)
    isempty(nms) && return false
    return ismarkfield(objinfo(f.h5, ads[1]))
end

"""
The address the mark at `subs` holds, out of the list of marks `oi` describes.

The marks are read flat, since the rank of a path's target is known only while the program
runs and so cannot be a type parameter.
"""
function markat(
        f::MatFile, oi::ObjInfo, name::String, subs::Vector{Int}, part::AbstractString,
        path::String,
    )
    dims = matsize(f.h5, oi)
    lin = linearindex(subs, dims, part, path)
    checkstored(f, oi, name, storedsize(MatRef))
    marks = Vector{MatRef}(undef, prod(dims))
    readvalues!(marks, f, oi, name)
    return marks[lin].addr
end

"""
Follow `path` one step at a time from a starting point.

`addr` is where the walk stands and is negative at the top of the file, which has no object of
its own. `names` and `addrs` are what that starting point contains.

One element of a struct array is not an object of its own: the array keeps one list of marks
per field, so the element is settled only by the field named after it. Such an index is
therefore held in `pending` until the next name arrives.
"""
function walkpath(
        f::MatFile, addr::Int, names::Vector{String}, addrs::Vector{Int}, path::String,
    )
    pending = Int[]
    pendingpart = ""
    for part in split(path, '/'; keepempty = false)
        subs = indexstep(part)
        if !isnothing(subs)
            isempty(pending) || error(
                "\"", path, "\" has two indexes in a row; one index names one item",
            )
            addr >= 0 || error(
                "\"", path, "\" starts with an index; a file holds variables by name",
            )
            oi = objinfo(f.h5, addr)
            if isgroup(oi)
                if isstructarraygroup(f, oi)
                    pending = subs
                    pendingpart = String(part)
                    continue
                end
                # MATLAB counts a single struct as a 1x1 struct array, so `s(1)` is `s` and
                # nothing else exists to name.
                (isone(length(subs)) && isone(subs[1])) || error(
                    "index \"", part, "\" in \"", path,
                    "\" names a single struct, which holds only item 1",
                )
                continue
            end
            ismarklist(oi) || error(
                "index \"", part, "\" in \"", path, "\" names a ", oi.mclass,
                " array, which is read whole; index the result instead",
            )
            addr = markat(f, oi, path, subs, part, path)
            names, addrs = groupentries(f.h5, addr)
            continue
        end
        found = -1
        for i in eachindex(names)
            if names[i] == part
                found = addrs[i]
                found >= 0 || error(
                    "\"", path, "\" leads to a link to a path rather than to a value, and such ",
                    "links are not followed",
                )
                break
            end
        end
        if found < 0 && addr >= 0
            # Not a group member: a MATLAB object's properties live in the subsystem, and
            # are reached by the same path syntax as a struct's fields.
            oi = objinfo(f.h5, addr)
            isobjectref(f, oi) || error("no variable or field named \"", path, "\" in this file")
            found = objectproperty(f, oi, String(part))
        end
        found >= 0 || error("no variable or field named \"", path, "\" in this file")
        if !isempty(pending)
            foi = objinfo(f.h5, found)
            ismarklist(foi) || error(
                "\"", part, "\" in \"", path, "\" is not a field of a struct array",
            )
            found = markat(f, foi, path, pending, pendingpart, path)
            pending = Int[]
        end
        addr = found
        names, addrs = groupentries(f.h5, addr)
    end
    isempty(pending) || error(
        "\"", path, "\" ends at one element of a struct array, which is not an object of its ",
        "own; name a field of it, as in \"", path, "/a\"",
    )
    addr >= 0 || error("empty path")
    return addr
end

"""
The value of `MATLAB_object_decode` that marks a `classdef` instance. The other values, 1 and
2, mark a function handle and an old-style object, and both of those hold their own values in
a group rather than pointing into the subsystem.
"""
const MOBJECT_MCOS = 3

"The object ids a `classdef` variable refers to, and the subsystem it refers into."
function objectids(f::MatFile, oi::ObjInfo)
    oi.nd == 2 || error("a MATLAB object variable should be a 1xN index array, not rank ", oi.nd)
    return mcos_objectids(vec(readvalues(f, oi, "object", Matrix{UInt32})))
end

"""
Does this dataset stand for MATLAB objects?

At the top level MATLAB writes a note beside an object variable. Inside `#subsystem#` it
writes no note, so an object held by another object carries only the tag its index array
starts with. Ordinary numbers can start the same way, so the ids after the tag must also be
those of objects the file holds.

Reading the tag costs a read of the values, so the shape is checked first: an index array is
a single row or a single column, never a wider one.
"""
function isobjectref(f::MatFile, oi::ObjInfo)
    # A function handle and an old-style object are also marked, but each is a group holding
    # its own values, not an index into the subsystem.
    oi.mobject == MOBJECT_MCOS && return true
    iszero(oi.mobject) || return false
    (oi.mclass == "uint32" && oi.nd == 2 && !oi.mempty) || return false
    (matdim(oi.dims, 1, 2) == 1 || matdim(oi.dims, 2, 2) == 1) || return false
    ids = objectids(f, oi)
    isempty(ids) && return false
    # The first entry of the table is a placeholder, so the ids count from 1.
    n = length(mcos(f).tables.object_class) - 1
    return all(id -> 1 <= id <= n, ids)
end

"""
    matobjectclass(f, name) -> String

Give the full class name of a MATLAB object, such as `TestClasses.BasicClass`. The name
includes the namespace.

Give an empty string if the variable is not an object.

If the variable points to more than one object, this describes the first one.
"""
function matobjectclass(f::MatFile, key)
    oi = objinfo(f.h5, address(f, key))
    isobjectref(f, oi) || return ""
    ids = objectids(f, oi)
    isempty(ids) && return oi.mclass
    t = mcos(f).tables
    name = mcos_classname(t, mcos_objectclass(t, ids[1]))
    return isempty(name) ? oi.mclass : name
end

"""
A dynamic property is itself an object of class `meta.DynamicProperty`: its `DynamicName_`
holds the name the property was given, and its `DynamicValue_` the value. This pairs each
name with the address its value lives at.
"""
function dynamicproperties(f::MatFile, objid::Int)
    state = mcos(f)
    t = state.tables
    out = Tuple{String, Int}[]
    for propid in mcos_dynamicprops(t, objid)
        name = ""
        value = -1
        for (nameidx, kind, v) in mcos_props(t, propid)
            kind == MCOS_CELL || continue
            (nameidx >= 1 && nameidx <= length(t.names)) || continue
            i = v + 3
            (i >= 1 && i <= length(state.cells)) || continue
            if t.names[nameidx] == "DynamicName_"
                name = matread(f, state.cells[i], String)
            elseif t.names[nameidx] == "DynamicValue_"
                value = state.cells[i].addr
            end
        end
        (!isempty(name) && value >= 0) && push!(out, (name, value))
    end
    return out
end

"Property names of a MATLAB object: those declared by its class, then any added with `addprop`."
function objectkeys(f::MatFile, oi::ObjInfo)
    ids = objectids(f, oi)
    isempty(ids) && return String[]
    t = mcos(f).tables
    out = String[]
    for (nameidx, _, _) in mcos_props(t, ids[1])
        (nameidx >= 1 && nameidx <= length(t.names)) && push!(out, t.names[nameidx])
    end
    for (name, _) in dynamicproperties(f, ids[1])
        push!(out, name)
    end
    return out
end

"""
Address of one property of a MATLAB object. Only properties whose value is stored in the
subsystem's cell array can be addressed; an enumeration or an inline attribute is a value, not
an object, so it has no address.
"""
function objectproperty(f::MatFile, oi::ObjInfo, prop::String)
    ids = objectids(f, oi)
    isempty(ids) && error("this MATLAB object refers to no instance")
    state = mcos(f)
    t = state.tables
    for (nameidx, kind, value) in mcos_props(t, ids[1])
        (nameidx >= 1 && nameidx <= length(t.names)) || continue
        t.names[nameidx] == prop || continue
        kind == MCOS_CELL ||
            error("property \"", prop, "\" is stored inline, not as a value this package can address")
        # Index 0 names the third cell: the first two hold the metadata and a placeholder.
        i = value + 3
        (i >= 1 && i <= length(state.cells)) || error("property \"", prop, "\" points outside the subsystem")
        return state.cells[i].addr
    end
    for (name, value) in dynamicproperties(f, ids[1])
        name == prop && return value
    end
    return error("no property named \"", prop, "\" on this MATLAB object")
end

"""
    matkeys(f, path) -> Vector{String}

Give the names inside a group.

- For a struct, these are the field names.
- For an object, these are the property names. Properties added with `addprop` are included.
- For an empty `path`, these are the variable names at the top level of the file, the same as
  [`keys`](@ref) gives, so the two names MATLAB keeps for itself are left out.

The fields of a struct come in the order MATLAB shows them. Variables come in file order.
"""
function matkeys(f::MatFile, key)
    (key isa String && isempty(key)) && return keys(f)
    oi = objinfo(f.h5, address(f, key))
    isobjectref(f, oi) && return objectkeys(f, oi)
    return orderedentries(f.h5, oi)[1]
end

"""
    matclass(f, name) -> MatClass

Give the MATLAB type of a variable.

Give `MAT_UNSUPPORTED` for a type this package does not read. This does not stop with an
error, so you can look through a whole file first.

An object and a sparse array both report `MAT_UNSUPPORTED`. Neither is a plain array. For an
object, use [`matobjectclass`](@ref) instead.
"""
function matclass(f::MatFile, key)
    key isa String && for i in eachindex(f.names)
        (f.names[i] == key && f.addrs[i] < 0) && return MAT_UNSUPPORTED
    end
    oi = objinfo(f.h5, address(f, key))
    # A MATLAB object, or a sparse array, is not the plain class its attribute names.
    (oi.msparse < 0 && !isobjectref(f, oi)) || return MAT_UNSUPPORTED
    return classof(oi.mclass)
end

"""
An address that already knows the path it was reached by, so an error about it can name that
path rather than the address.
"""
struct MatPath
    addr::Int
    name::String
end

# A variable is named by a path or reached through a reference; both resolve to an address.
@inline address(f::MatFile, path::String) = lookup(f, path)
@inline address(::MatFile, r::MatRef) = r.addr
@inline address(::MatFile, k::MatPath) = k.addr

# What to call the object in an error message.
@inline keyname(path::String) = path
@inline keyname(r::MatRef) = string("the object at ", r.addr)
@inline keyname(k::MatPath) = k.name

"""
    matsize(f, name) -> Vector{Int}

Give the size of a variable, in the order MATLAB uses.

The result is a `Vector`, not a tuple. The number of dimensions comes from the file, so a
tuple would have no fixed length.
"""
function matsize(f::MatFile, key)
    return matsize(f.h5, objinfo(f.h5, address(f, key)))
end

function matsize(h5::H5File, oi::ObjInfo)
    if oi.mempty
        # An empty array stores its own dimensions as the dataset's contents, so that a
        # 0x3 keeps its shape rather than collapsing to 0x0.
        n = oi.nd >= 1 ? oi.dims[1] : 0
        (oi.data_off >= 0 && oi.dt_size > 0 && n <= (length(h5.buf) - oi.data_off) ÷ oi.dt_size) ||
            error("an empty array says it has ", n, " dimensions, which are not in the file")
        dims = Vector{Int}(undef, n)
        for k in 1:n
            dims[k] = readint(h5.buf, oi.data_off + (k - 1) * oi.dt_size, oi.dt_size)
        end
        return dims
    end
    dims = Vector{Int}(undef, oi.nd)
    for k in 1:oi.nd
        dims[k] = matdim(oi.dims, k, oi.nd)
    end
    return dims
end

# What an on-disk datatype must look like to be read as `T`. Both the class and the width are
# checked: a size-only check reads past the dataset extent and returns garbage.
@inline dtclass(::Type{<:AbstractFloat}) = DT_FLOAT
@inline dtclass(::Type{<:Integer}) = DT_FIXED
@inline dtclass(::Type{<:Complex}) = DT_COMPOUND
@inline dtclass(::Type{MatRef}) = DT_REFERENCE

"The type of the two halves of a complex number, and any other type itself."
@inline half(::Type{T}) where {T} = T
@inline half(::Type{Complex{T}}) where {T} = T

"The bytes an element takes in the file. A mark is an address of 8 bytes there, and an `Int` here."
@inline storedsize(::Type{T}) where {T} = sizeof(T)
@inline storedsize(::Type{MatRef}) = 8

"What an HDF5 datatype class is called, so an error names it rather than numbering it."
function classname(c::Int)
    c == DT_FIXED && return "whole numbers"
    c == DT_FLOAT && return "decimal numbers"
    c == DT_STRING && return "text"
    c == DT_COMPOUND && return "complex numbers"
    c == DT_REFERENCE && return "marks"
    return "a kind this package does not read"
end

function checkdatatype(oi::ObjInfo, ::Type{T}, name::String) where {T}
    want = dtclass(T)
    oi.dt_class == want || error(
        "variable \"", name, "\" holds ", classname(oi.dt_class), ", not ", classname(want),
    )
    oi.dt_size == storedsize(T) ||
        error("variable \"", name, "\" stores ", oi.dt_size, "-byte elements, not ", storedsize(T))
    # Every number this package reads is stored least significant byte first. Reading the
    # other order as this one gives numbers that look real and are not.
    oi.dt_bigendian &&
        error("variable \"", name, "\" stores its numbers most significant byte first")
    if want == DT_COMPOUND
        # The total width alone does not separate a complex double from a pair of 8-byte
        # whole numbers: both are 16 bytes. The halves settle it.
        oi.dt_member_class >= 0 || error(
            "variable \"", name, "\" holds records of named values, not complex numbers",
        )
        R = real(T)
        oi.dt_member_class == dtclass(R) || error(
            "variable \"", name, "\" holds complex numbers whose halves are ",
            classname(oi.dt_member_class), ", not ", classname(dtclass(R)),
        )
        oi.dt_member_size == sizeof(R) || error(
            "variable \"", name, "\" holds complex numbers of ", oi.dt_member_size,
            "-byte halves, not ", sizeof(R),
        )
    end
    if dtclass(half(T)) == DT_FIXED
        oi.dt_signed == (half(T) <: Signed) ||
            error("variable \"", name, "\" has the opposite signedness to ", T)
    end
    # MATLAB stores logical and char as plain integers, so only the attribute separates them
    # from a numeric array of the same width.
    if T === Bool
        oi.int_decode == 1 || error("variable \"", name, "\" is not a MATLAB logical array")
    else
        oi.int_decode == 1 && error("variable \"", name, "\" is a logical array; read it as Bool")
        oi.int_decode == 2 && error("variable \"", name, "\" is a char array; read it as String")
    end
    return nothing
end

# Little-endian element at a byte offset. `sizeof(T)` is a compile-time constant for a
# concrete `T`, so this ladder folds away.
@inline function fromuint(::Type{T}, u::UInt64) where {T}
    sizeof(T) == 8 && return reinterpret(T, u)
    sizeof(T) == 4 && return reinterpret(T, unsafe_trunc(UInt32, u))
    sizeof(T) == 2 && return reinterpret(T, unsafe_trunc(UInt16, u))
    return reinterpret(T, unsafe_trunc(UInt8, u))
end

@inline readelem(::Type{T}, b::Vector{UInt8}, off::Int) where {T} =
    fromuint(T, readuint(b, off, sizeof(T)))

# A MATLAB logical is a byte; any non-zero value is true. Reinterpreting the byte instead
# would produce a `Bool` outside its two valid values.
@inline readelem(::Type{Bool}, b::Vector{UInt8}, off::Int) = !iszero(readuint(b, off, 1))

# An object reference is the address of another object header in the same file.
@inline readelem(::Type{MatRef}, b::Vector{UInt8}, off::Int) = MatRef(readint(b, off, 8))

# A complex dataset is a compound of two members laid out real then imaginary, which is also
# Julia's own layout, but reading the halves explicitly keeps this endian-correct.
@inline function readelem(::Type{Complex{T}}, b::Vector{UInt8}, off::Int) where {T}
    s = sizeof(T)
    return Complex(fromuint(T, readuint(b, off, s)), fromuint(T, readuint(b, off + s, s)))
end

"""
Is a dataset of rank `nd` readable as an array of rank `N`?

A trailing dimension of 1 says nothing about the shape, and the HDF5 C library writes MATLAB's
1xN as 1xNx1. So a rank may be met by dropping trailing ones, and an `Nx1` may be read as a
`Vector`. A leading 1 is a row, which MATLAB means, so it stays.
"""
function rankfits(dims::Vector{Int}, nd::Int, N::Int)
    nd >= N || return false
    for k in (N + 1):nd
        isone(matdim(dims, k, nd)) || return false
    end
    return true
end

# Its own function so `dims` is a plain argument. A local that is assigned in one branch and
# then captured by a closure is boxed, and the box reads infer `Any`, which `--trim=safe`
# rejects — the same shape whether the closure is `ntuple`'s or written by hand.
function emptyarray(::Type{Array{T, N}}, dims::Vector{Int}, name::String) where {T, N}
    n = length(dims)
    # As in `rankfits`, dimensions of 1 past the ones asked for say nothing.
    fits = n >= N
    for k in (N + 1):n
        fits &= isone(dims[k])
    end
    fits || error("empty variable \"", name, "\" has rank ", n, ", not ", N)
    # The dimensions are the stored contents, so nothing else has checked them.
    prod(dims) == 0 || error(
        "variable \"", name, "\" is marked empty, but its dimensions hold ", prod(dims), " elements",
    )
    return Array{T, N}(undef, ntuple(k -> dims[k], Val(N)))
end

"""
Check the MATLAB class of an empty array against `T`. Its stored numbers are its dimensions, so
the class is the only thing that says what it is an empty array of.
"""
function checkemptyclass(oi::ObjInfo, ::Type{T}, name::String) where {T}
    # A "canonical empty" is the `[]` MATLAB shares between the unset items of cells.
    (oi.mclass == matlab_class(real(T)) || oi.mclass == "canonical empty") ||
        error("empty variable \"", name, "\" is a MATLAB ", oi.mclass, ", not ", matlab_class(real(T)))
    return nothing
end
function checkemptyclass(oi::ObjInfo, ::Type{MatRef}, name::String)
    (oi.mclass == "cell" || oi.mclass == "struct") ||
        error("empty variable \"", name, "\" is a MATLAB ", oi.mclass, ", not a cell array")
    return nothing
end

"""
    matread(f, name, Array{T,N}) -> Array{T,N}

Read a variable as an array of `T` with `N` dimensions.

You state the type. This function does not guess it. It then checks the file against `T` in
3 ways: the kind of number, the width in bytes, and the sign. If a check fails, it stops with
an error. It does not read the bytes as the wrong type.

`T` can be:

- a number type, such as `Float64` or `Int32`
- `Bool`, for a MATLAB `logical` array
- `Complex{T}`, for a complex array
- `Char`, for text of any shape
- `MatRef`, for a cell array or a field of a struct array

Use the `String` method instead for one row of text.

`name` can be a path, such as `"s/a"`, with a step of digits for one item of a cell or struct
array, such as `"runs/2/a"`. It can also be a [`MatRef`](@ref).

The result matches what MATLAB shows. Nothing is turned around.
"""
function matread(f::MatFile, key, ::Type{Array{T, N}}) where {T, N}
    # An array of structs of your own is read one struct at a time; known while compiling.
    isrecord(T) && return readrecords(f, key, Array{T, N})
    # A cell of plain values, read item by item. The marks themselves are the `MatRef` read.
    (T !== MatRef && iscell(f, key)) && return readcellitems(f, key, Array{T, N})
    return readplain(f, key, Array{T, N})
end

"""
The array read itself, with no cell or struct handling. The number read uses it directly, so a
cell of numbers, read item by item, does not lead back into the array read.
"""
function readplain(f::MatFile, key, ::Type{Array{T, N}}) where {T, N}
    name = keyname(key)
    oi = objinfo(f.h5, address(f, key))
    iszero(oi.mobject) || error("variable \"", name, "\" is a MATLAB object, which is not read")
    oi.msparse < 0 || error("variable \"", name, "\" is sparse, which is not read")
    isgroup(oi) && error(
        "variable \"", name, "\" is a struct, not an array; read one field of it instead",
    )

    if oi.mempty
        checkemptyclass(oi, T, name)
        return emptyarray(Array{T, N}, matsize(f.h5, oi), name)
    end

    rankfits(oi.dims, oi.nd, N) ||
        error("variable \"", name, "\" has rank ", oi.nd, ", not ", N)
    checkdatatype(oi, T, name)
    return readvalues(f, oi, name, Array{T, N})
end

"""
Read the elements of a dataset whose header has already been checked. Split out so that a
class stored as one type and returned as another — `char`, held as code units — can reuse the
layout handling without going through the datatype checks a second time.
"""
function readvalues(f::MatFile, oi::ObjInfo, name::String, ::Type{Array{T, N}}) where {T, N}
    checkstored(f, oi, name, storedsize(T))
    out = Array{T, N}(undef, ntuple(k -> matdim(oi.dims, k, oi.nd), Val(N)))
    return readvalues!(out, f, oi, name)
end

"""
Check that the file can hold the elements a dataset claims, of `sz` bytes each. Call it before
making room for them: the claimed size of a damaged one can be anything.
"""
function checkstored(f::MatFile, oi::ObjInfo, name::String, sz::Int)
    # Callers that skip the class checks, such as the subsystem, still may not read elements
    # at the wrong width: every later step would be reading from the wrong place.
    oi.dt_size == sz || error(
        "variable \"", name, "\" stores ", oi.dt_size, "-byte elements, not ", sz,
    )
    for k in 1:oi.nd
        iszero(oi.dims[k]) && return nothing
    end
    if oi.layout != LAYOUT_CHUNKED
        (oi.layout == LAYOUT_COMPACT || oi.layout == LAYOUT_CONTIGUOUS) ||
            error("variable \"", name, "\" has no readable data layout")
        oi.data_off >= 0 || error("variable \"", name, "\" has no allocated storage")
    end
    # Chunks that were never written take no space, so only memory limits a chunked dataset.
    room = oi.layout == LAYOUT_CHUNKED ? Int(min(Sys.total_memory(), UInt64(typemax(Int)))) : oi.data_size
    n = sz
    for k in 1:oi.nd
        n <= room ÷ oi.dims[k] || error(
            "variable \"", name, "\" is larger than ",
            oi.layout == LAYOUT_CHUNKED ? "this computer's memory" : "the data stored for it",
        )
        n *= oi.dims[k]
    end
    n <= room || error("stored extent is shorter than the dataspace")
    oi.layout == LAYOUT_CHUNKED || n <= length(f.h5.buf) - oi.data_off ||
        error("data extends past the end of the file")
    return nothing
end

"""
Fill `out` with the elements of a dataset, in the order they are stored. `checkstored` must have
passed.

`out` holds one element for each the dataset holds and is filled through linear indexing, so
its own shape is its caller's business: a flat `Vector` is as good as an array of the rank the
file gives.
"""
function readvalues!(out::Array{T}, f::MatFile, oi::ObjInfo, name::String) where {T}
    # Nothing to read, and a writer may give such a dataset no storage at all, as MAT.jl does
    # for an empty cell.
    isempty(out) && return out

    if oi.layout == LAYOUT_CHUNKED
        try
            return readchunked!(out, f.h5, oi)
        catch e
            damaged(e)
        end
    end
    sz = storedsize(T)
    b = f.h5.buf
    off = oi.data_off
    for i in eachindex(out)
        out[i] = readelem(T, b, off + (i - 1) * sz)
    end
    return out
end

"""
True when a dataset holds MATLAB text.

An empty array carries no `MATLAB_int_decode` note, because it holds its dimensions rather
than any characters. Its `MATLAB_class` note still says `char`, so that settles it.
"""
ischararray(oi::ObjInfo) = oi.int_decode == 2 || (oi.mempty && oi.mclass == "char")

"""
Error unless the characters are stored the one way this package reads: as whole numbers with no
sign, least significant byte first. Any other way would give characters that are not the text.
"""
function checktext(oi::ObjInfo, name::String)
    (oi.dt_class == DT_FIXED && !oi.dt_signed) ||
        error("variable \"", name, "\" stores its characters as something other than unsigned numbers")
    oi.dt_bigendian &&
        error("variable \"", name, "\" stores its characters most significant byte first")
    return nothing
end

"""
Does an array of these dimensions hold one row of text? Dimensions of 1 past the second say
nothing: libhdf5 writes MATLAB's 1xN as 1xNx1. Any other makes it several rows.
"""
function isonerow(dims::Vector{Int})
    (length(dims) >= 2 && isone(dims[1])) || return false
    for k in 3:length(dims)
        isone(dims[k]) || return false
    end
    return true
end

"""
    matread(f, name, Array{Char,N}) -> Array{Char,N}

Read MATLAB text of any shape, one item at a time.

MATLAB text with more than one row has no single string form. So you get an array. For one row
of text, use the `String` method instead.

MATLAB keeps text as 16-bit units. Each unit becomes one `Char`. One rare character needs 2
units in MATLAB, and it therefore arrives here as 2 items. The `String` method joins such a
pair correctly.
"""
function matread(f::MatFile, key, ::Type{Array{Char, N}}) where {N}
    name = keyname(key)
    oi = objinfo(f.h5, address(f, key))
    ischararray(oi) || error("variable \"", name, "\" is not a MATLAB char array")
    oi.mempty && return emptyarray(Array{Char, N}, matsize(f.h5, oi), name)
    rankfits(oi.dims, oi.nd, N) ||
        error("variable \"", name, "\" has rank ", oi.nd, ", not ", N)

    checktext(oi, name)
    # The code units are read as the integer they are stored as, then widened one for one.
    if oi.dt_size == 1
        return map(Char, readvalues(f, oi, name, Array{UInt8, N}))
    elseif oi.dt_size == 2
        return map(Char, readvalues(f, oi, name, Array{UInt16, N}))
    end
    return error("variable \"", name, "\" stores ", oi.dt_size, "-byte characters")
end

"""
    matread(f, name, T) -> T

Read a MATLAB scalar as one number.

MATLAB has no scalar. What it shows as one number is a 1x1 array, so this reads the array and
gives you the single value. If the variable holds more than one value it stops with an error;
ask for `Matrix{T}` when you want the array.

The shape is not fixed. MATLAB writes a 1x1, but a file written by another tool may hold the
same one value at another rank, and one value is one value.
"""
function matread(f::MatFile, key, ::Type{T}) where {T <: Number}
    # The rank comes from the file, so the read is reached through a ladder: every branch
    # gives back a T, which is what keeps the whole thing usable in a small compiled program.
    nd = objinfo(f.h5, address(f, key)).nd
    iszero(nd) && return only1(readplain(f, key, Array{T, 0}), key)
    isone(nd) && return only1(readplain(f, key, Vector{T}), key)
    return only1(readplain(f, key, Matrix{T}), key)
end

"The single value of an array that must hold exactly one."
function only1(a::AbstractArray{T}, key) where {T}
    isone(length(a)) || error(
        "variable \"", keyname(key), "\" holds ", length(a),
        " values, not 1; ask for an array type",
    )
    return a[1]
end

"""
    matread(f, name, String) -> String

Read one row of MATLAB text as a `String`.

MATLAB keeps text as 16-bit units. This function joins any pair of units that stands for one
character. Some tools store text as bytes; each byte is then one unit, so `0xe9` is "é".

Text with more than one row has no single string form. This function stops with an error in
that case. It does not join the rows. Use the `Array{Char,N}` method instead.
"""
function matread(f::MatFile, key, ::Type{String})
    name = keyname(key)
    oi = objinfo(f.h5, address(f, key))
    ischararray(oi) || error("variable \"", name, "\" is not a MATLAB char array")
    oi.mempty && return ""

    dims = matsize(f.h5, oi)
    # Only scalars are interpolated here: printing the dimension vector would pull array
    # `show` into the call graph, and it is not statically resolvable.
    isonerow(dims) || error(
        "variable \"", name, "\" is not a 1xN char array; it has rank ", length(dims),
        " and first dimension ", isempty(dims) ? 0 : dims[1],
    )
    checktext(oi, name)
    n = dims[2]
    if oi.dt_size == 1
        checkstored(f, oi, name, 1)
        bytes = readvalues!(Vector{UInt8}(undef, n), f, oi, name)
        return transcode(String, Vector{UInt16}(bytes))
    elseif oi.dt_size == 2
        checkstored(f, oi, name, 2)
        return transcode(String, readvalues!(Vector{UInt16}(undef, n), f, oi, name))
    end
    return error("variable \"", name, "\" stores ", oi.dt_size, "-byte characters")
end
