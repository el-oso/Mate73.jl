# Files that are damaged, unusual, or written by something other than MATLAB. The package
# prefers an error to a value it cannot stand behind, so each of these must stop rather than
# hand back numbers that look real.
#
# HDF5.jl writes the awkward cases. It drives the same C library MAT.jl does, and it can write
# shapes MATLAB never writes.

@testsnippet Strict begin
    using Mate73
    import HDF5

    "Write one file with HDF5.jl. `setup` is handed the open file to fill."
    function h5file(setup, dir, name)
        path = joinpath(dir, name)
        HDF5.h5open(setup, path, "w")
        return path
    end
end

@testitem "a damaged object header is refused, not read" setup = [Strict] begin
    using Mate73: matwrite

    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        matwrite(path, "a" => [1.0 2.0; 3.0 4.0])
        bytes = read(path)

        # The running total covers the header, so one changed byte anywhere in it must fail.
        # Byte 600 is inside the first object header, past the 512-byte block and the
        # superblock.
        bytes[600] ⊻= 0xff
        bad = joinpath(dir, "bad.mat")
        write(bad, bytes)
        @test_throws "running total" matopen(bad)
    end
end

@testitem "a damaged superblock is refused, not read" setup = [Strict] begin
    using Mate73: matwrite

    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        matwrite(path, "a" => [1.0])
        bytes = read(path)
        # The end-of-file address, inside the superblock's own running total.
        bytes[513 + 30] ⊻= 0xff
        bad = joinpath(dir, "bad.mat")
        write(bad, bytes)
        @test_throws "running total" matopen(bad)
    end
end

@testitem "chunks never written read as zeros, and only as zeros" setup = [Strict] begin
    import HDF5

    mktempdir() do dir
        # Space is allocated chunk by chunk, and only one chunk is written, so 75 of the 100
        # elements were never stored. MATLAB leaves such chunks in an array grown by `matfile`.
        function holes(name; opts...)
            return h5file(dir, name) do io
                d = HDF5.create_dataset(
                    io, "a", HDF5.datatype(Float64), HDF5.dataspace((10, 10));
                    chunk = (5, 5), alloc_time = :incremental, opts...,
                )
                d[1:5, 1:5] = ones(5, 5)
                HDF5.create_dataset(
                    io, "none", HDF5.datatype(Int32), HDF5.dataspace((10, 10));
                    chunk = (5, 5), alloc_time = :incremental,
                )
            end
        end
        want = zeros(10, 10)
        want[1:5, 1:5] .= 1
        f = matopen(holes("holes.h5"))
        @test matread(f, "a", Matrix{Float64}) == want
        @test matread(f, "none", Matrix{Int32}) == zeros(Int32, 10, 10)

        f = matopen(holes("filled.h5"; fill_value = 7.0))
        @test_throws "other than zero" matread(f, "a", Matrix{Float64})
    end
end

@testitem "numbers stored the other way round are refused" setup = [Strict] begin
    mktempdir() do dir
        path = h5file(dir, "be.h5") do io
            d = HDF5.create_dataset(
                io, "a", HDF5.Datatype(HDF5.API.H5T_IEEE_F64BE), HDF5.dataspace((1, 2)),
            )
            HDF5.write_dataset(d, HDF5.datatype(Float64), [1.0 2.0])
        end
        f = matopen(path)
        @test_throws "most significant byte first" matread(f, "a", Matrix{Float64})
    end
end

@testitem "a chunk that inflates to the wrong size is refused" setup = [Strict] begin
    using Mate73: inflate
    import ChunkCodecLibZlib as Z

    # The compressor reports the size it produced; a buffer of the wrong size is not a
    # readable chunk either way round.
    src = Z.encode(Z.ZlibEncodeOptions(), collect(0x00:0x63))
    @test length(inflate(src, 100)) == 100
    @test_throws "chunk" inflate(src, 50)
    @test_throws "not the 1000 bytes" inflate(src, 1000)
end

@testitem "the writer refuses what MATLAB cannot read back" setup = [Strict] begin
    using Mate73: matwrite, MatWriter

    dir = mktempdir()
    @test_throws "already written here" matwrite(
        joinpath(dir, "dup.mat"), "a" => 1.0, "a" => 2.0
    )
    @test_throws "may not hold" push!(MatWriter(), "a/b", 1.0)
    # Int128 has no MATLAB class, so no method takes it.
    @test_throws "cannot write a value of type Int128" push!(MatWriter(), "a", Int128[1])
end

@testitem "libhdf5 opens the empty arrays this package writes" setup = [Strict] begin
    using Mate73: matwrite
    import MAT

    # A dataset of 0 bytes is not something the HDF5 C library will open. MATLAB stores the
    # dimensions instead, which is also how the shape survives.
    mktempdir() do dir
        path = joinpath(dir, "empty.mat")
        matwrite(path, "e" => zeros(0, 3), "s" => "", "z" => Int32[])

        d = MAT.matread(path)
        @test size(d["e"]) == (0, 3)
        @test isempty(d["s"])

        f = matopen(path)
        @test matsize(f, "e") == [0, 3]
        @test matread(f, "e", Matrix{Float64}) == zeros(0, 3)
        @test matread(f, "s", String) == ""
    end
end

@testitem "a struct with no fields is still a struct" setup = [Strict] begin
    using Mate73: matwrite

    # A group with no links carries only a link-info message, which is the one thing that
    # says it is a group and not a dataset.
    mktempdir() do dir
        path = joinpath(dir, "bare.mat")
        matwrite(path, "s" => NamedTuple())
        f = matopen(path)
        @test matkeys(f, "s") == String[]
        @test matread(f, "s") == Dict{String, Any}()
    end
end

@testitem "a scalar reads whatever rank the file gives it" setup = [Strict] begin
    import MAT

    # MAT.jl stores a Julia scalar as a rank-1 dataset; MATLAB stores it as 1x1. One value
    # is one value, so both must read as the number.
    mktempdir() do dir
        path = joinpath(dir, "scalars.mat")
        MAT.matwrite(path, Dict{String, Any}("n" => Int64(7), "x" => 2.5))
        f = matopen(path)
        @test matread(f, "n", Int64) === Int64(7)
        @test matread(f, "x", Float64) === 2.5
        # The same variables as the arrays they are stored as.
        @test matread(f, "n", Vector{Int64}) == [7]
    end
end

@testitem "the pairs form of matwrite handles more than two pairs" setup = [Strict] begin
    using Mate73: matwrite
    import MAT

    # Julia stops specialising trailing arguments past 2, which the generated method works
    # around. A plain loop would leave the name and value types unknown.
    mktempdir() do dir
        path = joinpath(dir, "pairs.mat")
        matwrite(
            path, "gain" => 2.5, "count" => Int64(7), "label" => "run 3",
            "flags" => [true false]
        )
        d = MAT.matread(path)
        @test d["gain"] == 2.5
        @test d["count"] == 7
        @test d["label"] == "run 3"
        @test d["flags"] == [true false]
    end
end
