using TestItemRunner

@testitem "millisecond duration formatting agrees across units and boundaries" setup=[TreebarsTestImports] tags=[:unit, :render, :format] begin
    for ms in (-60_001, -1, 0, 1, 99, 100, 999, 1000, 1234, 59_999,
               60_000, 60_001, 3_600_000, 86_400_001, 604_800_000)
        d = Millisecond(ms)
        parts = Dates.CompoundPeriod(d)
        @test short_duration(d) == short_duration(parts)
        for t in (treebar_texts(:en), treebar_texts(:de))
            @test Treebars._duration_text(d, t) == Treebars._duration_text(parts, t)
        end
    end
    @test short_duration(Second(61)) == "1m 1s"
    @test short_duration(Hour(1) + Minute(2) + Second(3)) == "1h 2m"
    # The two most significant parts that are not zero, whichever they are.
    texts = (60_000 => "1m", 60_050 => "1m 50ms", 60_500 => "1m 0.5s", 61_500 => "1m 1s",
        3_600_000 => "1h", 3_605_000 => "1h 5s", 86_400_000 => "1 day", 97_200_000 => "1 day 3h",
        172_860_000 => "2 days 1m", 604_800_000 => "1 week", 698_400_000 => "1 week 1 day",
        1_382_400_000 => "2 weeks 2 days")
    for (ms, text) in texts
        @test short_duration(Millisecond(ms)) == text
    end
end

@testitem "the first duration of a minute, an hour, a day or a week compiles nothing" setup=[TreebarsTestImports] tags=[:unit, :render, :format] begin
    # Compiling takes Julia's process-wide compile lock, which another route's
    # first compile can hold for seconds. A poll whose progress line reached a
    # new form of the duration text waited there with every other poll (snag
    # `short-duration-c-696193ae`). Only a fresh process shows
    # what is compiled ahead.
    script = """
    using Dates, Treebars, HTTP, HTMXObjects
    Base.cumulative_compile_timing(true)
    compiled() = Base.cumulative_compile_time_ns()[1]
    # Step 1 of 4 that started `ms` ago: the elapsed time, and three times it as the ETA.
    function lines(ms, texts)
        node = initialize_progress!(:state; description="Long", N=4)
        update_progress!(node, 1)
        node.impl.started_at = now() - Millisecond(ms)
        render_text(node), sprint(show, MIME"text/html"(), htmx_render(node; texts))
    end
    for locale in (:en, :de)
        texts = treebar_texts(locale)
        lines(5, texts)   # compiles this script's own code
        for ms in (5_000, 60_500, 61_000, 3_725_000, 97_200_000, 698_400_000)
            before = compiled()
            lines(ms, texts)
            spent = compiled() - before
            spent == 0 || println(locale, " ", ms, " ms: compiled for ", spent / 1e6, " ms")
        end
    end
    """
    # Coverage, or native code switched off, compiles everything anew.
    if Base.JLOptions().code_coverage == 0 && Base.JLOptions().use_pkgimages == 1
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $script`
        @test readchomp(cmd) == ""
    else
        @test_skip "needs package images"
    end
end
