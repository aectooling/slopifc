param(
    [Parameter(Mandatory)] [ValidateSet('slopifc','web-ifc','ifcopenshell')] [string] $Engine,
    [ValidateSet('standard','legacy','all')] [string] $Group = 'all',
    [string] $OutputRoot = 'zig-out/m4e/demo'
)

$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '../../..')
$runner = 'examples/ifc-bench/scripts/write-bench.mjs'
$spec = Get-Content 'examples/ifc-bench/scripts/write-spec.json' -Raw | ConvertFrom-Json
$jobs = @(
    @{ Operation='rename'; Schema='IFC4'; Width='none'; Count=$spec.rename }
    @{ Operation='pset'; Schema='IFC4'; Width='none'; Count=$spec.pset }
    @{ Operation='extrusion'; Schema='IFC4'; Width='none'; Count=$spec.extrusion }
    @{ Operation='mapped'; Schema='IFC4'; Width='none'; Count=$spec.mapped }
    @{ Operation='brep'; Schema='IFC4'; Width='none'; Count=$spec.brep }
    @{ Operation='mesh'; Schema='IFC4'; Width='f32'; Count=$spec.mesh }
    @{ Operation='mesh'; Schema='IFC4'; Width='f64'; Count=$spec.mesh }
    @{ Operation='mesh'; Schema='IFC2X3'; Width='f32'; Count=$spec.mesh }
    @{ Operation='mesh'; Schema='IFC2X3'; Width='f64'; Count=$spec.mesh }
)
New-Item -Force -ItemType Directory $OutputRoot | Out-Null
$loadFile = Join-Path $OutputRoot "$Engine-$Group-load.jsonl"
$failed = 0
foreach ($job in $jobs) {
    if (($Group -eq 'legacy' -and $job.Schema -ne 'IFC2X3') -or ($Group -eq 'standard' -and $job.Schema -ne 'IFC4')) { continue }
    $load = Get-CimInstance Win32_Processor | Select-Object Name,NumberOfLogicalProcessors,LoadPercentage
    $row = $job + @{ Engine=$Engine; Time=[DateTime]::UtcNow.ToString('o'); Load=$load }
    $row | ConvertTo-Json -Compress | Add-Content $loadFile
    & node --max-old-space-size=8192 $runner $Engine $job.Operation $job.Schema $job.Width $job.Count $OutputRoot
    if ($LASTEXITCODE -ne 0) { $failed++ }
}
if ($failed) { exit 1 }
