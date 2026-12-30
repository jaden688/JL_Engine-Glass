using Test
using JSON
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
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
