#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AnswerFile,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'scripts\WorkloadWorkbook.psm1') -Force
Export-WorkloadWorkbook -AnswerFile $AnswerFile -OutputDirectory $OutputDirectory -Force:$Force
