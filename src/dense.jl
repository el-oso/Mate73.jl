# Groups with many members and variables with many attributes, as libhdf5 writes them.
#
# Past 8 of either, libhdf5 moves the link or attribute messages out of the object header into a
# fractal heap, and lists them in a version-2 B-tree ordered by a hash of the name. MATLAB itself
# does not write these, but HDF5.jl and MAT.jl do.

"Bytes needed to store a count up to `n`."
countwidth(n::Int) = (8 * sizeof(n) - leading_zeros(n) - 1) ÷ 8 + 1

"Error unless the 4 bytes at `off` spell the signature `sig`."
function checksig(buf::Vector{UInt8}, off::Int, sig::NTuple{4, UInt8}, what::String)
    (off >= 0 && sigat(buf, off, sig)) || error("expected ", what, " at offset ", off)
    return nothing
end

"""
The parts of a fractal heap needed to find an object in it. The heap is one address range cut
into blocks: rows of `width` blocks, where the first 2 rows hold blocks of `first` bytes and
every later row holds blocks of twice the size of the row before.
"""
struct FractalHeap
    offwidth::Int      # bytes of an offset into the heap
    lenwidth::Int      # bytes of an object's length
    width::Int
    first::Int
    maxdirect::Int     # a larger block is an indirect one, itself cut into rows
    huge::Int          # B-tree of the objects too large for a block, or -1
    root::Int
    rootrows::Int      # 0 when the root is a direct block
    checksummed::Bool  # whether direct blocks carry a checksum; indirect ones always do
    checked::Set{Int}  # blocks whose checksum has been compared
end

function FractalHeap(f::H5File, addr::Int)
    buf = f.buf
    h = foff(f, addr)
    checksig(buf, h, (0x46, 0x52, 0x48, 0x50), "a fractal heap")   # "FRHP"
    # Signature to the largest managed object: 14 bytes; then 12 lengths and addresses.
    p = h + 14 + 10 * f.lsize + 2 * f.osize
    stop = p + 2 + 2 * f.lsize + 2 + 2 + f.osize + 2
    iszero(readuint(buf, h + 7, 2)) || error("this file compresses a list of names, which is not read")
    checkblock(buf, h, stop, "a fractal heap")
    maxobject = readint(buf, h + 10, 4)
    width = readint(buf, p, 2)
    first = readint(buf, p + 2, f.lsize)
    maxdirect = readint(buf, p + 2 + f.lsize, f.lsize)
    bits = readint(buf, p + 2 + 2 * f.lsize, 2)
    q = p + 2 + 2 * f.lsize + 4
    (ispow2(width) && ispow2(first) && ispow2(maxdirect) && first <= maxdirect && trailing_zeros(maxdirect) <= 32) ||
        error("a fractal heap has blocks of an impossible size")
    return FractalHeap(
        cld(bits, 8), min(cld(trailing_zeros(maxdirect), 8), countwidth(maxobject)), width, first,
        maxdirect, readaddr(buf, h + 14 + f.lsize, f.osize), readaddr(buf, q, f.osize), readint(buf, q + f.osize, 2),
        !iszero(buf[h + 10] & 0x02), Set{Int}(),
    )
end

"""
Compare the checksum of the heap block of `size` bytes at `b`. The 4 bytes at `at` hold it, and
count as zeros in the sum over a direct block.
"""
function checkheapblock(buf::Vector{UInt8}, h::FractalHeap, b::Int, size::Int, at::Int)
    b in h.checked && return nothing
    (b + size <= length(buf) && at + 4 <= b + size) || error("a heap block runs past the end of the file")
    block = buf[(b + 1):(b + size)]
    block[(at - b + 1):(at - b + 4)] .= 0x00
    # An indirect block ends with its checksum, which is not part of the sum.
    n = at + 4 == b + size ? size - 4 : size
    checksum(block, 0, n) == readuint(buf, at, 4) ||
        error("a heap block is damaged: its running total does not match its bytes")
    push!(h.checked, b)
    return nothing
end

"File offset of the `len` bytes at `off` of the heap's own address range."
function heapoffset(f::H5File, h::FractalHeap, off::Int, len::Int)
    buf = f.buf
    block = h.root
    indirect = h.rootrows > 0
    rows = h.rootrows
    size = h.first
    # An indirect block holds only blocks smaller than itself, so this many steps are enough.
    for _ in 1:64
        block >= 0 || break
        b = foff(f, block)
        head = 5 + f.osize + h.offwidth       # signature, version, heap address, own offset
        if !indirect
            checksig(buf, b, (0x46, 0x48, 0x44, 0x42), "a heap block")   # "FHDB"
            h.checksummed && checkheapblock(buf, h, b, size, b + head)
            off + len <= size || break
            return b + off
        end
        checksig(buf, b, (0x46, 0x48, 0x49, 0x42), "a heap block list")  # "FHIB"
        stop = head + rows * h.width * f.osize
        checkheapblock(buf, h, b, stop + 4, b + stop)
        size = h.first
        rowbytes = h.width * size
        row = 0
        while off >= rowbytes
            off -= rowbytes
            row += 1
            # Rows 0 and 1 hold blocks of the same size.
            row > 1 && (size *= 2)
            rowbytes = h.width * size
            row < rows || error("a list of names points outside its heap")
        end
        col, off = divrem(off, size)
        block = readaddr(buf, b + head + (row * h.width + col) * f.osize, f.osize)
        indirect = size > h.maxdirect
        # The rows of a block double in size, so its own size says how many it has.
        rows = trailing_zeros(size) - trailing_zeros(h.width * h.first) + 1
    end
    return error("a list of names points outside its heap")
end

"File offset of the message that the heap ID of `idlen` bytes at `p` names."
function heapobject(f::H5File, h::FractalHeap, p::Int, idlen::Int)
    buf = f.buf
    # Bits 4 and 5 say where the object is: 0 in the heap's blocks, 1 by itself in the file.
    kind = (buf[p + 1] >> 4) & 0x03
    kind <= 1 || error("this file stores a name in a way that is not read")
    if isone(kind)
        h.huge >= 0 || error("a heap lists its large objects in no index")
        id = readuint(buf, p + 1, min(idlen - 1, 8))
        # A record is the address of the object, its length, then its number.
        for r in treerecords(f, h.huge, 1)
            readuint(buf, r + f.osize + f.lsize, f.lsize) == id || continue
            at = foff(f, readaddr(buf, r, f.osize))
            (at >= 0 && readint(buf, r + f.osize, f.lsize) <= length(buf) - at) ||
                error("a large object of a heap runs past the end of the file")
            return at
        end
        error("a large object of a heap is missing from its index")
    end
    off = readint(buf, p + 1, h.offwidth)
    len = readint(buf, p + 1 + h.offwidth, h.lenwidth)
    at = heapoffset(f, h, off, len)
    at + len <= length(buf) || error("a list of names runs past the end of the file")
    return at
end

"""
Append the members of a group whose links are in the heap at `heap`, listed by the version-2
B-tree at `btree`. The tree is ordered by a hash, which means nothing to a reader, so they are
given in the order of their names, as MATLAB's own groups are.
"""
function denselinks!(names::Vector{String}, addrs::Vector{Int}, f::H5File, heap::Int, btree::Int)
    btree >= 0 || error("a group lists its names in no index")
    h = FractalHeap(f, heap)
    found = Tuple{String, Int}[]
    for r in treerecords(f, btree, 5)
        # A record is a hash of the name, then the heap ID of the link.
        push!(found, readlink(f, heapobject(f, h, r + 4, 7)))
    end
    sort!(found; by = first)
    for (name, target) in found
        push!(names, name)
        push!(addrs, target)
    end
    return nothing
end

"Decode the attributes in the heap at `heap`, listed by the version-2 B-tree at `btree`."
function denseattributes!(a::ObjAcc, f::H5File, heap::Int, btree::Int)
    btree >= 0 || error("a variable lists its attributes in no index")
    h = FractalHeap(f, heap)
    for r in treerecords(f, btree, 8)
        # A record is the heap ID of the attribute, its flags, its place in order, then a hash.
        iszero(f.buf[r + 9] & 0x02) ||
            error("this file shares an object header message, which is not read")
        handle_attribute!(a, f, heapobject(f, h, r, 8))
    end
    return nothing
end

"The file offset of every record of the version-2 B-tree at `btree`, which must be of type `type`."
function treerecords(f::H5File, btree::Int, type::Int)
    buf = f.buf
    t = foff(f, btree)
    checksig(buf, t, (0x42, 0x54, 0x48, 0x44), "a B-tree")                # "BTHD"
    checkblock(buf, t, t + 16 + f.osize + 2 + f.lsize, "a B-tree")
    buf[t + 6] == type || error("expected a B-tree of type ", type, ", not ", Int(buf[t + 6]))
    nodesize = readint(buf, t + 6, 4)
    recsize = readint(buf, t + 10, 2)
    depth = readint(buf, t + 12, 2)
    total = readint(buf, t + 16 + f.osize + 2, f.lsize)
    (recsize > 4 && nodesize > 10 + recsize && depth <= 32) || error("a B-tree has an impossible shape")

    # A child pointer holds an address, the child's record count, and, above the lowest inner
    # level, the count of everything below it. Those two widths follow from the node size.
    leafmax = (nodesize - 10) ÷ recsize
    countsize = countwidth(leafmax)
    totalsize = zeros(Int, depth + 1)         # for children at each level, leaves first
    below = leafmax
    for level in 1:depth
        ptr = f.osize + countsize + totalsize[level]
        most = (nodesize - 10 - ptr) ÷ (recsize + ptr)
        below = (most + 1) * below + most
        totalsize[level + 1] = countwidth(below)
    end

    found = Int[]
    visits = 0
    # (address, record count, level); a leaf is level 0.
    todo = Tuple{Int, Int, Int}[]
    root = readaddr(buf, t + 16, f.osize)
    root >= 0 && push!(todo, (root, readint(buf, t + 16 + f.osize, 2), depth))
    while !isempty(todo)
        visits += 1
        checkvisits(visits, buf)
        addr, n, level = pop!(todo)
        node = foff(f, addr)
        if iszero(level)
            checksig(buf, node, (0x42, 0x54, 0x4c, 0x46), "a B-tree leaf") # "BTLF"
        else
            checksig(buf, node, (0x42, 0x54, 0x49, 0x4e), "a B-tree node") # "BTIN"
        end
        ptr = iszero(level) ? 0 : f.osize + countsize + totalsize[level]
        kids = iszero(level) ? 0 : n + 1
        checkblock(buf, node, node + 6 + n * recsize + kids * ptr, "a B-tree node")
        length(found) + n <= total || error("a B-tree holds more records than it says")
        for i in 0:(n - 1)
            push!(found, node + 6 + i * recsize)
        end
        for i in 0:(kids - 1)
            p = node + 6 + n * recsize + i * ptr
            child = readaddr(buf, p, f.osize)
            child >= 0 || error("a B-tree node is missing a child")
            push!(todo, (child, readint(buf, p + f.osize, countsize), level - 1))
        end
    end
    length(found) == total ||
        error("a B-tree holds ", length(found), " records, not the ", total, " it says")
    return found
end
