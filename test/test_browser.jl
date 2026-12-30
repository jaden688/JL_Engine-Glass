using Test
using JSON
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
end

# A bare Ubuntu has no browser and not the parts one needs. The engine only said "The browser didn't start: ".
@testset "a browser that can't start says why" begin
    bare = """
        playwright._impl._errors.TargetClosedError: BrowserType.launch_persistent_context: Target page, context or browser has been closed
        [pid=1046][err] /home/x/chrome-headless-shell: error while loading shared libraries: libnspr4.so: cannot open shared object file: No such file or directory
          - [pid=1046] <gracefully close end>

        """
    @test occursin("libnspr4.so", BYTE._browser_why(split(bare, "\n")))
    @test occursin("Chrome", BYTE._browser_why(split(bare, "\n")))
    @test occursin("couldn't download", BYTE._browser_why(["Traceback", "RuntimeError: No Chrome or Edge, and the engine couldn't download its own browser: timed out", ""]))
    @test BYTE._browser_why(["", ""]) == "no details"
end

# When an agent opens its first page, the Browser tab resizes and starts watching at that same moment.
# On 2026-12-30 the two commands went out glued on one line. The browser could read neither, said nothing,
# and the agent sat there for 100 seconds.
@testset "commands sent to the browser at the same moment all arrive whole" begin
    hands_back = "import sys\nfor line in sys.stdin: print(line, end='', flush=True)"
    browser = open(`$(BYTE._browser_python()) -u -c $hands_back`, "r+")
    BYTE._BROWSER[] = browser
    BYTE._BROWSER_READY[] = true
    try
        clicks = [@async(BYTE._browser_send(Dict("cmd" => "resize", "w" => n, "h" => 600))) for n in 1:20]
        pages = [@async(BYTE._browser_call(Dict("cmd" => "interact", "url" => "https://example.com/$n"); timeout_s=0.2)) for n in 1:20]
        foreach(wait, clicks)
        foreach(wait, pages)
        close(browser.in)
        arrived = map(readlines(browser)) do line
            try JSON.parse(line) catch; nothing end
        end
        @test count(isnothing, arrived) == 0
        @test sort([d["w"] for d in arrived if d !== nothing && d["cmd"] == "resize"]) == 1:20
        @test length(unique(d["url"] for d in arrived if d !== nothing && d["cmd"] == "interact")) == 20
    finally
        BYTE._BROWSER[] = nothing
        BYTE._BROWSER_READY[] = false
        process_running(browser) && kill(browser)
    end
end
