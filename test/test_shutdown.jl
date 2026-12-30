using Test
using JLEngine

# With a terminal open, telling the engine to stop left it hanging forever, dead but still holding its ports.
# Python waits for its threads on the way out, and the terminal's thread is waiting for someone to type.
@testset "the engine really leaves when it is told to, even with a terminal open" begin
    child_code = """
        using JLEngine
        const BYTE = JLEngine.BYTE
        BYTE._leave_at_exit!()
        pool = BYTE.pyimport("concurrent.futures").ThreadPoolExecutor(max_workers=1)
        pool.submit(BYTE.pyimport("time").sleep, 600)
        exit(7)
        """
    child = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) -e $child_code`; stdout=devnull, stderr=stderr); wait=false)
    left = timedwait(() -> process_exited(child), 120; pollint=0.5)
    @test left === :ok
    left === :ok || kill(child, Base.SIGKILL)
    wait(child)
    @test child.exitcode == 7
end
