# Shapes of file that are valid but that the small fixtures do not hold.

@testitem "groups of any size read as MAT.jl writes them" begin
    using Mate73
    import MAT, HDF5

    mktempdir() do dir
        path = joinpath(dir, "many.mat")
        # 8 members fit in the group's header, more go to a heap; 5000 need inner index nodes.
        for n in (8, 9, 300, 5000)
            d = Dict{String, Any}("v$(i)_" * "x"^(i % 40) => Float64(i) for i in 1:n)
            MAT.matwrite(path, d)
            f = matopen(path)
            @test sort(keys(f)) == sort!(collect(keys(d)))
            @test all(matread(f, k, Float64) == v for (k, v) in d)
        end
        s = Dict{String, Any}("f$i" => Float64(i) for i in 1:20)
        MAT.matwrite(path, Dict{String, Any}("s" => s, "c" => Any[1.0, "b"]))
        d = matread(path)
        @test Dict(k => only(v) for (k, v) in d["s"]) == s
        @test d["c"][2] == "b"

        # Damage inside the heap or the index is an error, not a missing name.
        MAT.matwrite(path, Dict{String, Any}("v$i" => 1.0 for i in 1:50))
        good = read(path)
        for sig in ("FRHP", "BTHD", "BTLF")
            at = first(findfirst(codeunits(sig), good))
            bad = copy(good)
            bad[at + 12] ⊻= 0x01
            write(path, bad)
            @test_throws ErrorException matopen(path)
        end
    end
end

@testitem "complex numbers read as MAT.jl writes them" begin
    using Mate73
    import MAT

    path = joinpath(mktempdir(), "z.mat")
    for T in (ComplexF64, ComplexF32)
        z = T[1 + 2im 3 - 4im 0.5im]
        MAT.matwrite(path, Dict{String, Any}("z" => z))
        @test matread(path)["z"] == z
        @test matread(matopen(path), "z", Matrix{T}) == z
    end
end

@testitem "every fixture reads whole" begin
    using Mate73

    dir = joinpath(@__DIR__, "fixtures", "v7.3")
    unread = Dict("sparse.mat" => "is sparse")
    for name in readdir(dir)
        endswith(name, ".mat") || continue
        @testset "$name" begin
            if haskey(unread, name)
                @test_throws unread[name] matread(joinpath(dir, name))
            else
                @test !isempty(matread(joinpath(dir, name)))
            end
        end
    end
    d = matread(joinpath(dir, "empty_struct_arrays.mat"))
    @test [size(d[k]) for k in ("s00", "s01", "s10")] == [(0, 0), (0, 1), (1, 0)]
    @test all(v -> v isa Matrix{<:AbstractDict{String, Any}}, values(d))
end

@testitem "objects from before metadata version 4 read" begin
    using Mate73
    import MAT

    path = joinpath(@__DIR__, "fixtures", "v7.3", "function_handles.mat")
    f = matopen(path)
    h = matread(f, "anonymous")["function_handle"]
    @test h["function"] == MAT.matread(path)["anonymous"].d["function_handle"]["function"]
end

@testitem "an empty array is checked against the type asked for" begin
    using Mate73

    path = joinpath(mktempdir(), "e.mat")
    matwrite(path, "t" => "", "i" => zeros(Int8, 0, 0), "c" => zeros(0, 1), "x" => Any[])
    f = matopen(path)
    @test_throws "is a MATLAB char" matread(f, "t", Matrix{Float64})
    @test_throws "is a MATLAB int8" matread(f, "i", Matrix{Bool})
    @test_throws "is a MATLAB double" matread(f, "c", Matrix{MatRef})
    @test matread(f, "c", Vector{Float64}) == Float64[]
    @test_throws "has rank 2" matread(f, "i", Vector{Int8})
    @test matread(f, "t") == ""

    # An array marked empty whose dimensions are not: `zeros(0, 1)` made to say 3x1.
    bytes = read(path)
    at = first(findfirst(reinterpret(UInt8, Int64[0, 1]), bytes))
    bytes[at] = 0x03
    write(path, bytes)
    @test_throws "marked empty" matread(matopen(path), "c", Matrix{Float64})
end

@testitem "damaged files stop with an error that says so" begin
    using Mate73
    using Mate73: millisecondsdate, chunkrefs, chunkindex, Chunks, H5File

    dir = mktempdir()
    bytes = read(joinpath(@__DIR__, "fixtures", "v7.3", "array.mat"))
    path = joinpath(dir, "cut.mat")
    for n in (600, 2000, length(bytes) - 1)
        write(path, bytes[1:n])
        @test_throws "cut short" matopen(path)
    end

    # An inner index node whose child is itself.
    index = chunkindex(Chunks([65 * 8, 8], [8, 8], fill(10, 65), zeros(Int, 65)), 0, 0)
    root = 2 * (length(index) ÷ 3)
    index[(root + 24 + 24 + 1):(root + 24 + 24 + 8)] = reinterpret(UInt8, [Int64(root)])
    @test_throws "leads back to itself" chunkrefs(H5File(index, 0, 8, 8, 0, 0), root, 2)

    @test_throws "NaT" millisecondsdate(NaN)
end

@testitem "a second chunk for the same place is refused" begin
    using Mate73
    import HDF5

    path = joinpath(mktempdir(), "twice.h5")
    HDF5.h5open(path, "w") do h
        h["x", chunk = (8000,)] = ones(16000)
    end
    bytes = read(path)
    # The second key of the index: its size and mask, then the offset 8000.
    key = reinterpret(UInt8, [UInt64(64000), UInt64(8000)])
    at = last(findfirst(key, bytes)) - 7
    bytes[at:(at + 7)] .= 0x00
    write(path, bytes)
    @test_throws "same place" matread(matopen(path), "x", Vector{Float64})
end

@testitem "groups that lost members, and files in the newest format, read whole" begin
    using Mate73
    import HDF5

    path = joinpath(mktempdir(), "g.h5")
    newest = (:latest, :latest)
    # Deleting leaves empty messages between the links that stay.
    for n in (20, 300), bounds in ((:earliest, :latest), newest)
        HDF5.h5open(path, "w"; libver_bounds = bounds) do h
            g = HDF5.create_group(h, "g"; track_order = true)
            foreach(i -> g["v$i"] = i, 1:n)
            foreach(i -> HDF5.delete_object(g, "v$i"), 4:n)
            foreach(i -> g["again$i"] = i, 1:3)
        end
        f = matopen(path)
        @test sort(matkeys(f, "g")) == ["again1", "again2", "again3", "v1", "v2", "v3"]
    end

    z = [1.0 + 2im 3.0 - 4im]
    HDF5.h5open(path, "w"; libver_bounds = newest) do h
        h["z"] = z
        foreach(i -> h["variable_$i"] = i, 1:1000)
    end
    f = matopen(path)
    @test length(keys(f)) == 1001
    @test matread(f, "z", Matrix{ComplexF64}) == z

    # One bit inside a heap block, which only the block's own checksum can tell.
    bytes = read(path)
    at = first(findfirst(codeunits("variable_500"), bytes))
    bytes[at] ⊻= 0x01
    write(path, bytes)
    @test_throws "damaged" matopen(path)
end

@testitem "a heap with impossible block sizes is refused" begin
    using Mate73
    using Mate73: checksum
    import HDF5

    path = joinpath(mktempdir(), "h.h5")
    HDF5.h5open(path, "w") do h
        foreach(i -> h["v$i"] = i, 1:100)
    end
    bytes = read(path)
    h = first(findfirst(codeunits("FRHP"), bytes)) - 1
    p = h + 14 + 12 * 8                        # the width, then the two block sizes
    bytes[(p + 3):(p + 18)] = reinterpret(UInt8, [Int64(2)^62, Int64(2)^62])
    stop = p + 2 + 16 + 4 + 8 + 2
    bytes[(stop + 1):(stop + 4)] = reinterpret(UInt8, [UInt32(checksum(bytes, h, stop - h))])
    write(path, bytes)
    @test_throws "impossible size" matopen(path)
end

@testitem "arrays of up to 32 dimensions read back" begin
    using Mate73
    import MAT

    path = joinpath(mktempdir(), "nd.mat")
    for n in (9, 12, 32)
        a = reshape(collect(1.0:16.0), ntuple(k -> k in (2, 5, 7, n) ? 2 : 1, n))
        matwrite(path, "a" => a)
        @test matread(path)["a"] == a
        @test matread(matopen(path), "a", Array{Float64, n}) == a
        @test MAT.matread(path)["a"] == a
    end
end

@testitem "any damage is reported as damage" begin
    using Mate73, Random
    import MAT

    rng = Xoshiro(7)
    dir = mktempdir()
    ours, theirs = joinpath(dir, "ours.mat"), joinpath(dir, "theirs.mat")
    matwrite(ours, "a" => zeros(300, 300), "s" => (b = 1.0, a = "x"), "c" => (1.0, [1 + 2im]))
    MAT.matwrite(theirs, Dict{String, Any}("v$i" => Float64(i) for i in 1:40))
    fixtures = joinpath(@__DIR__, "fixtures", "v7.3")
    files = [ours, theirs, joinpath(fixtures, "struct.mat"), joinpath(fixtures, "user_defined_classdefs.mat")]
    other = Set{Any}()
    for file in files
        good = read(file)
        for _ in 1:300
            bad = copy(good)
            for _ in 1:rand(rng, 1:3)
                bad[rand(rng, 513:length(bad))] = rand(rng, UInt8)
            end
            path = joinpath(dir, "bad.mat")
            write(path, bad)
            try
                matread(path)
            catch e
                e isa ErrorException || push!(other, (basename(file), typeof(e)))
            end
        end
    end
    @test isempty(other)
end
