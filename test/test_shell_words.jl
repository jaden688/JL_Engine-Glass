using Test
using JLEngine

if !isdefined(Main, :BYTE)
    @eval Main const BYTE = JLEngine.BYTE
end

# Three agents' own files say run_command is PowerShell and that there is no bash. On Linux that is backwards,
# so the engine has the last word on what this computer really has. The page has to say the same.
@testset "agents and the page name the shell this computer really has" begin
    @test occursin("PowerShell", BYTE._shell_line(true))
    elsewhere = BYTE._shell_line(false)
    @test occursin("bash", elsewhere)
    @test occursin("does not apply here", elsewhere)
    @test BYTE._shell_line() in BYTE._home_lines()

    page = BYTE.ui_page("SparkByte", "")
    tab = match(r"id=\"term-terminal-tab\"[^>]*>([^<]*)<", page).captures[1]
    @test tab == BYTE._shell_name()
    @test tab == (Sys.iswindows() ? "PowerShell" : basename(BYTE._terminal_shell()))
    @test Sys.iswindows() || !occursin("PowerShell", page)
end
