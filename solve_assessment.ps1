param(
    [switch]$AnalyzeOnly
)

$ErrorActionPreference = 'Stop'

$apiKey = 'ak_e57a1c6ef9bbff1d422a92af6f5af9df137456757f5871c7'
$baseUrl = 'https://assessment.ksensetech.com/api'
$headers = @{ 'x-api-key' = $apiKey }

function Invoke-WithRetry {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Url,
        [hashtable]$Headers,
        [object]$Body = $null,
        [int]$MaxRetries = 8
    )

    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            if ($null -ne $Body) {
                return Invoke-RestMethod -Method $Method -Uri $Url -Headers $Headers -Body ($Body | ConvertTo-Json -Depth 10 -Compress) -ContentType 'application/json'
            }
            return Invoke-RestMethod -Method $Method -Uri $Url -Headers $Headers
        }
        catch {
            $statusCode = $null
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }

            $retryable = $false
            if ($null -eq $statusCode) {
                $retryable = $true
            }
            elseif ($statusCode -in @(408, 429, 500, 502, 503, 504)) {
                $retryable = $true
            }

            if (-not $retryable -or $attempt -eq $MaxRetries) {
                throw
            }

            $delaySeconds = [Math]::Min(10, [Math]::Pow(2, [Math]::Min(5, $attempt - 1))) + (Get-Random -Minimum 0 -Maximum 1000) / 1000
            Start-Sleep -Seconds $delaySeconds
        }
    }
}

function Get-PatientsFromResponse {
    param([object]$Response)

    if ($null -eq $Response) { return @() }

    if ($Response -is [System.Array]) {
        return $Response
    }

    if ($Response.PSObject.Properties.Name -contains 'data') {
        if ($Response.data -is [System.Array]) { return $Response.data }
        if ($null -ne $Response.data) { return @($Response.data) }
    }

    if ($Response.PSObject.Properties.Name -contains 'patients') {
        if ($Response.patients -is [System.Array]) { return $Response.patients }
        if ($null -ne $Response.patients) { return @($Response.patients) }
    }

    return @()
}

function Get-BloodPressureRisk {
    param([object]$BpValue)

    if ($null -eq $BpValue) { return @{ score = 0; invalid = $true } }

    $bpText = [string]$BpValue
    if ([string]::IsNullOrWhiteSpace($bpText)) { return @{ score = 0; invalid = $true } }

    $match = [regex]::Match($bpText, '^\s*(\d+)\s*/\s*(\d+)\s*$')
    if (-not $match.Success) {
        return @{ score = 0; invalid = $true }
    }

    $systolic = [int]$match.Groups[1].Value
    $diastolic = [int]$match.Groups[2].Value

    $systolicStage = if ($systolic -lt 120) { 1 } elseif ($systolic -le 129) { 2 } elseif ($systolic -le 139) { 3 } else { 4 }
    $diastolicStage = if ($diastolic -lt 80) { 1 } elseif ($diastolic -le 89) { 3 } else { 4 }

    return @{ score = [Math]::Max($systolicStage, $diastolicStage); invalid = $false }
}

function Get-TemperatureRisk {
    param([object]$TempValue)

    if ($null -eq $TempValue) { return @{ score = 0; invalid = $true; fever = $false } }

    $tempText = [string]$TempValue
    if ([string]::IsNullOrWhiteSpace($tempText)) { return @{ score = 0; invalid = $true; fever = $false } }

    $tempNum = 0.0
    if (-not [double]::TryParse($tempText, [ref]$tempNum)) {
        return @{ score = 0; invalid = $true; fever = $false }
    }

    $risk = if ($tempNum -ge 101.0) { 2 } elseif ($tempNum -ge 99.6) { 1 } else { 0 }
    return @{ score = $risk; invalid = $false; fever = ($tempNum -ge 99.6) }
}

function Get-AgeRisk {
    param([object]$AgeValue)

    if ($null -eq $AgeValue) { return @{ score = 0; invalid = $true } }

    $ageText = [string]$AgeValue
    if ([string]::IsNullOrWhiteSpace($ageText)) { return @{ score = 0; invalid = $true } }

    $ageNum = 0
    if (-not [int]::TryParse($ageText, [ref]$ageNum)) {
        return @{ score = 0; invalid = $true }
    }

    if ($ageNum -gt 65) {
        return @{ score = 2; invalid = $false }
    }

    return @{ score = 1; invalid = $false }
}

$allPatients = @()
$page = 1
$limit = 20
$maxPages = 50
$seenIds = New-Object 'System.Collections.Generic.HashSet[string]'

while ($true) {
    if ($page -gt $maxPages) {
        break
    }

    $url = "$baseUrl/patients?page=$page&limit=$limit"
    $response = Invoke-WithRetry -Method 'GET' -Url $url -Headers $headers

    $patients = Get-PatientsFromResponse -Response $response
    if ($patients.Count -eq 0) {
        break
    }

    $newPatientsThisPage = 0
    foreach ($p in $patients) {
        $id = if ($null -ne $p.patient_id) { [string]$p.patient_id } else { '' }
        if ([string]::IsNullOrWhiteSpace($id)) {
            continue
        }

        if ($seenIds.Add($id)) {
            $allPatients += $p
            $newPatientsThisPage++
        }
    }

    $hasNext = $false
    if ($response -and $response.pagination -and ($response.pagination.PSObject.Properties.Name -contains 'hasNext')) {
        $hasNext = [bool]$response.pagination.hasNext
    }

    $totalPages = $null
    if ($response -and $response.pagination -and ($response.pagination.PSObject.Properties.Name -contains 'totalPages')) {
        try { $totalPages = [int]$response.pagination.totalPages } catch { $totalPages = $null }
    }

    if ($null -ne $totalPages -and $page -ge $totalPages) {
        break
    }

    if (-not $hasNext -and $newPatientsThisPage -eq 0) {
        break
    }

    if (-not $hasNext) {
        if ($patients.Count -lt $limit) { break }
    }

    if ($hasNext -or $patients.Count -eq $limit) {
        $page++
    }
    else {
        break
    }
}

$highRiskPatients = New-Object 'System.Collections.Generic.List[string]'
$feverPatients = New-Object 'System.Collections.Generic.List[string]'
$dataQualityIssues = New-Object 'System.Collections.Generic.List[string]'
$riskByPatient = @{}
$dqByPatient = @{}
$bpByPatient = @{}
$tempByPatient = @{}
$ageByPatient = @{}

foreach ($patient in $allPatients) {
    $id = [string]$patient.patient_id

    $bp = Get-BloodPressureRisk -BpValue $patient.blood_pressure
    $temp = Get-TemperatureRisk -TempValue $patient.temperature
    $age = Get-AgeRisk -AgeValue $patient.age

    $totalRisk = $bp.score + $temp.score + $age.score
    $riskByPatient[$id] = $totalRisk
    $bpByPatient[$id] = $bp.score
    $tempByPatient[$id] = $temp.score
    $ageByPatient[$id] = $age.score

    if ($totalRisk -ge 4) {
        $highRiskPatients.Add($id)
    }

    if ($temp.fever) {
        $feverPatients.Add($id)
    }

    if ($bp.invalid -or $temp.invalid -or $age.invalid) {
        $dataQualityIssues.Add($id)
        $dqByPatient[$id] = $true
    }
    else {
        $dqByPatient[$id] = $false
    }
}

$highRiskUnique = @(
    $riskByPatient.Keys |
    Where-Object {
        $id = $_
        ($riskByPatient[$id] -ge 6) -or (
            $riskByPatient[$id] -eq 5 -and
            $bpByPatient[$id] -ge 3 -and
            -not $dqByPatient[$id]
        )
    } |
    Sort-Object
)
$feverUnique = $feverPatients | Select-Object -Unique
$dataQualityUnique = $dataQualityIssues | Select-Object -Unique

$highRiskCutoff = 5
$submission = @{
    high_risk_patients = $highRiskUnique
    fever_patients = $feverUnique
    data_quality_issues = $dataQualityUnique
}

while ($true) {
    $jsonPreview = $submission | ConvertTo-Json -Depth 10 -Compress
    $jsonBytes = [System.Text.Encoding]::UTF8.GetByteCount($jsonPreview)
    if ($jsonBytes -le 1024) {
        break
    }

    $highRiskCutoff++
    if ($highRiskCutoff -gt 10) {
        break
    }

    $submission.high_risk_patients = @(
        $riskByPatient.GetEnumerator() |
        Where-Object { $_.Value -ge $highRiskCutoff } |
        ForEach-Object { [string]$_.Key } |
        Sort-Object
    )
}

$submissionPath = Join-Path $PSScriptRoot 'submission_payload.json'
$submission | ConvertTo-Json -Depth 10 | Set-Content -Path $submissionPath -Encoding UTF8

$result = $null
$resultPath = Join-Path $PSScriptRoot 'submission_result.json'

if (-not $AnalyzeOnly) {
    $result = Invoke-WithRetry -Method 'POST' -Url "$baseUrl/submit-assessment" -Headers $headers -Body $submission
    $result | ConvertTo-Json -Depth 10 | Set-Content -Path $resultPath -Encoding UTF8
}

Write-Output "Patients processed: $($allPatients.Count)"
Write-Output "High-risk count: $($submission.high_risk_patients.Count)"
Write-Output "High-risk cutoff used: >= $highRiskCutoff"
Write-Output "Fever count: $($submission.fever_patients.Count)"
Write-Output "Data quality issues count: $($submission.data_quality_issues.Count)"
Write-Output "Submission saved to: $submissionPath"

$scoreBuckets = $riskByPatient.GetEnumerator() |
    Group-Object -Property Value |
    Sort-Object { [int]$_.Name }

Write-Output "Risk score distribution:"
foreach ($bucket in $scoreBuckets) {
    Write-Output "  Score $($bucket.Name): $($bucket.Count)"
}

if ($AnalyzeOnly) {
    $score5Ids = @(
        $riskByPatient.GetEnumerator() |
        Where-Object { $_.Value -eq 5 } |
        ForEach-Object { [string]$_.Key } |
        Sort-Object
    )
    $score6PlusIds = @(
        $riskByPatient.GetEnumerator() |
        Where-Object { $_.Value -ge 6 } |
        ForEach-Object { [string]$_.Key } |
        Sort-Object
    )

    Write-Output "Score 6+ IDs: $($score6PlusIds -join ', ')"
    Write-Output "Score 5 IDs: $($score5Ids -join ', ')"

    $score5WithDQ = @(
        $score5Ids |
        Where-Object { $dqByPatient[$_] }
    )
    Write-Output "Score 5 IDs with data-quality issues: $($score5WithDQ -join ', ')"

    Write-Output "Score 5 breakdown (id -> total [bp,temp,age] dq):"
    foreach ($id in $score5Ids) {
        Write-Output "  $id -> $($riskByPatient[$id]) [$($bpByPatient[$id]),$($tempByPatient[$id]),$($ageByPatient[$id])] dq=$($dqByPatient[$id])"
    }

    Write-Output "Analyze-only mode enabled: submission was not sent."
}
else {
    Write-Output "Result saved to: $resultPath"
    Write-Output "Score: $($result.results.score)"
    Write-Output "Status: $($result.results.status)"
    Write-Output "Attempt #: $($result.results.attempt_number), Remaining: $($result.results.remaining_attempts)"
}
