param(
    [Parameter(Mandatory = $true)]
    [string]$ImagePath,

    [Parameter(Mandatory = $true)]
    [string]$OutputPath,

    [string]$DebugPath
)

$ErrorActionPreference = 'Stop'

# Prefer the bundled local recognition engine and keep Windows OCR as a fallback.
$rapidHelper = Join-Path $PSScriptRoot 'LiteShotRapidOcr.py'
$rapidPython = Join-Path $PSScriptRoot 'Runtime\python.exe'
if (-not (Test-Path -LiteralPath $rapidPython)) {
    $rapidPython = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe'
}
$rapidOutput = $OutputPath + '.rapid'
if ((Test-Path -LiteralPath $rapidHelper) -and (Test-Path -LiteralPath $rapidPython)) {
    $rapidProcess = $null
    try {
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = $rapidPython
        $start.Arguments = '-I "' + $rapidHelper + '" "' + $ImagePath + '" "' + $rapidOutput + '"'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $rapidProcess = [System.Diagnostics.Process]::Start($start)
        $stdoutTask = $rapidProcess.StandardOutput.ReadToEndAsync()
        $stderrTask = $rapidProcess.StandardError.ReadToEndAsync()
        if (-not $rapidProcess.WaitForExit(20000)) {
            $rapidProcess.Kill()
            $rapidProcess.WaitForExit()
        }
        if ($rapidProcess.ExitCode -eq 0 -and (Test-Path -LiteralPath $rapidOutput)) {
            $text = [IO.File]::ReadAllText($rapidOutput).Trim()
            if (-not [String]::IsNullOrWhiteSpace($text)) {
                [IO.File]::WriteAllText($OutputPath, $text, (New-Object Text.UTF8Encoding $true))
                if (-not [String]::IsNullOrWhiteSpace($DebugPath)) { [IO.File]::WriteAllText($DebugPath, 'engine=RapidOCR local', (New-Object Text.UTF8Encoding $true)) }
                return
            }
        }
    }
    catch { }
    finally {
        if ($null -ne $rapidProcess) { $rapidProcess.Dispose() }
        Remove-Item -LiteralPath $rapidOutput -ErrorAction SilentlyContinue
    }
}

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Runtime.WindowsRuntime

[Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime] | Out-Null
[Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime] | Out-Null
[Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics, ContentType = WindowsRuntime] | Out-Null
[Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null

function Await-Operation {
    param(
        [Parameter(Mandatory = $true)]
        $Operation,

        [Parameter(Mandatory = $true)]
        [Type]$ResultType
    )

    $method = [System.WindowsRuntimeSystemExtensions].GetMethods() |
        Where-Object {
            $_.Name -eq 'AsTask' -and
            $_.IsGenericMethodDefinition -and
            $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } |
        Select-Object -First 1

    $task = $method.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.Wait()
    return $task.Result
}

function Get-OcrEngines {
    param([switch]$Fallback)

    $engines = New-Object System.Collections.Generic.List[object]
    $seen = @{}

    $profile = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
    if ($null -ne $profile) {
        $tag = $profile.RecognizerLanguage.LanguageTag
        $seen[$tag] = $true
        $engines.Add($profile)
    }

    if (-not $Fallback -and $engines.Count -gt 0) {
        return $engines
    }

    foreach ($language in [Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages) {
        if ($null -eq $language -or $seen.ContainsKey($language.LanguageTag)) {
            continue
        }

        $tag = $language.LanguageTag
        if (-not ($tag -like 'zh-*' -or $tag -like 'en-*')) {
            continue
        }

        $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($language)
        if ($null -ne $engine) {
            $seen[$tag] = $true
            $engines.Add($engine)
        }

        if ($engines.Count -ge 3) {
            break
        }
    }

    return $engines
}

function Save-ScaledImage {
    param(
        [Parameter(Mandatory = $true)]
        [System.Drawing.Bitmap]$Source,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [int]$Scale,

        [System.Drawing.Drawing2D.InterpolationMode]$InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    )

    $target = New-Object System.Drawing.Bitmap ($Source.Width * $Scale), ($Source.Height * $Scale)
    $graphics = [System.Drawing.Graphics]::FromImage($target)
    $graphics.Clear([System.Drawing.Color]::White)
    $graphics.InterpolationMode = $InterpolationMode
    $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
    $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $graphics.DrawImage($Source, 0, 0, $target.Width, $target.Height)
    $graphics.Dispose()
    $target.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $target.Dispose()
}

function Save-ThresholdImage {
    param(
        [Parameter(Mandatory = $true)]
        [System.Drawing.Bitmap]$Source,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [int]$Scale,

        [int]$Threshold = 150,

        [switch]$Invert
    )

    $scaled = New-Object System.Drawing.Bitmap ($Source.Width * $Scale), ($Source.Height * $Scale)
    $graphics = [System.Drawing.Graphics]::FromImage($scaled)
    $graphics.Clear([System.Drawing.Color]::White)
    $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $graphics.DrawImage($Source, 0, 0, $scaled.Width, $scaled.Height)
    $graphics.Dispose()

    $result = New-Object System.Drawing.Bitmap $scaled.Width, $scaled.Height
    for ($y = 0; $y -lt $scaled.Height; $y++) {
        for ($x = 0; $x -lt $scaled.Width; $x++) {
            $pixel = $scaled.GetPixel($x, $y)
            $gray = [int](($pixel.R * 0.299) + ($pixel.G * 0.587) + ($pixel.B * 0.114))
            $isInk = $gray -lt $Threshold
            if ($Invert) {
                $isInk = -not $isInk
            }
            $result.SetPixel($x, $y, $(if ($isInk) { [System.Drawing.Color]::Black } else { [System.Drawing.Color]::White }))
        }
    }

    $result.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $result.Dispose()
    $scaled.Dispose()
}

function Save-ReadableTextImage {
    param(
        [Parameter(Mandatory = $true)]
        [System.Drawing.Bitmap]$Source,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [int]$Scale
    )

    $scaled = New-Object System.Drawing.Bitmap ($Source.Width * $Scale), ($Source.Height * $Scale)
    $graphics = [System.Drawing.Graphics]::FromImage($scaled)
    $graphics.Clear([System.Drawing.Color]::White)
    $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
    $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $graphics.DrawImage($Source, 0, 0, $scaled.Width, $scaled.Height)
    $graphics.Dispose()

    $result = New-Object System.Drawing.Bitmap $scaled.Width, $scaled.Height
    $matrix = New-Object System.Drawing.Imaging.ColorMatrix
    $contrast = 1.55
    $translate = 0.5 * (1.0 - $contrast)
    $matrix.Matrix00 = $contrast
    $matrix.Matrix11 = $contrast
    $matrix.Matrix22 = $contrast
    $matrix.Matrix33 = 1.0
    $matrix.Matrix40 = $translate
    $matrix.Matrix41 = $translate
    $matrix.Matrix42 = $translate
    $matrix.Matrix44 = 1.0

    $attributes = New-Object System.Drawing.Imaging.ImageAttributes
    $attributes.SetColorMatrix($matrix)
    $graphics = [System.Drawing.Graphics]::FromImage($result)
    $graphics.Clear([System.Drawing.Color]::White)
    $graphics.DrawImage(
        $scaled,
        (New-Object System.Drawing.Rectangle 0, 0, $scaled.Width, $scaled.Height),
        0,
        0,
        $scaled.Width,
        $scaled.Height,
        [System.Drawing.GraphicsUnit]::Pixel,
        $attributes
    )
    $graphics.Dispose()
    $attributes.Dispose()
    $result.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $result.Dispose()
    $scaled.Dispose()
}

function New-CandidateImages {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourcePath,

        [switch]$Deep
    )

    $paths = New-Object System.Collections.Generic.List[string]

    $source = [System.Drawing.Bitmap]::FromFile($SourcePath)
    try {
        $script:isDocumentRegion = ($source.Width -ge 320 -and $source.Height -ge 120)
        $maxDimension = 2500
        $scale = 2
        if ([Math]::Min($source.Width, $source.Height) -lt 48) {
            $scale = 6
        }
        elseif ([Math]::Min($source.Width, $source.Height) -lt 90) {
            $scale = 4
        }
        elseif ([Math]::Min($source.Width, $source.Height) -lt 160) {
            $scale = 3
        }

        while (($source.Width * $scale -gt $maxDimension -or $source.Height * $scale -gt $maxDimension) -and $scale -gt 1) {
            $scale--
        }

        $base = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'liteshot_ocr_candidate_' + [Guid]::NewGuid().ToString('N'))
        $scaledPath = $base + '_scaled.png'
        $sharpPath = $base + '_sharp.png'
        $readablePath = $base + '_readable.png'

        if (-not $script:isDocumentRegion) {
            Save-ScaledImage -Source $source -Path $scaledPath -Scale $scale
            Save-ScaledImage -Source $source -Path $sharpPath -Scale $scale -InterpolationMode ([System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor)
        }
        if ($script:isDocumentRegion) {
            Save-ReadableTextImage -Source $source -Path $readablePath -Scale $scale
        }

        if ($script:isDocumentRegion) {
            $paths.Add($SourcePath)
            $paths.Add($readablePath)
        }
        else {
            $paths.Add($SourcePath)
            $paths.Add($scaledPath)
        }
        if (-not $script:isDocumentRegion) {
            $paths.Add($sharpPath)
        }

        if ($Deep) {
            $thresholdPath = $base + '_threshold.png'
            $thresholdLoosePath = $base + '_threshold_loose.png'
            $thresholdStrongPath = $base + '_threshold_strong.png'
            $invertPath = $base + '_invert.png'

            Save-ThresholdImage -Source $source -Path $thresholdPath -Scale $scale -Threshold 150
            Save-ThresholdImage -Source $source -Path $thresholdLoosePath -Scale $scale -Threshold 185
            Save-ThresholdImage -Source $source -Path $thresholdStrongPath -Scale $scale -Threshold 115
            Save-ThresholdImage -Source $source -Path $invertPath -Scale $scale -Invert

            $paths.Add($thresholdPath)
            $paths.Add($thresholdLoosePath)
            $paths.Add($thresholdStrongPath)
            $paths.Add($invertPath)
        }


    }
    finally {
        $source.Dispose()
    }

    return $paths
}

function Invoke-Ocr {
    param(
        [Parameter(Mandatory = $true)]
        [string]$CandidatePath,

        [Parameter(Mandatory = $true)]
        $Engine
    )

    $file = Await-Operation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($CandidatePath)) ([Windows.Storage.StorageFile])
    $stream = Await-Operation ($file.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    try {
        $decoder = Await-Operation ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $bitmap = Await-Operation ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $result = Await-Operation ($Engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
    }
    finally {
        if ($stream -is [System.IDisposable]) {
            $stream.Dispose()
        }
    }

    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($line in $result.Lines) {
        if (-not [string]::IsNullOrWhiteSpace($line.Text)) {
            $lines.Add($line.Text.Trim())
        }
    }

    return ($lines -join [Environment]::NewLine).Trim()
}

function Get-TextScore {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return 0
    }

    $cjk = [regex]::Matches($Text, '[\u4e00-\u9fff]').Count
    $letters = [regex]::Matches($Text, '[\p{L}]').Count - $cjk
    $numbers = [regex]::Matches($Text, '[\p{N}]').Count
    $noise = [regex]::Matches($Text, '[^\p{L}\p{N}\u4e00-\u9fff\s\.,:;_\-\\/()\[\]{}]').Count
    $leadingIconNoise = 0
    if ($Text -match '^\s*[0oO]{1,3}\s*[\u4e00-\u9fff]') {
        $leadingIconNoise = 35
    }

    return ($cjk * 20) + ($letters * 10) + ($numbers * 4) + $Text.Length - ($noise * 10) - $leadingIconNoise
}

function Test-IsConfidentText {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $false
    }

    $score = Get-TextScore -Text $Text
    $cjk = [regex]::Matches($Text, '[\u4e00-\u9fff]').Count
    $letters = [regex]::Matches($Text, '[A-Za-z]').Count
    $numbers = [regex]::Matches($Text, '[0-9]').Count

    if ($cjk -ge 4 -and $score -ge 125) {
        return $true
    }

    if (($letters + $numbers) -ge 6 -and $score -ge 70) {
        return $true
    }

    return $false
}

function Normalize-OcrText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ([regex]::Replace($Text.Trim(), '(?<=[\u4e00-\u9fff])\s+(?=[\u4e00-\u9fff])', ''))
}

$engines = Get-OcrEngines -Fallback
if ($engines.Count -eq 0) {
    Set-Content -LiteralPath $OutputPath -Value '' -Encoding UTF8
    exit 0
}

$script:bestText = ''
$script:bestScore = 0
$debugLines = New-Object System.Collections.Generic.List[string]

function Use-CandidateSet {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.List[string]]$CandidatePaths,

        [Parameter(Mandatory = $true)]
        [string]$Stage
    )

    foreach ($candidate in $candidatePaths) {
        foreach ($engine in $engines) {
            $text = Invoke-Ocr -CandidatePath $candidate -Engine $engine
            $normalizedText = Normalize-OcrText $text
            $score = Get-TextScore -Text $normalizedText
            if (-not [string]::IsNullOrWhiteSpace($DebugPath)) {
                $debugLines.Add(("stage={0} score={1} engine={2} file={3} text={4}" -f $Stage, $score, $engine.RecognizerLanguage.LanguageTag, [System.IO.Path]::GetFileName($candidate), (($normalizedText -replace "`r?`n", ' | '))))
            }
            if ($score -gt ($script:bestScore * 1.05)) {
                $script:bestScore = $score
                $script:bestText = $normalizedText
            }


        }
    }

    if (($script:isDocumentRegion -and $script:bestScore -ge 180) -or (Test-IsConfidentText $script:bestText)) {
        return $true
    }

    return $false
}

function Remove-CandidateSet {
    param([System.Collections.Generic.List[string]]$CandidatePaths)

    foreach ($candidate in $CandidatePaths) {
        if ($candidate -ne $ImagePath) {
            Remove-Item -LiteralPath $candidate -ErrorAction SilentlyContinue
        }
    }
}

$fastCandidatePaths = New-CandidateImages -SourcePath $ImagePath
$deepCandidatePaths = $null

try {
    $done = Use-CandidateSet -CandidatePaths $fastCandidatePaths -Stage 'fast'
    if (-not $done) {
        Remove-CandidateSet -CandidatePaths $fastCandidatePaths
        $engines = Get-OcrEngines -Fallback
        $deepCandidatePaths = New-CandidateImages -SourcePath $ImagePath -Deep
        [void](Use-CandidateSet -CandidatePaths $deepCandidatePaths -Stage 'deep')
    }
}
finally {
    Remove-CandidateSet -CandidatePaths $fastCandidatePaths
    if ($null -ne $deepCandidatePaths) {
        Remove-CandidateSet -CandidatePaths $deepCandidatePaths
    }
}

Set-Content -LiteralPath $OutputPath -Value $script:bestText -Encoding UTF8
if (-not [string]::IsNullOrWhiteSpace($DebugPath)) {
    Set-Content -LiteralPath $DebugPath -Value $debugLines -Encoding UTF8
}
