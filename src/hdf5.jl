# The subset of HDF5 that MATLAB's v7.3 writer emits, plus the subset this package's own
# writer emits.
#
# MATLAB writes superblock version 0, version-1 object headers and old-style groups (a local
# heap of names indexed by a version-1 B-tree). HDF5.jl, MAT.jl and `matwrite` here write
# superblock version 2, version-2 object headers and groups made of link messages, which the
# first two move into a fractal heap past 8 members (see dense.jl). Both are read.
#
# Everything is written to stay statically resolvable under `juliac --trim=safe`: concrete
# field types, no closures over loop-mutated locals, no runtime-constructed types.

const H5SIG = (0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a)
const OHDR_SIG = (0x4f, 0x48, 0x44, 0x52)   # "OHDR", a version-2 object header
const OCHK_SIG = (0x4f, 0x43, 0x48, 0x4b)   # "OCHK", its continuation block

"Highest dataspace rank this reader accepts, which is the highest HDF5 allows."
const MAXRANK = 32

# Addresses are carried as `Int`; -1 means absent or undefined.
struct H5File
    buf::Vector{UInt8}
    sb::Int        # 0-based file offset of the superblock signature
    osize::Int     # size of offsets, in bytes
    lsize::Int     # size of lengths, in bytes
    baseaddr::Int  # every address stored in the file is relative to this
    root::Int      # root group object header address
end

# Layout class of a dataset's raw data, as HDF5 numbers them.
const LAYOUT_NONE = -1
const LAYOUT_COMPACT = 0
const LAYOUT_CONTIGUOUS = 1
const LAYOUT_CHUNKED = 2

# Datatype class, as HDF5 numbers them.
const DT_FIXED = 0
const DT_FLOAT = 1
const DT_STRING = 3
const DT_COMPOUND = 6
const DT_REFERENCE = 7

# Filter identifiers, as HDF5 registers them.
const FILTER_DEFLATE = 1
const FILTER_SHUFFLE = 2

"Most filters a pipeline may hold here. MATLAB writes at most shuffle followed by deflate."
const MAXFILTERS = 4

"A group entry: a name and the address of the object header it points at."
const Link = Tuple{String, Int}

"""
    MatRef

A mark that points to another item in the same file.

Think of a numbered ticket from a cloakroom. The ticket is not the coat. You hand it back to
get the coat.

A MATLAB cell array holds one mark for each item. So does each field of a struct array. The
items can have different types, so no single type covers them all.

Give a mark to [`matread`](@ref), [`matclass`](@ref) or [`matsize`](@ref), in the place where
you would give a variable name. You then state the type of that one item.
"""
struct MatRef
    addr::Int
end

# The object-header fields a read needs. A fixed layout keeps inference concrete.
#
# The filter pipeline is a fixed-size tuple rather than a vector of filter objects: a
# container whose length or element type comes from the file cannot be dispatched on
# statically, which is precisely what `--trim=safe` rejects.
struct ObjInfo
    stab_btree::Int
    stab_heap::Int
    links::Vector{Link}  # from link messages; a compact group carries its entries here
    # A link-info message marks a group whether or not it holds any links, which is the only
    # thing that says an empty compact group is a group.
    linkinfo::Bool
    # Where the links are when a group has too many to carry them itself; -1 otherwise.
    link_heap::Int
    link_btree::Int
    layout::Int
    data_off::Int    # 0-based file offset of the raw data, -1 if unallocated
    data_size::Int   # bytes
    nd::Int
    dims::Vector{Int}
    dt_class::Int
    dt_size::Int     # bytes per element
    dt_signed::Bool  # of a whole number, or of the halves of a complex one
    dt_bigendian::Bool
    # The two halves of a complex number, which a compound datatype describes. -1 and 0
    # when the datatype is not compound, or when its members were not read.
    dt_member_class::Int
    dt_member_size::Int
    fill_nonzero::Bool   # elements never written read as something other than zero
    # Chunked storage. `chunk_ndl` counts the dimensions as stored, which is the dataspace
    # rank plus one: HDF5 appends the element size as a trailing chunk dimension.
    chunk_btree::Int
    chunk_ndl::Int
    chunk_dims::Vector{Int}
    nfilters::Int
    filter_ids::NTuple{MAXFILTERS, Int}
    filter_cd1::NTuple{MAXFILTERS, Int}  # first client value; shuffle's is its element size
    # The MATLAB_* attributes. They carry everything HDF5 itself does not say: which MATLAB
    # class the bytes represent, and whether the dataset stands in for an empty array.
    mclass::String       # "" when absent, so this is not a MATLAB-written dataset
    int_decode::Int      # 1 logical, 2 char; 0 when absent
    mempty::Bool         # the data holds the array's dimensions, not its elements
    msparse::Int         # row count of a sparse array, -1 when absent
    mobject::Int         # 1 function handle, 2 old-style object, 3 opaque; 0 when absent
    # The names of a struct's fields in MATLAB's order: file offset and count, or -1 and 0.
    fields_off::Int
    nfields::Int
end

# Mutable twin of ObjInfo, filled while scanning messages. Both object header versions share
# `handle_message!`, so the two differ only in how they frame their messages.
mutable struct ObjAcc
    stab_btree::Int
    stab_heap::Int
    links::Vector{Link}
    linkinfo::Bool
    link_heap::Int
    link_btree::Int
    layout::Int
    data_off::Int
    data_size::Int
    nd::Int
    dims::Vector{Int}
    dt_class::Int
    dt_size::Int
    dt_signed::Bool
    dt_bigendian::Bool
    dt_member_class::Int
    dt_member_size::Int
    fill_nonzero::Bool
    chunk_btree::Int
    chunk_ndl::Int
    chunk_dims::Vector{Int}
    nfilters::Int
    filter_ids::NTuple{MAXFILTERS, Int}
    filter_cd1::NTuple{MAXFILTERS, Int}
    mclass::String
    int_decode::Int
    mempty::Bool
    msparse::Int
    mobject::Int
    fields_off::Int
    nfields::Int
    blocks::Vector{Int}   # (start, length) pairs of message blocks still to scan
end

ObjAcc() = ObjAcc(
    -1, -1, Link[], false, -1, -1, LAYOUT_NONE, -1, 0, 0, Int[],
    -1, 0, false, false, -1, 0, false, -1, 0, Int[],
    0, (0, 0, 0, 0), (0, 0, 0, 0), "", 0, false, -1, 0, -1, 0, Int[],
)

function ObjInfo(a::ObjAcc)
    # A contiguous extent comes from dataspace times datatype: the layout message's stored
    # size counts elements in versions 1 and 2 but bytes in version 3.
    data_size = a.data_size
    if a.layout == LAYOUT_CONTIGUOUS
        n = 1
        for k in 1:a.nd
            n *= a.dims[k]
        end
        data_size = n * a.dt_size
    end
    return ObjInfo(
        a.stab_btree, a.stab_heap, a.links, a.linkinfo,
        a.link_heap, a.link_btree, a.layout, a.data_off, data_size,
        a.nd, a.dims,
        a.dt_class, a.dt_size, a.dt_signed, a.dt_bigendian,
        a.dt_member_class, a.dt_member_size, a.fill_nonzero,
        a.chunk_btree, a.chunk_ndl, a.chunk_dims, a.nfilters, a.filter_ids, a.filter_cd1,
        a.mclass, a.int_decode, a.mempty, a.msparse, a.mobject,
        a.fields_off, a.nfields,
    )
end

@inline function readuint(buf::Vector{UInt8}, off::Int, n::Int)::UInt64
    v = UInt64(0)
    for i in 0:(n - 1)
        v |= UInt64(buf[off + i + 1]) << (8 * i)
    end
    return v
end

"""
A size, count or offset. One too large for an `Int` is larger than any file, so it can only
come from damage.
"""
@inline function readint(buf::Vector{UInt8}, off::Int, n::Int)::Int
    v = readuint(buf, off, n)
    v <= typemax(Int) || error("this file is damaged: it holds an impossible size")
    return v % Int
end

"""
Called from a `catch` around code that follows addresses and sizes given by the file. One that
leads outside the file is damage, and is reported as such; the original error stays attached.
"""
function damaged(@nospecialize(e))
    e isa Union{BoundsError, InexactError, DecodingError} || rethrow()
    return error("this file is damaged: part of it does not hold what it should")
end

# All-ones is HDF5's undefined address.
@inline function readaddr(buf::Vector{UInt8}, off::Int, n::Int)::Int
    v = readuint(buf, off, n)
    mask = n >= 8 ? typemax(UInt64) : (UInt64(1) << (8 * n)) - UInt64(1)
    v == mask && return -1
    v <= typemax(Int) || error("this file is damaged: it holds an impossible address")
    return v % Int
end

@inline function sigat(buf::Vector{UInt8}, off::Int, sig::NTuple{4, UInt8})
    off + 4 <= length(buf) || return false
    for i in 1:4
        buf[off + i] == sig[i] || return false
    end
    return true
end

"""
The bytes of a file. They are mapped, so only the parts a read needs are loaded. Windows lets no one
replace or delete a file while it is mapped, and a mapping lasts until garbage collection, so there
the whole file is loaded instead.
"""
function filebytes(path::String)
    io = open(path, "r")
    try
        return Sys.iswindows() ? read(io) : Mmap.mmap(io, Vector{UInt8})
    finally
        close(io)
    end
end

function open_h5(path::String)
    buf = filebytes(path)
    # The signature sits at a power-of-two multiple of 512. MATLAB uses 512: a user block
    # holding the "MATLAB 7.3 MAT-file" banner precedes the superblock.
    sb = -1
    probe = 0
    while probe + 8 <= length(buf)
        ok = true
        for i in 1:8
            if buf[probe + i] != H5SIG[i]
                ok = false
                break
            end
        end
        if ok
            sb = probe
            break
        end
        probe = iszero(probe) ? 512 : probe * 2
    end
    if sb < 0
        isempty(buf) && error("this file is empty")
        # "MATL", the start of the banner. A file of version 7.3 has it too, and then HDF5.
        sigat(buf, 0, (0x4d, 0x41, 0x54, 0x4c)) && error(
            "this is a MAT file of a version before 7.3, or a damaged one; ",
            "in MATLAB, save it again with the option -v7.3",
        )
        error("no HDF5 superblock signature found")
    end

    version = Int(buf[sb + 9])
    if iszero(version)
        osize = Int(buf[sb + 14])
        lsize = Int(buf[sb + 15])
        p = sb + 24                   # past prefix, K values and consistency flags
        baseaddr = readint(buf, p, osize)
        checklength(buf, readaddr(buf, p + 2 * osize, osize))
        # base, free-space, end-of-file and driver-info addresses, then the root symbol
        # table entry, whose object header address follows its link-name offset.
        root = readaddr(buf, p + 4 * osize + osize, osize)
        return H5File(buf, sb, osize, lsize, baseaddr, root)
    elseif version == 2 || version == 3
        osize = Int(buf[sb + 10])
        lsize = Int(buf[sb + 11])
        p = sb + 12                   # past signature, version, sizes and consistency flags
        checkblock(buf, sb, p + 4 * osize, "the superblock")
        baseaddr = readint(buf, p, osize)
        # base address, superblock extension, end of file, then the root object header.
        root = readaddr(buf, p + 3 * osize, osize)
        # libhdf5 works from where the superblock actually is. A stored base that says
        # otherwise means the file has been moved or cut, and every address would be wrong.
        baseaddr == sb || error(
            "the superblock sits at ", sb, " but the file says its base address is ", baseaddr,
        )
        checklength(buf, readaddr(buf, p + 2 * osize, osize))
        return H5File(buf, sb, osize, lsize, baseaddr, root)
    end
    return error("unsupported superblock version ", version)
end

@inline"""
Error when the file is shorter than its superblock says, so that a cut file is called one
wherever the cut is. `stop` is the end-of-file address, which counts from the start of the file.
"""
function checklength(buf::Vector{UInt8}, stop::Int)
    stop <= length(buf) || error(
        "this file is cut short: it holds ", length(buf), " of its ", stop, " bytes",
    )
    return nothing
end

@inline foff(f::H5File, addr::Int) = f.baseaddr + addr

"Set element `i` of a 4-tuple. An explicit ladder keeps the result's type a literal."
@inline function settuple4(t::NTuple{4, Int}, i::Int, v::Int)
    i == 1 && return (v, t[2], t[3], t[4])
    i == 2 && return (t[1], v, t[3], t[4])
    i == 3 && return (t[1], t[2], v, t[4])
    return (t[1], t[2], t[3], v)
end

"The `n` dimensions listed at `off`, of `width` bytes each."
readdims(buf::Vector{UInt8}, off::Int, n::Int, width::Int) =
    Int[readint(buf, off + (k - 1) * width, width) for k in 1:n]

"MATLAB dimension `k`, recovered from the reversed dimensions HDF5 stores."
@inline function matdim(dims::Vector{Int}, k::Int, nd::Int)::Int
    return k <= nd ? dims[nd - k + 1] : 1
end

"Bytes `[off+1, off+n]` as a string, without the trailing NULs a fixed-length string pads with."
function cstring(buf::Vector{UInt8}, off::Int, n::Int)
    e = off + n
    while e > off && iszero(buf[e])
        e -= 1
    end
    return String(buf[(off + 1):e])
end

"""
Locate the parts of an attribute message: its name, its element size, and the file offsets of its
data and of its dataspace. Version 1 pads the name, datatype and dataspace blocks out to a
multiple of 8 bytes; versions 2 and 3 pad nothing, and version 3 inserts a character-set byte.
"""
function attrinfo(buf::Vector{UInt8}, d::Int)
    av = Int(buf[d + 1])
    namesize = readint(buf, d + 2, 2)
    dtsize = readint(buf, d + 4, 2)
    dssize = readint(buf, d + 6, 2)
    p = d + 8
    av == 3 && (p += 1)
    name = cstring(buf, p, namesize)
    if av == 1
        p += 8 * cld(namesize, 8)
        dtoff = p
        p += 8 * cld(dtsize, 8)
        dsoff = p
        p += 8 * cld(dssize, 8)
    else
        p += namesize
        dtoff = p
        p += dtsize
        dsoff = p
        p += dssize
    end
    asize = readint(buf, dtoff + 4, 4)
    return name, asize, p, dsoff
end

"""
Read one link message, which is how a compact group names its members. Only hard links are
followed; a soft or external link holds a path instead of an address, and gets address -1, as it
has in an old-style group.
"""
function readlink(f::H5File, d::Int)
    buf = f.buf
    p = d + 1                         # past the version byte
    flags = buf[d + 2]
    p += 1
    linktype = 0
    if !iszero(flags & 0x08)
        linktype = Int(buf[p + 1])
        p += 1
    end
    !iszero(flags & 0x04) && (p += 8)             # creation order
    !iszero(flags & 0x10) && (p += 1)             # name character set
    lensize = 1 << (flags & 0x03)
    namelen = readint(buf, p, lensize)
    p += lensize
    name = String(buf[(p + 1):(p + namelen)])
    p += namelen
    iszero(linktype) || return (name, -1)
    return (name, readaddr(buf, p, f.osize))
end

"True when any of the `n` bytes at `off` is not zero."
function anynonzero(buf::Vector{UInt8}, off::Int, n::Int)
    for i in 1:n
        iszero(buf[off + i]) || return true
    end
    return false
end

"""
Read what the halves of a complex number are from the compound datatype at `d`. A complex number
is 2 numbers of one type, the real one first, whose names start with "r" and "i": MATLAB writes
`real` and `imag`, and HDF5.jl `r` and `i`. Any other compound is a record of values that mean
something else, and leaves the member class unset.
"""
function readhalves!(a::ObjAcc, buf::Vector{UInt8}, d::Int)
    a.dt_bigendian = false
    readint(buf, d + 1, 2) == 2 || return nothing
    cv = Int(buf[d + 1] >> 4)
    # A member is a name, its place in the compound, then its own datatype message. Versions 1
    # and 2 pad the name to 8 bytes and store the place in 4; version 1, which MATLAB writes, has
    # 28 bytes of shape after it. Versions from 3 on pad nothing, and store the place in as few
    # bytes as the size of the compound needs.
    width = cv < 3 ? 4 : countwidth(a.dt_size)
    p = d + 8
    first = -1
    for (k, initial) in ((0, 0x72), (1, 0x69))
        buf[p + 1] == initial || return nothing
        n = 1
        while !iszero(buf[p + n + 1])
            n += 1
        end
        p += cv < 3 ? 8 * div(n + 8, 8) : n + 1
        place = readint(buf, p, width)
        m = p + width + (cv == 1 ? 28 : 0)
        class = Int(buf[m + 1] & 0x0f)
        size = readint(buf, m + 4, 4)
        (a.dt_size == 2 * size && place == k * size) || return nothing
        # The message of a whole number takes 12 bytes, that of a decimal one 20.
        len = class == DT_FIXED ? 12 : class == DT_FLOAT ? 20 : return nothing
        if iszero(k)
            first = m
        else
            for i in 1:len
                buf[first + i] == buf[m + i] || return nothing
            end
            a.dt_member_class = class
            a.dt_member_size = size
            a.dt_bigendian = !iszero(buf[m + 2] & 0x01)
            a.dt_signed = !iszero((buf[m + 2] >> 3) & 0x01)
        end
        p = m + len
    end
    return nothing
end

"Decode one attribute message. Only the notes MATLAB writes mean anything here."
function handle_attribute!(a::ObjAcc, f::H5File, d::Int)
    buf = f.buf
    aname, asize, adata, aspace = attrinfo(buf, d)
    if aname == "MATLAB_class"
        a.mclass = cstring(buf, adata, asize)
    elseif aname == "MATLAB_int_decode"
        a.int_decode = readint(buf, adata, asize)
    elseif aname == "MATLAB_empty"
        a.mempty = !iszero(readuint(buf, adata, asize))
    elseif aname == "MATLAB_sparse"
        a.msparse = readint(buf, adata, asize)
    elseif aname == "MATLAB_object_decode"
        a.mobject = readint(buf, adata, asize)
    elseif aname == "MATLAB_fields"
        # A list, so its dataspace has one dimension, after 8 bytes or, in version 2, 4.
        a.fields_off = adata
        a.nfields = readint(buf, aspace + (isone(buf[aspace + 1]) ? 8 : 4), f.lsize)
    end
    return nothing
end

"Decode one object-header message into `a`. Shared by both object header versions."
function handle_message!(a::ObjAcc, f::H5File, mtype::Int, d::Int)
    buf = f.buf
    if mtype == 1                        # dataspace
        v = Int(buf[d + 1])
        (v == 1 || v == 2) || error("unsupported dataspace version ", v)
        a.nd = Int(buf[d + 2])
        a.nd <= MAXRANK || error("dataspace rank above $MAXRANK is not supported")
        # Version 1 has one reserved byte and four more after the flags; version 2 replaces
        # all five with a single type byte, so the dimension list starts four bytes earlier.
        q = d + (v == 1 ? 8 : 4)
        a.dims = readdims(buf, q, a.nd, f.lsize)
    elseif mtype == 3                    # datatype
        # Byte 0 packs version in the high nibble and class in the low nibble.
        a.dt_class = Int(buf[d + 1] & 0x0f)
        a.dt_signed = !iszero((buf[d + 2] >> 3) & 0x01)
        a.dt_size = readint(buf, d + 4, 4)
        # Bit 0 of the class bit field is the byte order of a number.
        a.dt_bigendian = !iszero(buf[d + 2] & 0x01)
        a.dt_class == DT_COMPOUND && readhalves!(a, buf, d)
    elseif mtype == 2                    # link info
        a.linkinfo = true
        p = d + 2 + (iszero(buf[d + 2] & 0x01) ? 0 : 8)   # past the highest creation index
        a.link_heap = readaddr(buf, p, f.osize)
        a.link_btree = readaddr(buf, p + f.osize, f.osize)
    elseif mtype == 4                    # fill value, old form: a size, then the value
        a.fill_nonzero = anynonzero(buf, d + 4, readint(buf, d, 4))
    elseif mtype == 5                    # fill value
        # Version 3 packs into flags what versions 1 and 2 keep in a byte each.
        v3 = buf[d + 1] == 0x03
        defined = v3 ? !iszero(buf[d + 2] & 0x20) : !iszero(buf[d + 4])
        q = d + (v3 ? 2 : 4)
        a.fill_nonzero = defined && anynonzero(buf, q + 4, readint(buf, q, 4))
    elseif mtype == 6                    # link
        push!(a.links, readlink(f, d))
    elseif mtype == 8                    # data layout
        v = Int(buf[d + 1])
        if v == 3 || v == 4
            a.layout = Int(buf[d + 2])
            if a.layout == LAYOUT_COMPACT
                a.data_size = readint(buf, d + 2, 2)
                a.data_off = d + 4
            elseif a.layout == LAYOUT_CONTIGUOUS
                addr = readaddr(buf, d + 2, f.osize)
                a.data_off = addr < 0 ? -1 : foff(f, addr)
            elseif a.layout == LAYOUT_CHUNKED
                # Version 4 lays chunked storage out differently: flags, then a width for
                # the dimensions, then an indexing type. Only versions 1 to 3 are read.
                v == 3 || error("data layout version ", v, " chunked storage is not read")
                # Dimensionality, then the B-tree root, then that many 4-byte chunk
                # dimensions. The trailing one is the element size, not an extent.
                a.chunk_ndl = Int(buf[d + 3])
                a.chunk_ndl <= MAXRANK + 1 ||
                    error("chunk dimensionality above $(MAXRANK + 1) is not supported")
                a.chunk_btree = readaddr(buf, d + 3, f.osize)
                q = d + 3 + f.osize
                a.chunk_dims = readdims(buf, q, a.chunk_ndl, 4)
            end
        elseif v == 1 || v == 2
            ndl = Int(buf[d + 2])
            a.layout = Int(buf[d + 3])
            q = d + 8
            if a.layout != LAYOUT_COMPACT
                addr = readaddr(buf, q, f.osize)
                a.data_off = addr < 0 ? -1 : foff(f, addr)
                q += f.osize
            end
            q += ndl * 4                 # dimension sizes, in elements
            if a.layout == LAYOUT_COMPACT
                a.data_size = readint(buf, q, 4)
                a.data_off = q + 4
            end
        else
            error("unsupported data layout version ", v)
        end
    elseif mtype == 11                   # filter pipeline
        fv = Int(buf[d + 1])
        a.nfilters = Int(buf[d + 2])
        a.nfilters <= MAXFILTERS || error("more than $MAXFILTERS filters is not supported")
        # Version 1 pads the reserved header and every name and client-data block out to a
        # multiple of 8 bytes; version 2 pads nothing.
        q = fv == 1 ? d + 8 : d + 2
        ids = (0, 0, 0, 0)
        cd1 = (0, 0, 0, 0)
        for i in 1:(a.nfilters)
            fid = readint(buf, q, 2)
            # Version 2 omits the name-length field for the registered filters.
            named = fv == 1 || fid >= 256
            hdrlen = named ? 8 : 6
            namelen = named ? readint(buf, q + 2, 2) : 0
            nclient = readint(buf, q + hdrlen - 2, 2)
            r = q + hdrlen + (fv == 1 ? 8 * cld(namelen, 8) : namelen)
            ids = settuple4(ids, i, fid)
            cd1 = settuple4(cd1, i, nclient >= 1 ? readint(buf, r, 4) : 0)
            r += 4 * nclient
            fv == 1 && !iseven(nclient) && (r += 4)   # pad the block to 8 bytes
            q = r
        end
        a.filter_ids = ids
        a.filter_cd1 = cd1
    elseif mtype == 12                   # attribute
        handle_attribute!(a, f, d)
    elseif mtype == 16                   # object header continuation
        addr = readaddr(buf, d, f.osize)
        len = readint(buf, d + f.osize, f.lsize)
        if addr >= 0
            push!(a.blocks, foff(f, addr))
            push!(a.blocks, len)
        end
    elseif mtype == 17                   # symbol table
        a.stab_btree = readaddr(buf, d, f.osize)
        a.stab_heap = readaddr(buf, d + f.osize, f.osize)
    elseif mtype == 21                   # attribute info: past 8, they are kept outside
        p = d + 2 + (iszero(buf[d + 2] & 0x01) ? 0 : 2)   # past the highest creation index
        heap = readaddr(buf, p, f.osize)
        heap >= 0 && denseattributes!(a, f, heap, readaddr(buf, p + f.osize, f.osize))
    end
    return nothing
end

"Version-1 object header: a fixed 12-byte prefix, then messages on 8-byte boundaries."
function scan_v1!(a::ObjAcc, f::H5File, o::Int)
    buf = f.buf
    nmsg = readint(buf, o + 2, 2)
    push!(a.blocks, o + 16)
    push!(a.blocks, readint(buf, o + 8, 4))
    seen = 0
    bi = 1
    while bi <= length(a.blocks) && seen < nmsg
        p = a.blocks[bi]
        stop = p + a.blocks[bi + 1]
        bi += 2
        while p + 8 <= stop && seen < nmsg
            mtype = readint(buf, p, 2)
            msize = readint(buf, p + 2, 2)
            d = p + 8
            seen += 1
            # Bit 1 of the flags says the body is a pointer to a message held elsewhere, not
            # the message. Reading it as the message would decode the pointer as data.
            iszero(buf[p + 5] & 0x02) ||
                error("this file shares an object header message, which is not read")
            handle_message!(a, f, mtype, d)
            p = d + msize
        end
    end
    return nothing
end

"""
Check the running total that closes a version-2 block.

Every version-2 structure ends with a checksum over its own bytes. Checking it turns a
damaged file into an error here rather than into values that look real.
"""
function checkblock(buf::Vector{UInt8}, start::Int, stop::Int, what::String)
    (start >= 0 && stop >= start && stop + 4 <= length(buf)) ||
        error(what, " runs past the end of the file")
    want = readuint(buf, stop, 4)
    got = checksum(buf, start, stop - start)
    got == want || error(what, " is damaged: its running total does not match its bytes")
    return nothing
end

"""
Version-2 object header: a signed block whose size is declared up front, holding messages
with a one-byte type and a flags byte. Continuation blocks repeat the shape behind an "OCHK"
signature, and each block ends with a checksum over the block.
"""
function scan_v2!(a::ObjAcc, f::H5File, o::Int)
    buf = f.buf
    flags = buf[o + 6]
    p = o + 6                         # past "OHDR", version and flags
    !iszero(flags & 0x20) && (p += 16)            # access, modification, change, birth times
    !iszero(flags & 0x10) && (p += 4)             # maximum compact and minimum dense counts
    sizesize = 1 << (flags & 0x03)
    chunklen = readint(buf, p, sizesize)
    p += sizesize
    ordered = !iszero(flags & 0x04)
    push!(a.blocks, p)
    push!(a.blocks, chunklen)
    bi = 1
    while bi <= length(a.blocks)
        checkvisits(bi, buf)
        q = a.blocks[bi]
        stop = q + a.blocks[bi + 1]
        bi += 2
        # The checksum covers the whole block, which for the first one starts at the
        # signature rather than at the first message.
        cstart = bi == 3 ? o : q
        # A continuation block repeats the signature before its messages, and its declared
        # length covers the signature and the trailing checksum.
        if sigat(buf, q, OCHK_SIG)
            q += 4
            stop -= 4
        end
        checkblock(buf, cstart, stop, "an object header")
        # Fewer bytes than a message header takes are a gap before the checksum. An empty
        # message, left where one was deleted, is not a gap: others may follow it.
        while q + 4 + (ordered ? 2 : 0) <= stop
            mtype = Int(buf[q + 1])
            msize = readint(buf, q + 1, 2)
            d = q + 4 + (ordered ? 2 : 0)
            iszero(buf[q + 4] & 0x02) ||
                error("this file shares an object header message, which is not read")
            handle_message!(a, f, mtype, d)
            q = d + msize
        end
    end
    return nothing
end

"Read the object header at `addr`."
function objinfo(f::H5File, addr::Int)
    addr >= 0 || error("this is a link to a path rather than a value, and such links are not followed")
    try
        return scanheader(f, addr)
    catch e
        damaged(e)
    end
end

function scanheader(f::H5File, addr::Int)
    o = foff(f, addr)
    a = ObjAcc()
    if sigat(f.buf, o, OHDR_SIG)
        scan_v2!(a, f, o)
    elseif f.buf[o + 1] == 0x01 # noidiom
        scan_v1!(a, f, o)
    else
        error("unsupported object header at address ", addr)
    end
    return ObjInfo(a)
end

function heapname(f::H5File, heap::Int, nameoff::Int)
    buf = f.buf
    h = foff(f, heap)
    # "HEAP". The other structures check their own signature, and a wrong address here would
    # otherwise be read as an offset into nothing.
    (buf[h + 1] == 0x48 && buf[h + 2] == 0x45 && buf[h + 3] == 0x41 && buf[h + 4] == 0x50) || # noidiom
        error("expected a HEAP at the address the group gives for its names")
    dseg = foff(f, readint(buf, h + 8 + 2 * f.lsize, f.osize))
    s = dseg + nameoff
    e = s
    while !iszero(buf[e + 1])
        e += 1
    end
    return String(buf[(s + 1):e])
end

"""
Error once more parts of a structure were visited than the file has room for. Only a damaged
file, where a part leads back to itself, gets there.
"""
checkvisits(n::Int, buf::Vector{UInt8}) =
    n <= length(buf) ÷ 8 || error("this file is damaged: one of its structures leads back to itself")

"Walk a group's version-1 B-tree, appending every symbol table entry it reaches."
function walk_group!(names::Vector{String}, addrs::Vector{Int}, f::H5File, btree::Int, heap::Int)
    buf = f.buf
    todo = Int[btree]
    visits = 0
    while !isempty(todo)
        visits += 1
        checkvisits(visits, buf)
        node = foff(f, pop!(todo))
        (buf[node + 1] == 0x54 && buf[node + 2] == 0x52) || error("expected a TREE node") # noidiom
        # Node type 0 indexes a group's names; type 1 indexes the chunks of a dataset.
        iszero(buf[node + 5]) || error("expected a tree of group names, not of data chunks")
        level = Int(buf[node + 6])
        nused = readint(buf, node + 6, 2)
        p = node + 8 + 2 * f.osize
        kids = length(todo)
        for i in 1:nused
            child = readaddr(buf, p + f.lsize, f.osize)   # keys and children alternate
            p += f.lsize + f.osize
            child < 0 && continue
            if level > 0
                push!(todo, child)
            else
                snod = foff(f, child)
                (buf[snod + 1] == 0x53 && buf[snod + 2] == 0x4e) || error("expected a SNOD node") # noidiom
                nsym = readint(buf, snod + 6, 2)
                esz = 2 * f.osize + 24
                for k in 0:(nsym - 1)
                    e = snod + 8 + k * esz
                    push!(names, heapname(f, heap, readint(buf, e, f.osize)))
                    push!(addrs, readaddr(buf, e + f.osize, f.osize))
                end
            end
        end
        # The last one pushed is taken next, and the names are in order from the first on.
        reverse!(todo, kids + 1)
    end
    return nothing
end

"""
The members of the group whose header `oi` describes. An old-style group indexes its names
through a local heap and a B-tree; a compact group carries them directly as link messages, and a
dense one keeps those in a heap.
"""
function groupentries(f::H5File, oi::ObjInfo)
    try
        return scangroup(f, oi)
    catch e
        damaged(e)
    end
end

function scangroup(f::H5File, oi::ObjInfo)
    names = String[]
    addrs = Int[]
    if oi.stab_btree >= 0
        walk_group!(names, addrs, f, oi.stab_btree, oi.stab_heap)
    elseif oi.link_heap >= 0
        denselinks!(names, addrs, f, oi.link_heap, oi.link_btree)
    else
        for (name, addr) in oi.links
            push!(names, name)
            push!(addrs, addr)
        end
    end
    return names, addrs
end

groupentries(f::H5File, addr::Int) = groupentries(f, objinfo(f, addr))

"The members of a struct in the order MATLAB shows them, which may not be the order of the file."
function orderedentries(f::H5File, oi::ObjInfo)
    names, addrs = groupentries(f, oi)
    oi.fields_off < 0 && return names, addrs
    place = Dict{String, Int}()
    for i in eachindex(names)
        place[names[i]] = i
    end
    order = Int[]
    for name in fieldorder(f, oi)
        i = pop!(place, name, 0)
        i > 0 && push!(order, i)
    end
    # HDF5 tools add and remove fields without touching the list.
    for i in eachindex(names)
        haskey(place, names[i]) && push!(order, i)
    end
    return names[order], addrs[order]
end

function fieldorder(f::H5File, oi::ObjInfo)
    try
        return scanfieldorder(f, oi)
    catch e
        damaged(e)
    end
end

"""
Read the attribute `MATLAB_fields`. Each name is a length, then the address of a "global heap
collection" and the number of an object in it.
"""
function scanfieldorder(f::H5File, oi::ObjInfo)
    buf = f.buf
    out = String[]
    # The names of a struct are written one after the other, and one collection holds those of
    # many structs. So each search goes on from the object found last.
    heap = -1
    at = 0
    for k in 1:oi.nfields
        p = oi.fields_off + (k - 1) * (8 + f.osize)
        len = readint(buf, p, 4)
        addr = readaddr(buf, p + 4, f.osize)
        index = readint(buf, p + 4 + f.osize, 4)
        next = addr == heap ? findobject(f, heap, at, index) : -1
        next < 0 && (next = findobject(f, addr, 0, index))
        next < 0 && error("this file is damaged: the name of a field is missing")
        heap = addr
        at = next
        len <= readint(buf, at + 8, f.lsize) ||
            error("this file is damaged: the name of a field is cut short")
        q = at + 8 + f.lsize
        push!(out, String(buf[(q + 1):(q + len)]))
    end
    return out
end

"""
The file offset of object `index` in the global heap collection at address `heap`, or -1. The
search starts at the object at `from`, or at the first one when `from` is 0.
"""
function findobject(f::H5File, heap::Int, from::Int, index::Int)
    buf = f.buf
    h = foff(f, heap)
    checksig(buf, h, (0x47, 0x43, 0x4f, 0x4c), "a global heap")     # "GCOL"
    stop = h + readint(buf, h + 8, f.lsize)
    q = iszero(from) ? h + 8 + f.lsize : from
    while q + 8 + f.lsize <= stop
        i = readint(buf, q, 2)
        iszero(i) && return -1                                      # free space
        i == index && return q
        n = readint(buf, q + 8, f.lsize)
        n <= stop - q || error("this file is damaged: a name runs past the end of its heap")
        q += 8 + f.lsize + 8 * cld(n, 8)
    end
    return -1
end

"True when this object header describes a group rather than a dataset."
isgroup(oi::ObjInfo) = oi.stab_btree >= 0 || oi.linkinfo || !isempty(oi.links)

function rootentries(f::H5File)
    oi = objinfo(f, f.root)
    isgroup(oi) || error("the root group has neither a symbol table nor link messages")
    return groupentries(f, oi)
end
