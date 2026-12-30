@testitem "written files round-trip through this package" setup = [Fixtures] begin
    using Mate73: matwrite

    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        a = [1.0 3.0; 4.0 2.0]
        b = reshape(collect(1.0:24.0), 4, 3, 2)
        i32 = Int32[1 2 3; 4 5 6]
        flags = [true false; false true]
        matwrite(path, "a" => a, "b" => b, "i32" => i32, "flags" => flags, "label" => "hello wörld")

        f = matopen(path)
        @test sort(keys(f)) == ["a", "b", "flags", "i32", "label"]
        @test matread(f, "a", Matrix{Float64}) == a
        @test matread(f, "b", Array{Float64, 3}) == b
        @test matread(f, "i32", Matrix{Int32}) == i32
        @test matread(f, "flags", Matrix{Bool}) == flags
        @test matread(f, "label", String) == "hello wörld"
        @test matsize(f, "b") == [4, 3, 2]
    end
end

@testitem "libhdf5 reads what this package writes" setup = [Fixtures] begin
    using Mate73: matwrite
    import MAT

    # The real acceptance test. libhdf5 verifies the superblock and object header checksums,
    # so a wrong one is rejected here rather than silently tolerated, and MAT.jl on top of it
    # reconstructs the MATLAB classes from the attributes.
    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        a = [1.0 3.0; 4.0 2.0]
        b = reshape(collect(1.0:24.0), 4, 3, 2)
        i32 = Int32[1 2 3; 4 5 6]
        flags = [true false; false true]
        matwrite(path, "a" => a, "b" => b, "i32" => i32, "flags" => flags, "label" => "hello wörld")

        d = MAT.matread(path)
        @test sort(collect(keys(d))) == ["a", "b", "flags", "i32", "label"]
        @test d["a"] == a
        @test d["b"] == b
        @test d["i32"] == i32
        @test d["flags"] == flags
        @test d["label"] == "hello wörld"
        @test eltype(d["flags"]) === Bool
        @test eltype(d["i32"]) === Int32
    end
end

@testitem "written files carry the MATLAB banner and a 512-byte user block" setup = [Fixtures] begin
    using Mate73: matwrite

    mktempdir() do dir
        path = joinpath(dir, "out.mat")
        matwrite(path, "x" => [1.0])
        bytes = read(path)
        @test startswith(String(bytes[1:20]), "MATLAB 7.3 MAT-file")
        # Version 0x0200 and the endian mark, which MATLAB recognizes the format by. Neither
        # libhdf5 nor MAT.jl needs them, so reading the file back does not cover them.
        @test bytes[125:128] == UInt8[0x00, 0x02, 0x49, 0x4d]
        # The HDF5 signature sits after the user block, which is what makes the banner legal.
        @test bytes[513:520] == UInt8[0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a]
    end
end

@testitem "the writer refuses to emit a file it cannot describe" setup = [Fixtures] begin
    using Mate73: matwrite, MatWriter
    @test_throws "nothing to write" matwrite(joinpath(mktempdir(), "empty.mat"), MatWriter())
end

@testitem "a named tuple writes a struct and a tuple writes a cell" setup = [Fixtures] begin
    using Mate73: matwrite
    import MAT

    mktempdir() do dir
        path = joinpath(dir, "nested.mat")
        matwrite(
            path,
            "cfg" => (gain = 2.5, mode = "fast", limits = (1.0, 10.0), inner = (n = Int32(7),)),
            "runs" => ([1.0 2.0], "second", (name = "third", ok = true)),
            "n" => 42,
        )

        # libhdf5 checks every header and then MAT.jl rebuilds the MATLAB classes, so a
        # struct, a cell and their nesting all have to be right for this to pass.
        d = MAT.matread(path)
        @test d["cfg"]["gain"] == 2.5
        @test d["cfg"]["mode"] == "fast"
        @test d["cfg"]["limits"] == Any[1.0 10.0]
        @test d["cfg"]["inner"]["n"] == 7
        @test d["runs"][1] == [1.0 2.0]
        @test d["runs"][2] == "second"
        @test d["runs"][3]["name"] == "third"
        @test d["runs"][3]["ok"] === true
        @test d["n"] == 42
    end
end

@testitem "this package reads back the structs and cells it writes" setup = [Fixtures] begin
    using Mate73: matwrite, MatRef

    mktempdir() do dir
        path = joinpath(dir, "nested.mat")
        matwrite(
            path,
            "cfg" => (gain = 2.5, mode = "fast", limits = (1.0, 10.0)),
            "runs" => ([1.0 2.0], "second"),
        )

        f = matopen(path)
        @test matkeys(f, "cfg") == ["gain", "mode", "limits"]
        @test matread(f, "cfg/gain", Matrix{Float64}) == fill(2.5, 1, 1)
        @test matread(f, "cfg/mode", String) == "fast"

        items = matread(f, "cfg/limits", Matrix{MatRef})
        @test size(items) == (1, 2)
        @test matread(f, items[1], Matrix{Float64}) == fill(1.0, 1, 1)
        @test matread(f, items[2], Matrix{Float64}) == fill(10.0, 1, 1)

        runs = matread(f, "runs", Matrix{MatRef})
        @test matread(f, runs[1], Matrix{Float64}) == [1.0 2.0]
        @test matread(f, runs[2], String) == "second"
    end
end

@testitem "a named tuple survives a round trip through a file" setup = [Fixtures] begin
    using Mate73: matwrite

    # Both halves state their types, so a program built with juliac can write a result and
    # read it back without either step working the type out while it runs.
    mktempdir() do dir
        path = joinpath(dir, "result.mat")
        result = (gain = 2.5, count = Int64(7), label = "run 3")
        matwrite(path, "gain" => result.gain, "count" => result.count, "label" => result.label)

        back = @matload path begin
            gain::Float64
            count::Int64
            label::String
        end
        @test back == result
    end
end

@testitem "the cell contents live under a name MATLAB reserves" setup = [Fixtures] begin
    using Mate73: matwrite

    mktempdir() do dir
        path = joinpath(dir, "cells.mat")
        matwrite(path, "c" => (1.0, "two"))
        f = matopen(path)
        # The items a cell points at must still be reachable by name, or the file holds
        # objects no reader can walk to. It is not a variable, so it is not listed as one.
        @test length(setdiff(matkeys(f, "#refs#"), ["a"])) == 2
        @test keys(f) == ["c"]
    end
end

@testitem "a variable may not take one of MATLAB's own names" setup = [Fixtures] begin
    using Mate73: matwrite, MatWriter

    # Written, such a name would be read as the contents of a cell, not as a variable.
    @test_throws "MATLAB keeps the names" push!(MatWriter(), "#refs#", 1.0)
    @test_throws "MATLAB keeps the names" matwrite("unused.mat", "#x" => 1.0)
    @test_throws "MATLAB keeps the names" matwrite(
        "unused.mat", "a" => 1.0, "b" => 2.0, "#c" => 3.0,
    )
end

@testitem "an empty cell array is refused rather than written wrong" setup = [Fixtures] begin
    using Mate73: matwrite, MatWriter
    @test_throws "empty cell array" push!(MatWriter(), "c", ())
end

@testitem "a Dict writes a struct, and a whole Dict writes a file" setup = [Fixtures] begin
    using Mate73: matwrite
    import MAT

    mktempdir() do dir
        path = joinpath(dir, "dict.mat")
        d = Dict{String, Any}(
            "s" => Dict("a" => 1.0, "inner" => Dict(:n => Int32(7)), "none" => Dict{String, Any}()),
            "cell" => reshape(Any[1.0, [3.0 4.0], "two", Dict("x" => true)], 2, 2),
            "emptycell" => Matrix{Union{}}(undef, 0, 0),
            "chars" => ['a' 'b'; 'c' 'd'],
            "c" => 'x',
            "r" => 1:3,
            "bits" => trues(2, 2),
        )
        matwrite(path, d)

        # libhdf5 and MAT.jl are the independent check.
        theirs = MAT.matread(path)
        @test theirs["s"]["a"] == 1.0
        @test theirs["s"]["inner"]["n"] == 7
        @test theirs["s"]["none"] == Dict{String, Any}()
        @test theirs["cell"] == d["cell"]
        @test isempty(theirs["emptycell"])
        @test theirs["chars"] == ["ab", "cd"]   # MAT.jl gives each row of text as a String
        @test theirs["c"] == 'x'
        @test theirs["r"] == [1, 2, 3]
        @test theirs["bits"] == trues(2, 2)

        ours = matread(path)
        @test ours["s"]["none"] == Dict{String, Any}()
        @test ours["chars"] == d["chars"]
        @test ours["cell"][2, 2] == Dict("x" => fill(true, 1, 1))
    end
end

@testitem "what MAT.jl reads, Mate73 writes back" setup = [Fixtures] begin
    using Mate73: matwrite
    import MAT

    mktempdir() do dir
        # Every variable in these fixtures comes back equal through MAT.jl. Complex values
        # and datetimes are left out: this package does not write them.
        for file in (
                "array.mat", "cell.mat", "logical.mat", "simple.mat", "string.mat", "struct.mat",
                "old_class.mat", "user_defined_classdefs.mat", "dynamicprops.mat",
                "empty_cell_struct.mat", "empty_cells.mat", "function_handles.mat",
            )
            original = MAT.matread(fixture(file))
            path = joinpath(dir, file)
            matwrite(path, original)
            back = MAT.matread(path)
            for (k, v) in original
                # A struct array is written as a cell of structs, with the same contents.
                expected = v isa MAT.MatlabStructArray ? Array(v) : v
                @test back[k] == expected
            end
        end
    end
end

@testitem "a MAT.jl table writes as a struct of columns" setup = [Fixtures] begin
    using Mate73: matwrite
    import MAT

    mktempdir() do dir
        path = joinpath(dir, "table.mat")
        matwrite(path, Dict("t" => MAT.MatlabTable([:a, :b], [[1.0, 2.0], [3.0, 4.0]])))
        t = MAT.matread(path)["t"]
        @test t["a"] == [1.0, 2.0]
        @test t["b"] == [3.0, 4.0]
    end
end

@testitem "names MATLAB cannot use are refused" setup = [Fixtures] begin
    using Mate73: matwrite, MatWriter

    for name in ("1x", "a b", "a-b", "ü", "a\0b")
        @test_throws "cannot be a name" push!(MatWriter(), name, 1.0)
        @test_throws "cannot be a name" push!(MatWriter(), "s", Dict(name => 1.0))
    end
    @test_throws "cannot be a name" push!(MatWriter(), "s", Dict("#refs#" => 1.0))
    @test_throws "cannot be a name" push!(MatWriter(), "_x", 1.0)
    push!(MatWriter(), "s", Dict("_x" => 1.0))
    @test_throws "needs a name" push!(MatWriter(), "", 1.0)
    path = joinpath(mktempdir(), "long.mat")
    @test_throws "does not fit" matwrite(path, "x"^65535 => 1.0)
    @test !isfile(path)
end

@testitem "a value that cannot be written leaves the writer as it was" setup = [Fixtures] begin
    using Mate73: matwrite, MatWriter, matread
    import MAT

    path = joinpath(mktempdir(), "out.mat")
    w = push!(MatWriter(), "a", (1.0, "b"))
    @test_throws "cannot write a value of type Nothing" push!(w, "c", Any[1.0, Any[2.0, nothing]])
    @test_throws "cannot write a value of type Nothing" push!(w, "s", Dict("x" => nothing))
    push!(w, "c", (3.0,))
    push!(w, "s", (x = 1.0,))
    matwrite(path, w)
    for d in (matread(path), MAT.matread(path))
        @test sort(collect(keys(d))) == ["a", "c", "s"]
        @test only(d["c"])[1] == 3.0
    end
end

@testitem "structs without fields and arrays without dimensions" setup = [Fixtures] begin
    using Mate73: matwrite, matread
    import MAT

    path = joinpath(mktempdir(), "out.mat")
    none = Dict{String, Any}()
    matwrite(
        path, "s" => (;), "t" => (a = (;),), "x" => fill(2.0), "e" => Dict{String, Any}[],
        "c" => fill!(Array{Any, 0}(undef), "one"), "l" => fill('a'), "m" => Union{Float64, Int}[1.0, 2],
        "r" => Matrix{Char}(undef, 1, 0),
    )
    @test MAT.matread(path)["t"]["a"] == none
    d = matread(path)
    @test d["s"] == none && d["t"]["a"] == none
    @test d["x"] == [2.0;;]
    @test d["c"] == Any["one";;] && d["l"] == "a" && d["r"] == ""
    @test [only(x) for x in d["m"]] == [1, 2]
    @test d["e"] isa Vector{<:AbstractDict{String, Any}} && isempty(d["e"])
end

@testitem "writing over an open file leaves its reader intact" setup = [Fixtures] begin
    using Mate73: matwrite, matopen, matread

    path = joinpath(mktempdir(), "out.mat")
    matwrite(path, "a" => ones(100, 100))
    f = matopen(path)
    matwrite(path, "b" => 1.0)
    @test matread(f, "a") == ones(100, 100)
    @test collect(keys(matread(path))) == ["b"]
    @test readdir(dirname(path)) == ["out.mat"]

    if !Sys.iswindows()
        chmod(path, 0o600)
        link = joinpath(dirname(path), "link.mat")
        symlink(path, link)
        matwrite(link, "c" => 1.0)
        @test islink(link)
        @test filemode(path) & 0o777 == 0o600
        @test collect(keys(matread(path))) == ["c"]
        # Root may write to a read-only file, so there is nothing to refuse it.
        chmod(path, 0o400)
        if ccall(:geteuid, Cuint, ()) > 0
            @test_throws SystemError matwrite(path, "d" => 1.0)
            @test collect(keys(matread(path))) == ["c"]
        end
    end
end

@testitem "libhdf5 counts the attributes of what this package writes" setup = [Fixtures] begin
    using Mate73: matwrite
    using HDF5

    # MATLAB ignores attributes that are not counted, though every reader finds them by name.
    path = joinpath(mktempdir(), "out.mat")
    matwrite(
        path, "t" => "text", "b" => [true false], "e" => zeros(0, 3), "x" => 1.0,
        "s" => (a = 1.0,), "c" => (1.0, "b"), "big" => zeros(Bool, 1000, 1000),
    )
    count(o) = ccall((:H5Aget_num_attrs, HDF5.API.libhdf5), Cint, (Int64,), o.id)
    h5open(path) do h
        want = ["t" => 2, "b" => 2, "e" => 2, "x" => 1, "s" => 2, "c" => 1, "big" => 2]
        @test [k => count(h[k]) for (k, _) in want] == want
    end
end

@testitem "the order of struct fields is written" setup = [Fixtures] begin
    using Mate73: matwrite, matread
    using HDF5
    import MAT

    fields(o) = join.(read(attributes(o)["MATLAB_fields"]))
    path = joinpath(mktempdir(), "out.mat")
    names = sort!(["f$(i)_" * "x"^(i % 30) for i in 1:4000])      # several heap collections
    matwrite(
        path, "s" => (zeta = 1.0, a = (y = 1.0, x = 2.0), mode = "m"), "many" => Dict(k => 1.0 for k in names),
        "d" => Dict("c" => 1.0, "a" => 2.0, "b" => 3.0),
        "c" => Any[(q = 1.0, p = Float64(i)) for i in 1:3000],
        "toomany" => Dict("v$i" => 1.0 for i in 1:5000),
    )
    h5open(path) do h
        @test fields(h["s"]) == ["zeta", "a", "mode"]
        @test fields(h["s/a"]) == ["y", "x"]
        @test fields(h["d"]) == ["a", "b", "c"]
        @test fields(h["many"]) == names
        @test all(fields(h[r]) == ["q", "p"] for r in read(h["c"], HDF5.Reference))
        @test !haskey(attributes(h["toomany"]), "MATLAB_fields")
    end
    @test length(MAT.matread(path)["many"]) == 4000
    @test length(matread(path)["toomany"]) == 5000
end

@testitem "complex arrays are written as MATLAB stores them" setup = [Fixtures] begin
    using Mate73: matwrite, matread, matopen
    import MAT

    path = joinpath(mktempdir(), "z.mat")
    noise = [complex(sin(i * j), cos(i + j)) for i in 1:300, j in 1:200]
    for T in (ComplexF64, ComplexF32)
        z = T[1 + 2im 3 - 4im; 0 -1im]
        matwrite(path, "z" => z, "one" => T(1 - 2im), "big" => T.(noise), "e" => zeros(T, 0, 3))
        d = matread(path)
        @test d["z"] == z && eltype(d["z"]) == T
        @test d["one"] == fill(T(1 - 2im), 1, 1)
        @test d["big"] == T.(noise)
        @test matread(matopen(path), "e", Matrix{T}) == zeros(T, 0, 3)
        theirs = MAT.matread(path)
        @test theirs["z"] == z && theirs["big"] == T.(noise) && theirs["one"] == T(1 - 2im)
    end
    for T in (Int8, UInt16, Int32, UInt64)
        z = Complex{T}[1 + 2im 3 + 4im]
        matwrite(path, "z" => z)
        @test matread(path)["z"] == z && eltype(matread(path)["z"]) == Complex{T}
    end
    matwrite(path, "z" => Complex{Int32}[1 + 2im;;])
    @test_throws "opposite signedness" matread(matopen(path), "z", Matrix{Complex{UInt32}})
end

@testitem "struct fields keep their order through a round trip" setup = [Fixtures] begin
    using Mate73: matwrite, matread, matopen, matkeys
    using HDF5

    path = joinpath(mktempdir(), "o.mat")
    matwrite(path, "s" => (zeta = 1.0, a = (y = 1.0, x = 2.0), mode = "m"))
    copy = path * ".copy"
    matwrite(copy, matread(path))
    for p in (path, copy)
        d = matread(p)
        @test collect(keys(d["s"])) == ["zeta", "a", "mode"]
        @test collect(keys(d["s"]["a"])) == ["y", "x"]
        @test matkeys(matopen(p), "s") == ["zeta", "a", "mode"]
    end

    # MATLAB keeps the links sorted and the order apart; so does libhdf5 after an edit.
    h5open(path, "r+") do h
        HDF5.delete_object(h, "s/zeta")
        HDF5.delete_object(h, "s/mode")
        h["s/added"] = [1.0;;]
        h["s/zeta"] = [1.0;;]
    end
    @test matkeys(matopen(path), "s") == ["zeta", "a", "added"]
end

@testitem "the HDF5 library can edit a written file" setup = [Fixtures] begin
    using Mate73: matwrite, matread
    using HDF5

    path = joinpath(mktempdir(), "edit.mat")
    matwrite(path, "b" => zeros(300, 300), "s" => (zeta = 1.0, a = "x"), "one" => 1.0, "gone" => 2.0)
    h5open(path, "r+") do h
        for i in 1:40
            h["x$i"] = [Float64(i);;]
            h["s/x$i"] = [Float64(i);;]
        end
        HDF5.delete_object(h, "gone")
        for (name, part, value) in (("one", (1, 1), 5.0), ("b", (300, 2), 7.0))
            d = h[name]
            d[part...] = value
            close(d)
        end
    end
    d = matread(path)
    @test sort(collect(keys(d))) == sort!(["b"; "s"; "one"; ["x$i" for i in 1:40]])
    @test all(d["x$i"] == d["s"]["x$i"] == [i;;] for i in 1:40)
    @test collect(keys(d["s"]))[1:2] == ["zeta", "a"] && d["s"]["a"] == "x"
    @test d["one"] == [5.0;;] && d["b"][300, 2] == 7.0 && sum(d["b"]) == 7.0
end
