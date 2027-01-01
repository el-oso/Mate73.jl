# Writing MATLAB v7.3 files.
#
# The target is the shape libhdf5 produces, which is what MAT.jl and HDF5.jl write and what
# MATLAB reads back: a 512-byte user block holding the MATLAB banner, superblock version 2,
# version-2 object headers, and a root group whose members are link messages. Choosing that over
# the old-style groups MATLAB itself writes avoids local heaps. An array worth compressing is
# stored in chunks, deflated and perhaps shuffled, found through a version-1 B-tree. Any other
# array is one contiguous block.

const MAT_BANNER = "MATLAB 7.3 MAT-file, Platform: Julia, Created by Mate73.jl"
const USERBLOCK = 512
const UNDEF_ADDR = typemax(UInt64)

@inline function putuint!(v::Vector{UInt8}, x::Integer, n::Int)
    u = UInt64(x)
    iszero(u >> (8 * n)) || error(u, " does not fit the ", n, " bytes the file format gives it")
    for i in 0:(n - 1)
        push!(v, unsafe_trunc(UInt8, u >> (8 * i)))
    end
    return v
end

# What one node of the file is. A group holds other nodes. A dataset holds bytes. A cell is a
# dataset whose bytes are the addresses of its children, which are known only once the whole
# file has been laid out.
const NODE_GROUP = 0
const NODE_DATASET = 1
const NODE_CELL = 2

"""
How a compressed dataset is cut up. `dims` and `shape` are the extents of the dataset and of
one chunk, in HDF5 order, each followed by the element size as HDF5 stores them. `sizes` holds
the stored bytes of each chunk, in file order, and is empty for a contiguous dataset. `masks`
holds the filters each chunk skipped, one bit for each filter of the pipeline.
"""
struct Chunks
    dims::Vector{Int}
    shape::Vector{Int}
    sizes::Vector{Int}
    masks::Vector{Int}
end

const CONTIGUOUS = Chunks(Int[], Int[], Int[], Int[])

"""
    MatNode

One object in the file. Children are positions in the writer's list, so a tree of them needs
no recursive type and no pointer chasing.

A value is reduced to bytes when it is added. Keeping user values instead would make the
writer hold a container of mixed type.
"""
struct MatNode
    name::String
    kind::Int
    datatype::Vector{UInt8}
    dataspace::Vector{UInt8}
    attributes::Vector{Vector{UInt8}}
    data::Vector{UInt8}
    children::Vector{Int}
    chunks::Chunks
end

groupnode(name::String, attrs::Vector{Vector{UInt8}}) =
    MatNode(name, NODE_GROUP, UInt8[], UInt8[], attrs, UInt8[], Int[], CONTIGUOUS)

function datasetnode(
        name::String, datatype::Vector{UInt8}, dataspace::Vector{UInt8},
        attrs::Vector{Vector{UInt8}}, data::Vector{UInt8}, chunks::Chunks = CONTIGUOUS,
    )
    return MatNode(name, NODE_DATASET, datatype, dataspace, attrs, data, Int[], chunks)
end

"""
    MatWriter(; compress = true)

Collect variables, then give the result to [`matwrite`](@ref).

Use this when you build a set of variables in a loop. Add each one with `push!`.

Nothing is written until the end. The place of each array in the file depends on the size of
every other array, so all sizes must be known first.

Large arrays are compressed when that makes them smaller. Give `compress = false` to write
larger files faster.
"""
struct MatWriter
    nodes::Vector{MatNode}
    taken::Set{Tuple{Int, String}}   # each name in use, with the node it is under
    compress::Bool
end

"The root group is always the first node, so its position is a constant."
const ROOT = 1

MatWriter(; compress::Bool = true) =
    MatWriter(MatNode[groupnode("", Vector{UInt8}[])], Set{Tuple{Int, String}}(), compress)

"The name of the group that holds the items of every cell array."
const REFS = "#refs#"

"""
Error unless `name` is a letter, then letters, digits and underscores, all of them ASCII. The
name of a struct field may also start with an underscore, as MAT.jl gives the properties an
object was given by `addprop`.
"""
function checkname(name::String, field::Bool)
    isempty(name) && error("a variable needs a name")
    # An HDF5 name could be longer, but the message that holds it takes at most 64 KiB.
    sizeof(name) < 65_000 || error("a name of ", sizeof(name), " bytes is too long")
    ok = true
    for (i, c) in enumerate(codeunits(name))
        letter = UInt8('a') <= (c | 0x20) <= UInt8('z')
        digit = UInt8('0') <= c <= UInt8('9')
        ok &= letter || (i > 1 && digit) || ((field || i > 1) && c == UInt8('_'))
    end
    ok || error(
        "\"", name, "\" cannot be a name: a MATLAB name starts with a letter and may not hold ",
        "anything but letters, digits and \"_\"",
    )
    return nothing
end

"Add `node` under `parent` and give back its position."
function addnode!(w::MatWriter, parent::Int, node::MatNode)
    # Items of cells are numbered, not named.
    (parent != ROOT && w.nodes[parent].name == REFS) || checkname(node.name, parent != ROOT)
    return linknode!(w, parent, node)
end

function linknode!(w::MatWriter, parent::Int, node::MatNode)
    key = (parent, node.name)
    key in w.taken &&
        error("\"", node.name, "\" is already written here; every name must differ")
    push!(w.taken, key)
    push!(w.nodes, node)
    i = length(w.nodes)
    push!(w.nodes[parent].children, i)
    return i
end

# ── message bodies ──────────────────────────────────────────────────────────

"Datatype message body. Byte 0 packs version in the high nibble and class in the low one."
function datatype_message(::Type{T}) where {T <: Union{Float32, Float64}}
    v = UInt8[]
    prec = 8 * sizeof(T)
    push!(v, 0x11)                            # version 1, class 1 (floating point)
    # Little-endian, mantissa normalised with an implied leading one, sign at the top bit.
    push!(v, 0x20, UInt8(prec - 1), 0x00)
    putuint!(v, sizeof(T), 4)
    putuint!(v, 0, 2)                         # bit offset
    putuint!(v, prec, 2)                      # bit precision
    if T === Float64
        push!(v, 52, 11, 0, 52)               # exponent at 52 (11 bits), mantissa 52 bits
        putuint!(v, 1023, 4)
    else
        push!(v, 23, 8, 0, 23)
        putuint!(v, 127, 4)
    end
    return v
end

function datatype_message(::Type{T}) where {T <: Integer}
    v = UInt8[]
    push!(v, 0x10)                            # version 1, class 0 (fixed point)
    push!(v, T <: Signed ? 0x08 : 0x00, 0x00, 0x00)   # little-endian, signed flag in bit 3
    putuint!(v, sizeof(T), 4)
    putuint!(v, 0, 2)
    putuint!(v, 8 * sizeof(T), 2)
    return v
end

"""
Datatype message body for complex numbers: a compound of `real` and `imag`, which is how MATLAB
stores them. In version 1 a member has a padded name, its offset, and room for a shape it does
not use.
"""
function datatype_message(::Type{Complex{T}}) where {T}
    v = UInt8[0x16, 0x02, 0x00, 0x00]         # version 1, class 6 (compound); two members
    putuint!(v, 2 * sizeof(T), 4)
    for (name, at) in (("real", 0), ("imag", sizeof(T)))
        append!(v, codeunits(name))
        putuint!(v, 0, 4)
        putuint!(v, at, 4)
        append!(v, zeros(UInt8, 28))
        append!(v, datatype_message(T))
    end
    return v
end

"""
Datatype message body for an object reference, which is how a cell array stores its items: 8
bytes holding the address of another object header.
"""
function reference_datatype_message()
    v = UInt8[0x17, 0x00, 0x00, 0x00]         # version 1, class 7; object reference
    putuint!(v, 8, 4)
    return v
end

"A fixed-length, NUL-terminated ASCII string, which is how the MATLAB_* attributes are typed."
function string_datatype_message(n::Int)
    v = UInt8[]
    push!(v, 0x13, 0x00, 0x00, 0x00)          # version 1, class 3; NUL-terminated, ASCII
    putuint!(v, n, 4)
    return v
end

"Dataspace message body, version 2. `dims` is in HDF5 order, slowest varying first."
function dataspace_message(dims::Vector{Int})
    v = UInt8[]
    push!(v, 0x02, UInt8(length(dims)), 0x00, isempty(dims) ? 0x00 : 0x01)
    for d in dims
        putuint!(v, d, 8)
    end
    return v
end

scalar_dataspace_message() = UInt8[0x02, 0x00, 0x00, 0x00]

"Data layout message body, version 3, contiguous storage."
function layout_message(addr::Int, nbytes::Int)
    v = UInt8[]
    push!(v, 0x03, 0x01)
    putuint!(v, addr, 8)
    putuint!(v, nbytes, 8)
    return v
end

"Data layout message body, version 3, chunked storage with its B-tree at `addr`."
function chunked_layout_message(addr::Int, shape::Vector{Int})
    v = UInt8[0x03, 0x02, UInt8(length(shape))]
    putuint!(v, addr, 8)
    for d in shape
        putuint!(v, d, 4)
    end
    return v
end

# Bits of a chunk's filter mask, in the order `pipeline_message` lists the filters.
const SKIP_SHUFFLE = 1
const SKIP_DEFLATE = 2

"Filter pipeline message body, version 2: shuffle elements of `elsize` bytes, then deflate."
function pipeline_message(elsize::Int)
    v = UInt8[0x02, 0x02]                     # version 2, two filters
    for (id, value) in ((FILTER_SHUFFLE, elsize), (FILTER_DEFLATE, DEFLATE_LEVEL))
        putuint!(v, id, 2)
        putuint!(v, 1, 2)                     # optional, so a chunk may skip it
        putuint!(v, 1, 2)                     # one client value
        putuint!(v, value, 4)
    end
    return v
end

"Attribute message body, version 2, which pads none of its parts."
function attribute_message(name::String, datatype::Vector{UInt8}, dataspace::Vector{UInt8}, data::Vector{UInt8})
    v = UInt8[]
    namebytes = codeunits(name)
    push!(v, 0x02, 0x00)
    putuint!(v, length(namebytes) + 1, 2)     # the NUL is counted
    putuint!(v, length(datatype), 2)
    putuint!(v, length(dataspace), 2)
    append!(v, namebytes)
    push!(v, 0x00)
    append!(v, datatype)
    append!(v, dataspace)
    append!(v, data)
    return v
end

function matlab_class_attribute(class::String)
    return attribute_message(
        "MATLAB_class", string_datatype_message(length(class)),
        scalar_dataspace_message(), collect(codeunits(class)),
    )
end

function matlab_int_decode_attribute(kind::Int)
    data = UInt8[]
    putuint!(data, kind, 4)
    return attribute_message(
        "MATLAB_int_decode", datatype_message(Int32), scalar_dataspace_message(), data,
    )
end

"Link message body. Only hard links are written, so no link-type byte is needed."
function link_message(name::String, addr::Int)
    v = UInt8[]
    namebytes = codeunits(name)
    n = length(namebytes)
    lensize = n <= 0xff ? 1 : (n <= 0xffff ? 2 : 4)
    flags = lensize == 1 ? 0x00 : (lensize == 2 ? 0x01 : 0x02)
    push!(v, 0x01, flags)
    putuint!(v, n, lensize)
    append!(v, namebytes)
    putuint!(v, addr, 8)
    return v
end

"Link info message body: both indexes undefined, so the group's links are stored compactly."
function link_info_message()
    v = UInt8[0x00, 0x00]
    putuint!(v, UNDEF_ADDR, 8)
    putuint!(v, UNDEF_ADDR, 8)
    return v
end

# ── the order of struct fields ──────────────────────────────────────────────

# The links of a group are found by name, so MATLAB lists the fields of a struct in alphabetical
# order unless the attribute `MATLAB_fields` gives another. Its elements point at the names,
# which are kept in "global heap collections": blocks of numbered objects.
const HEAP_MIN = 4096      # libhdf5 accepts no smaller collection
const HEAP_MAX = 65536     # a new one is started past this, as libhdf5 does

# A header message holds less than 65536 bytes, and each name takes 16 of them. A struct with
# more fields than this gets no attribute, so MATLAB lists its fields alphabetically.
const MAX_ORDERED_FIELDS = 4000

"Is the node at `i` a struct whose field order is written?"
function hasfieldorder(w::MatWriter, i::Int)
    n = w.nodes[i]
    return n.kind == NODE_GROUP && i != ROOT && n.name != REFS &&
        length(n.children) <= MAX_ORDERED_FIELDS
end

"""
The names of the fields of every struct: the bytes of the heap collections, the place of each
name as the offset of its collection and its number there, and for each node the position of
its first name in that list. Every struct has its own copy of its names, because libhdf5 frees
them with the struct.
"""
function fieldheap(w::MatWriter)
    heap = UInt8[]
    places = Tuple{Int, Int}[]
    firsts = zeros(Int, length(w.nodes))
    start = 0
    index = 0
    for i in eachindex(w.nodes)
        hasfieldorder(w, i) || continue
        firsts[i] = length(places) + 1
        for c in w.nodes[i].children
            name = codeunits(w.nodes[c].name)
            padded = 8 * cld(length(name), 8)
            if index > 0 && length(heap) - start + 16 + padded > HEAP_MAX
                closeheap!(heap, start)
                index = 0
            end
            if iszero(index)
                start = length(heap)
                append!(heap, codeunits("GCOL"))
                putuint!(heap, 1, 4)              # version 1, then 3 reserved bytes
                putuint!(heap, 0, 8)              # the size, set by `closeheap!`
            end
            index += 1
            putuint!(heap, index, 2)
            putuint!(heap, 0, 6)                  # reference count, unused, then reserved
            putuint!(heap, length(name), 8)
            append!(heap, name)
            append!(heap, zeros(UInt8, padded - length(name)))
            push!(places, (start, index))
        end
    end
    index > 0 && closeheap!(heap, start)
    return heap, places, firsts
end

"End the collection that starts at `start`: record its size, and any space left as object 0."
function closeheap!(heap::Vector{UInt8}, start::Int)
    left = HEAP_MIN - (length(heap) - start)
    if left >= 16
        putuint!(heap, 0, 8)
        putuint!(heap, left, 8)
        left -= 16
    end
    append!(heap, zeros(UInt8, max(left, 0)))
    size = length(heap) - start
    for b in 0:7
        heap[start + 8 + b + 1] = unsafe_trunc(UInt8, size >> (8 * b))
    end
    return heap
end

"""
The attribute that lists the fields of the struct at node `i` in order: one variable-length run
of 1-byte strings for each. `addr` is where the heap collections start.
"""
function matlab_fields_attribute(
        w::MatWriter, i::Int, places::Vector{Tuple{Int, Int}}, firsts::Vector{Int}, addr::Int,
    )
    datatype = UInt8[0x19, 0x00, 0x00, 0x00]  # version 1, class 9; a sequence
    putuint!(datatype, 16, 4)
    append!(datatype, string_datatype_message(1))
    children = w.nodes[i].children
    data = UInt8[]
    for k in eachindex(children)
        start, index = places[firsts[i] + k - 1]
        putuint!(data, ncodeunits(w.nodes[children[k]].name), 4)
        putuint!(data, addr + start, 8)
        putuint!(data, index, 4)
    end
    return attribute_message("MATLAB_fields", datatype, dataspace_message([length(children)]), data)
end

"Attribute info message body: both indexes undefined, so the attributes are in the header."
attribute_info_message() = link_info_message()

# ── object headers ──────────────────────────────────────────────────────────

"Bytes a version-2 object header message occupies, including its four-byte prologue."
message_size(body::Vector{UInt8}) = 4 + length(body)

"""
Serialise a version-2 object header holding `messages`, each a `(type, body)` pair. The
checksum covers the header from its signature through the last message.
"""
function object_header(messages::Vector{Tuple{Int, Vector{UInt8}}})
    chunk = sum(message_size(m[2]) for m in messages; init = 0)
    v = UInt8[]
    append!(v, codeunits("OHDR"))
    push!(v, 0x02, 0x02)                      # version 2, with a 4-byte message-block size
    putuint!(v, chunk, 4)
    for (mtype, body) in messages
        push!(v, UInt8(mtype))
        putuint!(v, length(body), 2)
        push!(v, 0x00)                        # message flags
        append!(v, body)
    end
    putuint!(v, checksum(v, 0, length(v)), 4)
    return v
end

"Size of the header `object_header` would produce, without building it."
function object_header_size(messages::Vector{Tuple{Int, Vector{UInt8}}})
    # Signature, version, flags and the message-block size come to ten bytes, and a
    # four-byte checksum closes the header.
    return 14 + sum(message_size(m[2]) for m in messages; init = 0)
end

"""
The messages of one node's object header.

No message's size depends on an address it carries, so calling this with zeros gives the
header's size before any address is settled.
"""
function node_messages(
        w::MatWriter, i::Int, hdrs::Vector{Int}, data_addr::Int, base::Int,
        places::Vector{Tuple{Int, Int}}, firsts::Vector{Int}, heap_addr::Int,
    )
    n = w.nodes[i]
    messages = Tuple{Int, Vector{UInt8}}[]
    if n.kind == NODE_GROUP
        push!(messages, (2, link_info_message()))
        # Group info, all defaults. libhdf5 adds no member to a group without it.
        push!(messages, (10, UInt8[0x00, 0x00]))
        for c in n.children
            push!(messages, (6, link_message(w.nodes[c].name, hdrs[c] - base)))
        end
    else
        push!(messages, (1, n.dataspace))
        push!(messages, (3, n.datatype))
        if isempty(n.chunks.sizes)
            push!(messages, (8, layout_message(data_addr, length(n.data))))
        else
            # The root is the last node of the index, which follows the chunks.
            root = data_addr + stored_size(n) - chunknodesize(n.chunks)
            push!(messages, (8, chunked_layout_message(root, n.chunks.shape)))
            push!(messages, (11, pipeline_message(n.chunks.shape[end])))
        end
    end
    # libhdf5 counts no attributes in a version-2 header without this message, though it finds
    # them by name. MATLAB then ignores them, and reads text and logicals as plain numbers.
    isempty(n.attributes) || push!(messages, (21, attribute_info_message()))
    for a in n.attributes
        push!(messages, (12, a))
    end
    if firsts[i] > 0
        push!(messages, (12, matlab_fields_attribute(w, i, places, firsts, heap_addr)))
    end
    return messages
end

# ── compressed datasets ─────────────────────────────────────────────────────

# The level and the chunk size found in a file MATLAB wrote. The level is what the file states;
# a reader does not use it, and a shuffled chunk is encoded at a lower one.
const DEFLATE_LEVEL = 3
const CHUNK_TARGET = 65536

# The ways a chunk may be encoded. Shuffling groups the first byte of every element, then the
# second, and so on. It helps numbers whose leading bytes change slowly, and hurts numbers that
# repeat whole.
const PLAIN = 1
const SHUFFLED = 2
const SHUFFLED_RUNS = 3

const PLAIN_OPTS = ZlibEncodeOptions(; level = DEFLATE_LEVEL)
# On shuffled bytes a longer search takes more time and finds little more.
const SHUFFLED_OPTS = ZlibEncodeOptions(; level = 1)
# zlib's Z_RLE: only runs of one byte are looked for. On noise the full search takes most of
# the time and finds nothing. Every one of these writes an ordinary deflate stream.
const RUNS_OPTS = ZlibEncodeOptions(; level = 1, strategy = 3)

# Chunks one choice between them holds for, at most.
const CHOICE_SPAN = 16

# Children in a full node of a chunk B-tree. Superblock version 2 has no field for it, so
# readers assume HDF5's default, and every node takes the space of a full one.
const CHUNK_FANOUT = 64

"""
Extents of one chunk, in HDF5 order. A chunk takes whole leading MATLAB dimensions, then part
of one, then a single step of the rest. Its elements are therefore next to each other in
memory, and the chunks follow each other in the order the index needs.
"""
function chunkshape(dims::Vector{Int}, elsize::Int)
    shape = ones(Int, length(dims))
    len = elsize
    for k in length(dims):-1:1
        pieces = cld(dims[k] * len, CHUNK_TARGET)
        shape[k] = cld(dims[k], pieces)
        pieces > 1 && break
        len *= dims[k]
    end
    return shape
end

"Group the bytes of `raw` by their place in an element of `s` bytes; `unshuffle` undoes it."
function shuffle!(out::Vector{UInt8}, raw::Vector{UInt8}, s::Int)
    m = length(raw) ÷ s
    for j in 0:(s - 1), i in 0:(m - 1)
        out[j * m + i + 1] = raw[i * s + j + 1]
    end
    return out
end

"""
Encode `raw` into `packed` the way `mode` says. Gives the size, or the size of `raw` when it
did not shrink. `work` is scratch space as long as `raw`.
"""
function encode!(packed::Vector{UInt8}, work::Vector{UInt8}, raw::Vector{UInt8}, mode::Int, elsize::Int)
    got = if mode == PLAIN
        try_encode!(PLAIN_OPTS, packed, raw)
    else
        shuffle!(work, raw, elsize)
        try_encode!(mode == SHUFFLED ? SHUFFLED_OPTS : RUNS_OPTS, packed, work)
    end
    return is_size(got) ? Int(Int64(got)) : length(raw)
end

"""
True when more than 1 in 100 of the 8-byte stretches of `raw` that start at an element were met
before in it. `seen` is a table of recent ones.

This looks at the whole chunk. A look at part of one misses repeats further apart than the part
is long, and the size of an encoding that does not search for repeats does not show them.
"""
function hasrepeats(raw::Vector{UInt8}, seen::Vector{UInt64}, elsize::Int)
    fill!(seen, 0)
    shift = 64 - trailing_zeros(length(seen))
    found = 0
    starts = 0:elsize:(length(raw) - 8)
    for off in starts
        x = readuint(raw, off, 8)
        slot = Int((x * 0x9e3779b97f4a7c15) >> shift) + 1
        found += seen[slot] == x
        seen[slot] = x
    end
    return 100 * found > length(starts)
end

"""
Compress `data`, an array of HDF5 dimensions `dims`. Gives back the bytes to store and how they
are cut up, which is `data` itself in one block when chunks would not be smaller.
"""
function deflated(data::Vector{UInt8}, dims::Vector{Int}, elsize::Int)
    shape = chunkshape(dims, elsize)
    c = Chunks(vcat(dims, elsize), vcat(shape, elsize), Int[], Int[])
    rawlen = prod(c.shape)
    length(data) > chunknodesize(c) || return data, CONTIGUOUS

    # The run of memory a row of chunks covers: everything up to and including the dimension
    # that is cut. The last chunk of a run is padded with zeros to a whole one.
    cut = something(findfirst(>(1), shape), length(shape))
    run = prod(dims[cut:end]) * elsize

    out = UInt8[]
    raw = Vector{UInt8}(undef, rawlen)
    work = Vector{UInt8}(undef, rawlen)
    packed = Vector{UInt8}(undef, rawlen - 1)
    other = Vector{UInt8}(undef, rawlen - 1)
    seen = Vector{UInt64}(undef, 4096)

    # Trying every way on every chunk would cost the sum of them, so a choice is kept for the
    # chunks that follow while they come out no larger than the one it was made on.
    mode = PLAIN
    expected = 0
    left = 0
    for start in 0:run:(length(data) - 1), off in start:rawlen:(start + run - 1)
        n = min(rawlen, start + run - off)
        copyto!(raw, 1, data, off + 1, n)
        fill!(view(raw, (n + 1):rawlen), 0x00)

        size = rawlen
        keep = left > 0 && !(mode == SHUFFLED_RUNS && hasrepeats(raw, seen, elsize))
        if keep
            size = encode!(packed, work, raw, mode, elsize)
            keep = size <= expected + expected ÷ 8 + rawlen ÷ 64
        end
        if keep
            left -= 1
        else
            mode = PLAIN
            size = encode!(packed, work, raw, PLAIN, elsize)
            shuffled = encode!(other, work, raw, SHUFFLED, elsize)
            if shuffled < size
                mode, size = SHUFFLED, shuffled
                packed, other = other, packed
            end
            if size > rawlen ÷ 2 && !hasrepeats(raw, seen, elsize)
                # Several times faster than a search, so it may come out a little larger.
                runs = encode!(other, work, raw, SHUFFLED_RUNS, elsize)
                if runs <= size + size ÷ 8
                    mode, size = SHUFFLED_RUNS, runs
                    packed, other = other, packed
                end
            end
            expected = size
            left = CHOICE_SPAN - 1
        end

        if size == rawlen
            append!(out, raw)
            push!(c.masks, SKIP_SHUFFLE | SKIP_DEFLATE)
        else
            append!(out, view(packed, 1:size))
            push!(c.masks, mode == PLAIN ? SKIP_SHUFFLE : 0)
        end
        push!(c.sizes, size)
    end
    length(out) + chunkindexsize(c) < length(data) || return data, CONTIGUOUS
    return out, c
end

"Bytes in one node of the index: a prologue, then keys around and between the children."
chunknodesize(c::Chunks) =
    24 + 8 * CHUNK_FANOUT + (CHUNK_FANOUT + 1) * (8 + 8 * length(c.shape))

function chunkindexsize(c::Chunks)
    n = length(c.sizes)
    nodes = 0
    while true
        n = cld(n, CHUNK_FANOUT)
        nodes += n
        n > 1 || break
    end
    return nodes * chunknodesize(c)
end

"""
Append the key of chunk `i`, counting from 1. The key past the last chunk closes the index: it
has no size, and lies beyond the last chunk in every dimension.
"""
function putchunkkey!(v::Vector{UInt8}, c::Chunks, i::Int)
    nd = length(c.shape)
    past = i > length(c.sizes)
    nbytes = past ? 0 : c.sizes[i]
    putuint!(v, nbytes, 4)
    putuint!(v, past ? 0 : c.masks[i], 4)
    # The last dimension of the grid varies fastest.
    off = zeros(Int, nd)
    left = min(i, length(c.sizes)) - 1
    for k in (nd - 1):-1:1
        left, step = divrem(left, cld(c.dims[k], c.shape[k]))
        off[k] = step * c.shape[k]
    end
    for k in 1:nd
        putuint!(v, past ? off[k] + c.shape[k] : off[k], 8)
    end
    return v
end

"""
The version-1 B-tree that finds each chunk, for chunks stored from address `data` on. It is
stored at address `at`, leaves first, so the root is its last node.
"""
function chunkindex(c::Chunks, data::Int, at::Int)
    v = UInt8[]
    sizehint!(v, chunkindexsize(c))
    nodesize = chunknodesize(c)
    n = length(c.sizes)
    children = Vector{Int}(undef, n)          # addresses of the level below
    addr = data
    for i in 1:n
        children[i] = addr
        addr += c.sizes[i]
    end
    level = 0
    span = 1                                  # chunks under one child
    while true
        base = at + length(v)
        nnodes = cld(length(children), CHUNK_FANOUT)
        for j in 1:nnodes
            first = (j - 1) * CHUNK_FANOUT + 1
            last = min(j * CHUNK_FANOUT, length(children))
            stop = length(v) + nodesize
            append!(v, codeunits("TREE"))
            push!(v, 0x01, UInt8(level))      # node type 1, raw data chunks
            putuint!(v, last - first + 1, 2)
            putuint!(v, j == 1 ? UNDEF_ADDR : base + (j - 2) * nodesize, 8)
            putuint!(v, j == nnodes ? UNDEF_ADDR : base + j * nodesize, 8)
            for k in first:last
                putchunkkey!(v, c, (k - 1) * span + 1)
                putuint!(v, children[k], 8)
            end
            putchunkkey!(v, c, min(last * span, n) + 1)
            while length(v) < stop
                push!(v, 0x00)
            end
        end
        nnodes == 1 && break
        children = Int[base + (j - 1) * nodesize for j in 1:nnodes]
        level += 1
        span *= CHUNK_FANOUT
    end
    return v
end

"Bytes a dataset takes in the data part of the file, with its index if it has one."
stored_size(n::MatNode) =
    length(n.data) + (isempty(n.chunks.sizes) ? 0 : chunkindexsize(n.chunks))

"Add a dataset of HDF5 dimensions `dims`, compressed if the writer compresses."
function adddataset!(
        w::MatWriter, parent::Int, name::String, datatype::Vector{UInt8}, elsize::Int,
        dims::Vector{Int}, attrs::Vector{Vector{UInt8}}, data::Vector{UInt8},
    )
    chunks = CONTIGUOUS
    if w.compress
        data, chunks = deflated(data, dims, elsize)
    end
    return addnode!(
        w, parent, datasetnode(name, datatype, dataspace_message(dims), attrs, data, chunks),
    )
end

# ── the public interface ────────────────────────────────────────────────────

"""
HDF5 stores dimensions in the reverse of MATLAB's order. MATLAB has no array without dimensions,
so one is 1x1, as a scalar is.
"""
hdf5dims(a::AbstractArray) = collect(reverse(size(a)))
hdf5dims(::AbstractArray{<:Any, 0}) = [1, 1]

rawbytes(a::Array{T}) where {T} = collect(reinterpret(UInt8, vec(a)))
# Julia's Bool is already a byte holding 0 or 1, which is MATLAB's logical representation.
rawbytes(a::Array{Bool}) = collect(reinterpret(UInt8, vec(a)))

matlab_class(::Type{Complex{T}}) where {T} = matlab_class(T)
matlab_class(::Type{Float64}) = "double"
matlab_class(::Type{Float32}) = "single"
matlab_class(::Type{Bool}) = "logical"
matlab_class(::Type{T}) where {T <: Integer} = lowercase(string(nameof(T)))

const RealWritable = Union{
    Float32, Float64, Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64,
}

"""
The element types MATLAB has a class for. A wider whole number, such as `Int128`, has no
MATLAB class, so a file holding one would name a class MATLAB cannot read.
"""
const Writable = Union{Bool, RealWritable, Complex{<:RealWritable}}

"""
Attribute message marking an array with no elements. MATLAB stores the dimensions in place of
the contents, so a 0x3 keeps its shape.
"""
function matlab_empty_attribute()
    data = UInt8[]
    putuint!(data, 1, 1)
    return attribute_message(
        "MATLAB_empty", datatype_message(UInt8), scalar_dataspace_message(), data,
    )
end

"An array with no elements, written the way MATLAB writes one."
function emptynode(name::String, class::String, dims::Vector{Int})
    data = UInt8[]
    for d in dims
        putuint!(data, d, 8)
    end
    attrs = Vector{UInt8}[matlab_class_attribute(class), matlab_empty_attribute()]
    return datasetnode(
        name, datatype_message(UInt64), dataspace_message([length(dims)]), attrs, data,
    )
end

"""
Add one value under `parent`, and give back its position.

The methods cover the whole of what this package writes. Each one settles what to write from
the type it is given, so the choice is made while the program is compiled.
"""
function addvalue!(
        w::MatWriter, parent::Int, name::String, a::Array{T, N},
    ) where {T <: Writable, N}
    # Items of several number types have no one class, so they go in a cell.
    isconcretetype(T) ||
        return invoke(addvalue!, Tuple{MatWriter, Int, String, AbstractArray}, w, parent, name, a)
    # An array with no elements holds its own dimensions instead of its contents. A dataset
    # of 0 bytes is not a thing the HDF5 C library will open.
    isempty(a) && return addnode!(
        w, parent, emptynode(name, matlab_class(T), collect(size(a))),
    )
    attrs = Vector{UInt8}[matlab_class_attribute(matlab_class(T))]
    T === Bool && push!(attrs, matlab_int_decode_attribute(1))
    dt = T === Bool ? datatype_message(UInt8) : datatype_message(T)
    return adddataset!(w, parent, name, dt, sizeof(T), hdf5dims(a), attrs, rawbytes(a))
end

# A MATLAB scalar is a 1x1 array, which is what MATLAB itself shows for one number.
addvalue!(w::MatWriter, parent::Int, name::String, x::Writable) =
    addvalue!(w, parent, name, fill(x, 1, 1))

"MATLAB holds char data as UTF-16 code units. `dims` is in HDF5 order."
function addtext!(w::MatWriter, parent::Int, name::String, units::Vector{UInt16}, dims::Vector{Int})
    attrs = Vector{UInt8}[
        matlab_class_attribute("char"), matlab_int_decode_attribute(2),
    ]
    return adddataset!(
        w, parent, name, datatype_message(UInt16), sizeof(UInt16), dims, attrs,
        collect(reinterpret(UInt8, units)),
    )
end

"Text becomes a 1xN char array."
function addvalue!(w::MatWriter, parent::Int, name::String, s::AbstractString)
    text = String(s)
    units = transcode(UInt16, text)
    # Bytes that are not UTF-8 turn into other characters on the way.
    transcode(String, units) == text ||
        error("the text for \"", name, "\" is not valid UTF-8, so MATLAB has no form for it")
    isempty(units) && return addnode!(w, parent, emptynode(name, "char", [0, 0]))
    return addtext!(w, parent, name, units, [length(units), 1])
end

# MAT.jl reads text of one character as a `Char`.
addvalue!(w::MatWriter, parent::Int, name::String, c::AbstractChar) =
    addvalue!(w, parent, name, string(c))

"""
An array of characters keeps its shape, which is how [`matread`](@ref) gives back text of
more than one row. Each character must fit one UTF-16 code unit, as it does in MATLAB; a
`String` can hold the others.
"""
function addvalue!(w::MatWriter, parent::Int, name::String, a::AbstractArray{<:AbstractChar})
    isempty(a) && return addnode!(w, parent, emptynode(name, "char", collect(size(a))))
    units = Vector{UInt16}(undef, length(a))
    for (i, c) in enumerate(a)
        (!Base.ismalformed(c) && UInt32(c) <= 0xffff) || error(
            "an array of characters holds one that does not fit the 2 bytes MATLAB gives it; ",
            "write the text for \"", name, "\" as a String",
        )
        units[i] = UInt16(c)
    end
    return addtext!(w, parent, name, units, hdf5dims(a))
end

# MAT.jl reads an empty cell, `{}`, as an array of element type `Union{}`. That type is a
# subtype of every element type above, so it is caught here before any of them.
addvalue!(w::MatWriter, parent::Int, name::String, a::Array{Union{}}) =
    addnode!(w, parent, emptynode(name, "cell", collect(size(a))))

# ── structs and cells ───────────────────────────────────────────────────────

"""
Add the fields of a named tuple as the fields of a MATLAB struct.

The loop over the fields is written out when the program is compiled, so every field is added
by a call whose type is already settled.
"""
@generated function addfields!(w::MatWriter, parent::Int, nt::NT) where {NT <: NamedTuple}
    calls = Expr[]
    for name in fieldnames(NT)
        push!(calls, :(addvalue!(w, parent, $(String(name)), getfield(nt, $(QuoteNode(name))))))
    end
    return Expr(:block, calls..., :(return w))
end

"A named tuple becomes a MATLAB struct: a group with one member for each field."
function addvalue!(w::MatWriter, parent::Int, name::String, nt::NamedTuple)
    # MATLAB writes a struct with no fields as an empty array holding its size, 1x1.
    isempty(nt) && return addnode!(w, parent, emptynode(name, "struct", [1, 1]))
    i = addnode!(w, parent, groupnode(name, Vector{UInt8}[matlab_class_attribute("struct")]))
    addfields!(w, i, nt)
    return i
end

"""
The group that holds the contents of every cell array.

A cell holds addresses. An object an address points at must still be linked somewhere, or the
file holds an object no reader can reach by name. MATLAB uses this name for the same purpose.
"""
function refsgroup!(w::MatWriter)
    for c in w.nodes[ROOT].children
        w.nodes[c].name == REFS && return c
    end
    refs = linknode!(w, ROOT, groupnode(REFS, Vector{UInt8}[]))
    # MATLAB looks for its shared empty array under this name when it adds a cell to the file.
    addnode!(w, refs, emptynode("a", "canonical empty", [0, 0]))
    return refs
end

"""
Add the items of a tuple to `#refs#` and record where each one went.

The loop is written out when the program is compiled, so each item is added by a call whose
type is already settled. Nothing looks an item up by its name inside `#refs#`, so a running
count is enough to keep the names apart.
"""
@generated function additems!(w::MatWriter, cell::Int, refs::Int, t::T) where {T <: Tuple}
    calls = Expr[]
    for i in 1:fieldcount(T)
        push!(
            calls,
            :(
                push!(
                    w.nodes[cell].children,
                    addvalue!(w, refs, string(length(w.nodes)), getfield(t, $i)),
                )
            ),
        )
    end
    return Expr(:block, calls..., :(return w))
end

"""
A tuple becomes a MATLAB cell array of one row.

The items may have different types, which is what a cell array is for. Each one is written in
`#refs#`, and the cell itself holds the address of each.
"""
function addvalue!(w::MatWriter, parent::Int, name::String, t::Tuple)
    n = length(t)
    n > 0 || error("cannot write an empty cell array under \"", name, "\"")
    i = addcell!(w, parent, name, [n, 1])
    additems!(w, i, refsgroup!(w), t)
    return i
end

"Add a cell node of HDF5 dimensions `dims`. The caller adds one child per item, in order."
function addcell!(w::MatWriter, parent::Int, name::String, dims::Vector{Int})
    node = MatNode(
        name, NODE_CELL, reference_datatype_message(), dataspace_message(dims),
        Vector{UInt8}[matlab_class_attribute("cell")], zeros(UInt8, 8 * prod(dims)), Int[],
        CONTIGUOUS,
    )
    return addnode!(w, parent, node)
end

# A range, a view or a `BitArray` of numbers is still a numeric array, not a cell.
addvalue!(w::MatWriter, parent::Int, name::String, a::AbstractArray{<:Writable}) =
    addvalue!(w, parent, name, collect(a))

"""
Any other array becomes a MATLAB cell array of the same shape, which is what MAT.jl and
[`matread`](@ref) give back for one: an `Array{Any}`.

Unlike a tuple, the type of each item is found only while the program runs, so this method
cannot be used inside a small compiled program.
"""
function addvalue!(w::MatWriter, parent::Int, name::String, a::AbstractArray)
    class = eltype(a) <: AbstractDict && eltype(a) !== Union{} ? "struct" : "cell"
    isempty(a) && return addnode!(w, parent, emptynode(name, class, collect(size(a))))
    i = addcell!(w, parent, name, hdf5dims(a))
    refs = refsgroup!(w)
    # Column-major order is MATLAB's order, so the items go in as Julia iterates them.
    for x in a
        push!(w.nodes[i].children, addvalue!(w, refs, string(length(w.nodes)), x))
    end
    return i
end

"The name a key gives a variable or a struct field."
matname(k::Union{AbstractString, Symbol}) = String(k)
matname(k) = error("a MATLAB name is text, so a key cannot be of type ", typeof(k))

"""
The pairs of `d`, sorted by name unless `d` keeps an order, as an `OrderedDict` does. The order a
`Dict` gives says nothing, and may differ from one Julia version to the next.
"""
ordered(d::AbstractDict) = isordered(typeof(d)) ? d : sort!(collect(d); by = p -> matname(first(p)))

"""
A dictionary becomes a MATLAB struct, one field per key. This is what MAT.jl and
[`matread`](@ref) give back for a struct, so what they read can be written again.

The type of each value is found only while the program runs, so this method cannot be used
inside a small compiled program; a `NamedTuple` can.
"""
function addvalue!(w::MatWriter, parent::Int, name::String, d::AbstractDict)
    # MATLAB writes a struct with no fields as an empty array holding its size, 1x1.
    isempty(d) && return addnode!(w, parent, emptynode(name, "struct", [1, 1]))
    i = addnode!(w, parent, groupnode(name, Vector{UInt8}[matlab_class_attribute("struct")]))
    for (k, v) in ordered(d)
        addvalue!(w, i, matname(k), v)
    end
    return i
end

addvalue!(::MatWriter, ::Int, ::String, x) =
    error("cannot write a value of type ", typeof(x), ": it has no MATLAB form here")

"Take out every node after the first `n`."
function dropafter!(w::MatWriter, n::Int)
    for i in 1:n
        children = w.nodes[i].children
        for c in children
            c > n && delete!(w.taken, (i, w.nodes[c].name))
        end
        while !isempty(children) && last(children) > n
            pop!(children)
        end
    end
    for i in (n + 1):length(w.nodes), c in w.nodes[i].children
        delete!(w.taken, (i, w.nodes[c].name))
    end
    resize!(w.nodes, n)
    return w
end

"""
    push!(w, name, value)

Add `value` under `name`.

| you give | MATLAB sees |
|---|---|
| an `Array` of numbers or `Bool` | an array of the matching type |
| one number or `Bool` | a 1x1 array |
| a `String` | text |
| a `NamedTuple` | a struct, one field per name |
| a `Tuple` | a cell array of one row |
| an `AbstractDict` | a struct, one field per key; the fields of a plain `Dict` are sorted by name |
| any other array, such as `Array{Any}` | a cell array of the same shape |

Each of these may hold any of the others in turn, so structs and cells nest. The last two
are what MAT.jl and [`matread`](@ref) return, and they cannot be used inside a small
compiled program.

A name starting with `#` stops with an error. MATLAB keeps those for itself, and a reader
takes them for the contents of cells or the object tables rather than for a variable. So does any other
name that is not a letter, then letters, digits and underscores. The name of a struct field may
also start with an underscore. If `value` cannot be written, `w` is left as it was.
"""
function Base.push!(w::MatWriter, name::String, value)
    startswith(name, "#") && error(
        "\"", name, "\" cannot be a variable name: MATLAB keeps the names starting with \"#\"",
    )
    n = length(w.nodes)
    try
        addvalue!(w, ROOT, name, value)
    catch
        # The items added before the one that failed would leave a cell or struct half written.
        dropafter!(w, n)
        rethrow()
    end
    return w
end

"""
    matwrite(path, w::MatWriter)
    matwrite(path, pairs...)

Write a MATLAB `.mat` file of version 7.3.

```julia
matwrite("out.mat", "A" => A, "flags" => flags, "label" => "hello")

# A named tuple becomes a struct, and a tuple becomes a cell array. Both nest.
matwrite(
    "run.mat",
    "cfg" => (gain = 2.5, mode = "fast", limits = (1.0, 10.0)),
    "runs" => ([1.0 2.0], "second", (name = "third", ok = true)),
)
```

MATLAB reads the result. Large arrays are compressed when that makes them smaller. To turn that
off, build the file with [`MatWriter`](@ref)`(compress = false)`.

The whole file is built in memory first, so writing needs room for about 3 times the data. A file
that is already there is replaced only once the new one is whole. That takes a second file beside
it for a moment, so the directory must be writable too.
"""
function matwrite(path::String, w::MatWriter)
    isempty(w.nodes[ROOT].children) && error("nothing to write")

    # Lay the file out: user block, superblock, every object header, then every block of data, then
    # the names of struct fields.
    # A message's size never depends on the address it carries, so all the sizes are settled
    # first and the addresses second.
    sb_off = USERBLOCK
    sb_size = 48

    nnodes = length(w.nodes)
    zeros_ = zeros(Int, nnodes)
    heap, places, firsts = fieldheap(w)
    header_sizes = Int[
        object_header_size(node_messages(w, i, zeros_, 0, 0, places, firsts, 0)) for i in 1:nnodes
    ]

    hdr_offs = Vector{Int}(undef, nnodes)
    data_offs = zeros(Int, nnodes)
    off = sb_off + sb_size
    for i in 1:nnodes
        hdr_offs[i] = off
        off += header_sizes[i]
    end
    for i in 1:nnodes
        w.nodes[i].kind == NODE_GROUP && continue
        data_offs[i] = off
        off += stored_size(w.nodes[i])
    end
    heap_off = off
    eof = off + length(heap)

    # A cell holds the address of each of its items, so its own bytes can only be filled in
    # once every header has a place.
    for i in 1:nnodes
        w.nodes[i].kind == NODE_CELL || continue
        n = w.nodes[i]
        for (k, c) in enumerate(n.children)
            a = UInt64(hdr_offs[c] - sb_off)
            for b in 0:7
                n.data[8 * (k - 1) + b + 1] = unsafe_trunc(UInt8, a >> (8 * b))
            end
        end
    end

    out = Vector{UInt8}(undef, 0)
    sizehint!(out, eof)
    append!(out, codeunits(MAT_BANNER))
    while length(out) < USERBLOCK
        push!(out, 0x00)
    end
    # MATLAB detects the file format from these bytes: version 0x0200 (v7.3), then "IM" (little-endian)
    out[125:128] = UInt8[0x00, 0x02, 0x49, 0x4D]

    # Superblock version 2. Addresses stored in the file are relative to the base address,
    # which is the superblock's own position; the end-of-file address is absolute.
    sb = UInt8[0x89]
    append!(sb, codeunits("HDF"))
    push!(sb, 0x0d, 0x0a, 0x1a, 0x0a)
    push!(sb, 0x02, 0x08, 0x08, 0x00)         # version 2, 8-byte offsets and lengths
    putuint!(sb, sb_off, 8)                   # base address
    putuint!(sb, UNDEF_ADDR, 8)               # superblock extension
    putuint!(sb, eof, 8)
    putuint!(sb, hdr_offs[ROOT] - sb_off, 8)
    putuint!(sb, checksum(sb, 0, length(sb)), 4)
    length(sb) == sb_size || error("superblock is ", length(sb), " bytes, expected ", sb_size)
    append!(out, sb)

    for i in 1:nnodes
        hdr = object_header(
            node_messages(
                w, i, hdr_offs, data_offs[i] - sb_off, sb_off, places, firsts, heap_off - sb_off,
            )
        )
        length(hdr) == header_sizes[i] || error("an object header size was mispredicted")
        append!(out, hdr)
    end
    for i in 1:nnodes
        w.nodes[i].kind == NODE_GROUP && continue
        n = w.nodes[i]
        append!(out, n.data)
        isempty(n.chunks.sizes) && continue
        addr = data_offs[i] - sb_off
        append!(out, chunkindex(n.chunks, addr, addr + length(n.data)))
    end
    append!(out, heap)
    length(out) == eof || error("wrote ", length(out), " bytes, expected ", eof)

    isfile(path) || return writebytes(path, out)

    # A file that is still open for reading is mapped into memory, so its bytes must not change
    # under the reader. The new file takes over the name only once it is whole, which also keeps
    # the old one if the disk fills up. Opening the old one first refuses a read-only file.
    old = realpath(path)
    close(open(old, "r+"))
    new = tempname(dirname(old); cleanup = false)
    try
        writebytes(new, out)
        chmod(new, filemode(old) & 0o7777)
        Base.rename(new, old)
    catch
        rm(new; force = true)
        rethrow()
    end
    return path
end

function writebytes(path::String, out::Vector{UInt8})
    # Not the `open(f, path, mode) do` form: it splats its arguments through
    # `Core._apply_iterate`, which is not statically resolvable.
    io = open(path, "w")
    try
        write(io, out)
    finally
        close(io)
    end
    return path
end

"""
    matwrite(path, d::AbstractDict)

Write each entry of `d` as a variable. This writes back what `matread(path)` or
`MAT.matread(path)` returned:

```julia
matwrite("copy.mat", MAT.matread("original.mat"))
```

Loading MAT.jl as well lets this write its struct arrays and tables. A struct array is
written as a cell array of structs, and a table as a struct of columns.

This cannot be used inside a small compiled program.
"""
function matwrite(path::String, d::AbstractDict)
    w = MatWriter()
    for (k, v) in ordered(d)
        push!(w, matname(k), v)
    end
    return matwrite(path, w)
end

"""
Write each pair as a variable.

The loop over the pairs is written out when the program is compiled. A plain loop would not
do: past 2 pairs Julia stops specialising the trailing arguments, which leaves the type of
each name and value unknown and the calls on them unresolvable.
"""
@generated function matwrite(path::String, pairs::Pair...)
    adds = [
        :(push!(w, matname(pairs[$i].first), pairs[$i].second))
            for i in eachindex(pairs)
    ]
    return quote
        w = MatWriter()
        $(adds...)
        return matwrite(path, w)
    end
end
