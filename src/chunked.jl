# Chunked storage: a version-1 B-tree indexes the chunks, each of which may have been put
# through the filter pipeline. MATLAB compresses anything beyond a few hundred bytes, so this
# is the path almost every real array takes.

"One leaf entry of a chunk B-tree."
struct ChunkRef
    addr::Int          # file offset of the chunk's stored bytes
    nbytes::Int        # stored size, after filtering
    mask::Int          # bit i set means filter i was skipped for this chunk
    off::Vector{Int}   # element offsets, in HDF5 dimension order
end

"Collect every leaf entry of the chunk B-tree rooted at `btree`."
function chunkrefs(f::H5File, btree::Int, ndl::Int)
    buf = f.buf
    refs = ChunkRef[]
    todo = Int[btree]
    visits = 0
    keysz = 8 + ndl * 8
    while !isempty(todo)
        visits += 1
        checkvisits(visits, buf)
        node = foff(f, pop!(todo))
        (buf[node + 1] == 0x54 && buf[node + 2] == 0x52) || error("expected a TREE node") # noidiom
        buf[node + 5] == 0x01 || error("expected a chunk B-tree, not a group B-tree") # noidiom
        level = Int(buf[node + 6])
        nused = readint(buf, node + 6, 2)
        p = node + 8 + 2 * f.osize
        for i in 1:nused
            nbytes = readint(buf, p, 4)
            mask = readint(buf, p + 4, 4)
            off = Vector{Int}(undef, ndl)
            for k in 1:ndl
                off[k] = readint(buf, p + 8 + (k - 1) * 8, 8)
            end
            child = readaddr(buf, p + keysz, f.osize)
            p += keysz + f.osize
            child < 0 && continue
            if level > 0
                push!(todo, child)
            else
                push!(refs, ChunkRef(foff(f, child), nbytes, mask, off))
            end
        end
    end
    return refs
end

const ZLIB_OPTS = ZlibDecodeOptions()

"""
Inflate one chunk, which must produce exactly `nbytes`.

`try_decode!` reports the size it produced and does not throw when the buffer is the wrong
size: too small and it stops early, too large and it leaves the tail untouched. Neither is a
readable chunk, so the size is compared here.
"""
function inflate(src::Vector{UInt8}, nbytes::Int)
    dst = Vector{UInt8}(undef, nbytes)
    got = try_decode!(ZLIB_OPTS, dst, src)
    is_size(got) ||
        error("chunk holds more than the ", nbytes, " bytes a chunk of this dataset holds")
    n = Int64(got)
    n == nbytes ||
        error("chunk inflated to ", n, " bytes, not the ", nbytes, " bytes the chunk holds")
    return dst
end

"""
Undo the HDF5 shuffle filter, which groups the first byte of every `s`-byte element, then
every second byte, and so on. Any trailing bytes past the last whole element are left where
they are, which is what the filter does on the way in.
"""
function unshuffle(v::Vector{UInt8}, s::Int)
    n = length(v)
    (s <= 1 || n < s) && return v
    m = n ÷ s
    out = Vector{UInt8}(undef, n)
    for j in 0:(s - 1)
        base = j * m
        for i in 0:(m - 1)
            out[i * s + j + 1] = v[base + i + 1]
        end
    end
    for i in (m * s):(n - 1)
        out[i + 1] = v[i + 1]
    end
    return out
end

"Reverse the filter pipeline for one chunk. Filters are applied in order on the way in."
function decodechunk(f::H5File, oi::ObjInfo, ref::ChunkRef, rawlen::Int)
    bytes = f.buf[(ref.addr + 1):(ref.addr + ref.nbytes)]
    for i in oi.nfilters:-1:1
        iszero((ref.mask >> (i - 1)) & 1) || continue   # this filter was skipped for this chunk
        fid = oi.filter_ids[i]
        if fid == FILTER_DEFLATE
            bytes = inflate(bytes, rawlen)
        elseif fid == FILTER_SHUFFLE
            bytes = unshuffle(bytes, oi.filter_cd1[i])
        else
            # Joined by hand: `string` of mixed arguments is not resolvable in a trimmed build.
            error("unsupported HDF5 filter id " * string(fid))
        end
    end
    return bytes
end

"""
Set every element, for a dataset with chunks that were never written. MATLAB leaves such chunks
in an array grown through `matfile`, and reads them as zeros.
"""
function fillholes!(out::Array, oi::ObjInfo)
    oi.fill_nonzero && error("parts of this variable were never written, and stand for a value other than zero")
    return fill!(out, zero(eltype(out)))
end
fillholes!(::Array{MatRef}, ::ObjInfo) = error("some items of this cell array have never been written")

"""
Fill `out` from chunked storage. `out` is indexed in HDF5's own element order, the same
order the contiguous path uses, so the MATLAB array comes out without a transpose.
"""
function readchunked!(out::Array{T, N}, f::H5File, oi::ObjInfo) where {T, N}
    nd = oi.nd
    sz = storedsize(T)
    # HDF5 stores one chunk dimension per dataspace dimension plus a trailing element size.
    oi.chunk_ndl == nd + 1 || error("chunk dimensionality does not match the dataspace rank")

    dstride = Vector{Int}(undef, nd)
    cstride = Vector{Int}(undef, nd)
    a = 1
    b = 1
    for k in nd:-1:1
        dstride[k] = a
        a *= oi.dims[k]
        # HDF5 keeps a chunk below 4 GiB, and an `Int` may hold less.
        0 < oi.chunk_dims[k] <= min(Int64(typemax(UInt32)), typemax(Int) ÷ sz) ÷ b || error("this file is damaged: the shape of a chunk is impossible")
        cstride[k] = b
        b *= oi.chunk_dims[k]
    end
    cn = b                       # elements in a whole chunk
    rawlen = cn * sz
    rowlen = iszero(nd) ? 1 : oi.chunk_dims[nd]

    # Every element must come from some chunk or be filled. An uninitialised hole reads as
    # whatever the heap held.
    refs = oi.chunk_btree < 0 ? ChunkRef[] : chunkrefs(f, oi.chunk_btree, oi.chunk_ndl)
    whole = 1
    for k in 1:nd
        whole *= cld(oi.dims[k], oi.chunk_dims[k])
    end
    arrived = falses(whole)
    for ref in refs
        i = 0
        inside = true
        for k in 1:nd
            # A chunk starts on a multiple of the chunk shape. Without this the index
            # arithmetic below can land outside the array.
            (ref.off[k] >= 0 && iszero(mod(ref.off[k], oi.chunk_dims[k]))) ||
                error("a chunk starts at ", ref.off[k], ", which is not a chunk boundary")
            inside &= ref.off[k] < oi.dims[k]
            i = i * cld(oi.dims[k], oi.chunk_dims[k]) + ref.off[k] ÷ oi.chunk_dims[k]
        end
        inside || continue
        arrived[i + 1] && error("this file is damaged: two chunks of a variable are for the same place")
        arrived[i + 1] = true
    end
    all(arrived) || fillholes!(out, oi)

    for ref in refs
        bytes = decodechunk(f, oi, ref, rawlen)
        length(bytes) >= rawlen || error("decoded chunk is shorter than the chunk extent")
        # Elements along the last dimension are next to each other in the chunk and in the
        # array, so they are copied a run at a time. A chunk at the edge of the dataset is
        # stored whole and padded; what lies past the dataset extent is left out.
        run = iszero(nd) ? 1 : min(oi.chunk_dims[nd], oi.dims[nd] - ref.off[nd])
        for row in 0:rowlen:(cn - 1)
            gidx = iszero(nd) ? 0 : ref.off[nd]
            inside = run > 0
            for k in 1:(nd - 1)
                gk = ref.off[k] + (row ÷ cstride[k]) % oi.chunk_dims[k]
                inside &= gk < oi.dims[k]
                gidx += gk * dstride[k]
            end
            inside || continue
            for i in 0:(run - 1)
                out[gidx + i + 1] = readelem(T, bytes, (row + i) * sz)
            end
        end
    end
    return out
end
