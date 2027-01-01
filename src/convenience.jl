# The short way to read a file, for ordinary Julia code.
#
# These functions work out the type from the file and return whatever they find. That means
# their return type is not fixed, so they cannot be used inside a small compiled program. The
# rest of the package can: a program that never calls these functions does not carry them, and
# the build discards them.
#
# Everything here is built on the typed reads. It adds no new parsing.

"""
The Julia element type for a MATLAB type name. Used for an empty array, whose stored bytes
are its dimensions rather than its contents, so the datatype in the file says nothing about
the type of the array. MATLAB makes an empty array `double` unless it says otherwise.
"""
function classelementtype(c::MatClass)
    c == MAT_SINGLE && return Float32
    c == MAT_INT8 && return Int8
    c == MAT_INT16 && return Int16
    c == MAT_INT32 && return Int32
    c == MAT_INT64 && return Int64
    c == MAT_UINT8 && return UInt8
    c == MAT_UINT16 && return UInt16
    c == MAT_UINT32 && return UInt32
    c == MAT_UINT64 && return UInt64
    c == MAT_LOGICAL && return Bool
    c == MAT_CHAR && return Char
    return Float64
end

"The Julia type of a number as HDF5 describes it, or `Nothing` for anything else."
function numbertype(class::Int, size::Int, signed::Bool)
    if class == DT_FLOAT
        size == 8 && return Float64
        size == 4 && return Float32
    elseif class == DT_FIXED
        size == 1 && return signed ? Int8 : UInt8
        size == 2 && return signed ? Int16 : UInt16
        size == 4 && return signed ? Int32 : UInt32
        size == 8 && return signed ? Int64 : UInt64
    end
    return Nothing
end

"Work out the Julia element type of a dataset from the notes beside it."
function elementtype(oi::ObjInfo, name::String)
    oi.int_decode == 1 && return Bool
    plain = numbertype(oi.dt_class, oi.dt_size, oi.dt_signed)
    plain === Nothing || return plain
    if oi.dt_class == DT_COMPOUND
        half = numbertype(oi.dt_member_class, oi.dt_member_size, oi.dt_signed)
        half === Nothing || return Complex{half}
    elseif oi.dt_class == DT_REFERENCE
        return MatRef
    end
    return error(
        "variable \"", name, "\" has an HDF5 datatype this package does not read: class ",
        oi.dt_class, ", ", oi.dt_size, " bytes"
    )
end

"""
Read a MATLAB table as a named tuple of columns, taking the column names and the type of
every column from the file.

The type of the result is therefore not fixed, which is why this sits beside the other short
reads. A named tuple of vectors is a column table, so anything that reads the Tables.jl
interface takes it as it is.
"""
function readtable(f::MatFile, oi::ObjInfo, above::Vector{Int})
    varnames = vec(matread(f, MatRef(objectproperty(f, oi, "varnames")), Matrix{MatRef}))
    data = vec(matread(f, MatRef(objectproperty(f, oi, "data")), Matrix{MatRef}))
    length(varnames) == length(data) ||
        error("this MATLAB table has ", length(varnames), " column names for ", length(data), " columns")
    names = ntuple(i -> Symbol(matread(f, varnames[i], String)), length(varnames))
    columns = ntuple(i -> tablecolumn(readany(f, data[i], above)), length(data))
    return NamedTuple{names}(columns)
end

# A table variable has one row for each row of the table. Most have one column, which is a
# vector here; one that is itself a matrix stays one. Text of one row comes back as a `String`.
tablecolumn(a::AbstractArray) = ndims(a) == 2 && isone(size(a, 2)) ? vec(a) : a
tablecolumn(s::String) = [s]
tablecolumn(x) = x

# The number of dimensions comes from the file, so the typed read is reached through a ladder.
function readrank(f::MatFile, key, ::Type{T}, n::Int) where {T}
    iszero(n) && return matread(f, key, Array{T, 0})
    n == 1 && return matread(f, key, Array{T, 1})
    n == 2 && return matread(f, key, Array{T, 2})
    n == 3 && return matread(f, key, Array{T, 3})
    n == 4 && return matread(f, key, Array{T, 4})
    n == 5 && return matread(f, key, Array{T, 5})
    n == 6 && return matread(f, key, Array{T, 6})
    n == 7 && return matread(f, key, Array{T, 7})
    # Higher ranks are compiled only when a file has one.
    return matread(f, key, Array{T, n})
end

"""
    matread(f, name)

Read a variable and give back whatever it holds. This works out the type from the file.

```julia
f = matopen("results.mat")
A = matread(f, "A")          # a Matrix{Float64}
s = matread(f, "s")          # an OrderedDict, for a struct
```

The result type is not fixed, so **this cannot be used inside a small compiled program**. Give
the type instead when you need that: `matread(f, "A", Matrix{Float64})`.

What you get:

| in the file | you get |
|---|---|
| a number array | an `Array` of the matching type |
| `logical` | an `Array{Bool}` |
| text of one row | a `String` |
| text of any other shape | an `Array{Char}` |
| a cell array | an `Array{Any}`, with each item read |
| a struct | an `OrderedDict{String,Any}` |
| an empty struct array | an empty `Array{OrderedDict{String,Any}}` |
| an object | an `OrderedDict{String,Any}` of its properties |
| `datetime` | an `Array{DateTime}` |
| `string`, `categorical` | an `Array{String}` |
| `table` | a `NamedTuple` of columns |

A value that contains itself, as two objects that hold each other do, stops with an error. Read
its parts by path instead.
"""
matread(f::MatFile, key) = readany(f, key, Int[])

"Read a value whose place is inside the values at the addresses `above`."
function readany(f::MatFile, key, above::Vector{Int})
    addr = address(f, key)
    name = keyname(key)
    addr in above && error("\"", name, "\" contains itself, so it cannot be read whole")
    push!(above, addr)
    try
        return readany(f, key, objinfo(f.h5, addr), name, above)
    finally
        pop!(above)
    end
end

function readany(f::MatFile, key, oi::ObjInfo, name::String, above::Vector{Int})

    # An object and a struct both read as a set of named values, except for the MATLAB types
    # this package knows a rule for.
    if isobjectref(f, oi)
        class = matobjectclass(f, key)
        if class == DATETIME_CLASS
            data = objinfo(f.h5, objectproperty(f, oi, "data"))
            return readrank(f, key, DateTime, data.nd)
        elseif class == STRING_CLASS
            # A string keeps its own rank in the block it stores, not in the dataset.
            raw = matread(f, MatRef(objectproperty(f, oi, "any")), Matrix{UInt64})
            return readrank(f, key, String, length(raw) >= 2 ? Int(raw[2]) : 2)
        elseif class == CATEGORICAL_CLASS
            codes = objinfo(f.h5, objectproperty(f, oi, "codes"))
            return readrank(f, key, String, codes.nd)
        elseif class == TABLE_CLASS
            return readtable(f, oi, above)
        end
        out = OrderedDict{String, Any}()
        for prop in objectkeys(f, oi)
            out[prop] = readany(f, MatRef(objectproperty(f, oi, prop)), above)
        end
        return out
    end
    if isgroup(oi)
        oi.msparse < 0 || error("variable \"", name, "\" is sparse, which is not read")
        out = OrderedDict{String, Any}()
        names, addrs = orderedentries(f.h5, oi)
        for i in eachindex(names)
            out[names[i]] = readany(f, MatRef(addrs[i]), above)
        end
        return out
    end

    # An empty array stores its dimensions in place of its contents, so both the rank and the
    # element type come from elsewhere: the stored list, and the MATLAB type name.
    if oi.mempty
        dims = matsize(f.h5, oi)
        # A struct with no fields is stored as an empty 1x1, which has no elements to read.
        (classof(oi.mclass) == MAT_STRUCT && prod(dims) == 1) && return OrderedDict{String, Any}()
        # An empty cell holds no items, so it has no element type to read; it is an `Array{Any}`
        # as any other cell is.
        class = classof(oi.mclass)
        # A "canonical empty" is the `[]` MATLAB shares between the unset items of cells.
        (class == MAT_UNSUPPORTED && oi.mclass != "canonical empty") && error(
            "variable \"", name, "\" is an empty array of the MATLAB class \"", oi.mclass, "\", which is not read",
        )
        prod(dims) == 0 || error("variable \"", name, "\" is marked empty, but its dimensions are not")
        class == MAT_CELL && return Array{Any}(undef, dims...)
        class == MAT_STRUCT && return Array{OrderedDict{String, Any}}(undef, dims...)
        (class == MAT_CHAR && length(dims) == 2 && dims[1] <= 1 && iszero(dims[2])) && return ""
        return readrank(f, key, classelementtype(classof(oi.mclass)), length(dims))
    end

    # Text of one row is a string; any other shape is an array of characters.
    if oi.int_decode == 2
        dims = matsize(f.h5, oi)
        isonerow(dims) && return matread(f, key, String)
        return readrank(f, key, Char, oi.nd)
    end

    values = readrank(f, key, elementtype(oi, name), oi.nd)
    # A cell array holds marks; follow each one so the caller sees the values.
    eltype(values) === MatRef || return values
    out = Array{Any}(undef, size(values))
    return map!(r -> readany(f, r, above), out, values)
end

"""
    matread(path) -> OrderedDict{String,Any}

Open a file and read every variable in it.

```julia
d = matread("results.mat")
d["A"]
```

The result type is not fixed, so **this cannot be used inside a small compiled program**.

The two names MATLAB uses for itself, `#refs#` and `#subsystem#`, are left out.
"""
function matread(path::String)
    f = matopen(path)
    out = OrderedDict{String, Any}()
    for name in keys(f)
        out[name] = matread(f, name)
    end
    return out
end
