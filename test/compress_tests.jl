# Compressed output. The chunk index is this package's own code, so the files are read through
# libhdf5 as well as through the reader here.

@testitem "large arrays are stored in compressed chunks" begin
    using Mate73: matwrite
    using HDF5

    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        a = zeros(1000, 1000)
        matwrite(path, "a" => a, "small" => [1.0 2.0])
        @test filesize(path) < sizeof(a) ÷ 20
        h5open(path) do h
            p = HDF5.get_create_properties(h["a"])
            @test p.layout == :chunked
            @test collect(p.filters) == [HDF5.Filters.Shuffle(), HDF5.Filters.Deflate(3)]
            # A chunk index costs more than a small array does.
            @test HDF5.get_create_properties(h["small"]).layout == :contiguous
        end
    end
end

@testitem "compressed arrays read back through libhdf5 and through this reader" begin
    using Mate73: matwrite, matopen, matread
    using MAT

    ramp(T, dims...) = T[T(mod(i, 100)) for i in LinearIndices(dims)]
    arrays = [
        "tall" => ramp(Float64, 100_003, 2),       # a column is split, with a partial chunk
        "wide" => ramp(Float64, 2, 100_003),
        "row" => ramp(Int16, 1, 200_001),
        "cube" => ramp(Float32, 37, 41, 43),       # splits inside the last dimension
        "slabs" => ramp(Int32, 300, 101, 3),       # splits inside the middle one
        "hyper" => ramp(UInt8, 17, 19, 23, 29),
        "deep" => ramp(Float64, 3000, 1500),       # more chunks than one index node holds
        "flags" => [iszero(mod(i * j, 7)) for i in 1:500, j in 1:301],
        # Repeated and random parts, so some chunks are stored compressed and some are not.
        "mixed" => [i <= 20_000 ? UInt64(7) : UInt64(hash(i)) for i in 1:40_000, _ in 1:1],
    ]
    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        text = repeat("hello wörld ", 5000)
        nested = (x = zeros(200, 200), c = (zeros(9000, 1), "b"))
        matwrite(path, Dict{String, Any}(arrays..., "text" => text, "s" => nested))
        theirs = MAT.matread(path)
        f = matopen(path)
        for (name, a) in arrays
            @testset "$name" begin
                @test theirs[name] == a
                @test matread(f, name, typeof(a)) == a
            end
        end
        @test theirs["text"] == text
        @test matread(f, "text", String) == text
        @test theirs["s"]["x"] == zeros(200, 200)
        @test theirs["s"]["c"][1] == zeros(9000, 1)
    end
end

@testitem "part of a compressed array is found through the index" begin
    using Mate73: matwrite
    using HDF5

    # Reading a slice makes libhdf5 search the index by key, where a whole read only walks it.
    a = Float64[mod(i + 3j, 1000) for i in 1:3000, j in 1:1500]
    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        matwrite(path, "a" => a)
        h5open(path) do h
            for (i, j) in ((1:3000, 1:1), (17:19, 700:760), (2999:3000, 1499:1500))
                @test h["a"][i, j] == a[i, j]
            end
        end
    end
end

@testitem "compression never makes a file larger, and can be turned off" begin
    using Mate73: matwrite, MatWriter, matread
    using Random: Xoshiro

    mktempdir() do dir
        write_with(w, a, name) = matwrite(joinpath(dir, name), push!(w, "a", a))
        noise = rand(Xoshiro(1), UInt64, 300, 300)
        smooth = zeros(300, 300)
        for (a, same) in ((noise, true), (smooth, false))
            on = write_with(MatWriter(), a, "on.mat")
            off = write_with(MatWriter(compress = false), a, "off.mat")
            @test (filesize(on) == filesize(off)) == same
            @test filesize(on) <= filesize(off)
            @test matread(on)["a"] == matread(off)["a"] == a
        end
    end
end

@testitem "the chunk index grows as many levels as it needs" begin
    using Mate73: Chunks, chunkindex, chunkindexsize, chunkrefs, H5File

    for n in (1, 64, 65, 4096, 4097)
        c = Chunks([n * 8, 8], [8, 8], fill(10, n), zeros(Int, n))
        index = chunkindex(c, 0, 0)
        @test length(index) == chunkindexsize(c)
        root = length(index) - (24 + 64 * 8 + 65 * 24)
        refs = sort!(chunkrefs(H5File(index, 0, 8, 8, 0, 0), root, 2); by = r -> r.off)
        @test [r.off for r in refs] == [[8 * (i - 1), 0] for i in 1:n]
        @test [r.addr for r in refs] == [10 * (i - 1) for i in 1:n]
    end
end

@testitem "each chunk is encoded the way that suits it" begin
    using Mate73: deflated, matwrite, matread, SKIP_SHUFFLE
    using MAT, Random

    rng = Xoshiro(1)
    n = 8192                                    # doubles in one chunk
    noise(k) = randn(rng, n, k)
    wave = repeat(randn(rng, 512), 16)          # repeats 4096 bytes apart
    arrays = [
        # name, array, the most of its size it may take, whether its first chunk is shuffled
        ("noise", noise(40), 0.92, true),
        ("steps", [0.001 * (i + n * j) for i in 1:n, j in 0:39], 0.1, true),
        ("rounded", round.(noise(40), digits = 1), 0.3, false),
        # Identical columns, further apart than a look at part of a chunk would see.
        ("columns", repeat(randn(rng, 1000), 1, 1000), 0.15, false),
        # Repeats that start while a choice made on noise still holds.
        ("turns", hcat([j % 16 == 1 ? noise(1) : wave for j in 1:64]...), 0.2, true),
    ]
    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        for (name, a, limit, shuffled) in arrays
            @testset "$name" begin
                matwrite(path, "a" => a)
                @test filesize(path) < limit * sizeof(a)
                @test matread(path)["a"] == a
                @test MAT.matread(path)["a"] == a
                raw = collect(reinterpret(UInt8, vec(a)))
                _, c = deflated(raw, collect(reverse(size(a))), 8)
                @test iszero(c.masks[1] & SKIP_SHUFFLE) == shuffled
            end
        end
    end
end
