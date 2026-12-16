param(
	[string]$PackagesConfigPath = (Join-Path $PSScriptRoot 'packages.config')
)

$ErrorActionPreference = 'Stop'

Write-Host 'Starting package installation...'
Write-Host

function Read-Choice {
	param([string]$Prompt, [string[]]$Choices)

	Write-Host "$Prompt " -NoNewline
	while ($true) {
		$key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
		if ($key.VirtualKeyCode -eq 27) {
			Write-Host 'Esc'
			throw [System.OperationCanceledException]::new('Cancelled by user.')
		}
		$answer = ([string]$key.Character).ToLowerInvariant()
		if ($Choices -contains $answer) {
			Write-Host $answer
			return $answer
		}
	}
}

function Get-InstalledTcpkgPackage {
	param([string]$PackageName)

	$installedPackagesJson = & tcpkg list --installed --all --include-prereleases --exact $PackageName --as-json
	if ($LASTEXITCODE -ne 0) {
		throw "tcpkg list failed for $PackageName (exit $LASTEXITCODE)."
	}

	($installedPackagesJson | ConvertFrom-Json -ErrorAction Stop) |
		Where-Object { $_.Id -eq $PackageName }
}

function Test-InstalledTcpkgPackage {
	param(
		[string]$PackageName,
		[string]$PackageVersion
	)

	$matchingPackages = @(Get-InstalledTcpkgPackage -PackageName $PackageName |
		Where-Object { $_.Version -eq $PackageVersion })
	return $matchingPackages.Count -gt 0
}

function Get-TcpkgInstallPlan {
	param([string[]]$InstallArguments)

	$dryRunJson = & tcpkg @InstallArguments --dry-run --as-json
	if ($LASTEXITCODE -ne 0) {
		throw "Package installation preflight failed (exit $LASTEXITCODE): $($dryRunJson -join ' ')"
	}
	$dryRunText = $dryRunJson -join "`n"
	if (-not [string]::IsNullOrWhiteSpace($dryRunText)) {
		ConvertFrom-Json -InputObject $dryRunText -ErrorAction Stop
	}
}

function Compare-TcpkgVersion {
	param([string]$Left, [string]$Right)

	$pattern = '\A(?<Core>[0-9]+(?:\.[0-9]+){1,3})(?:-(?<Pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z'
	if ($Left -notmatch $pattern) { throw "Invalid package version: '$Left'" }
	$leftCore = $Matches.Core.Split('.')
	$leftPre = $Matches.Pre
	if ($Right -notmatch $pattern) { throw "Invalid package version: '$Right'" }
	$rightCore = $Matches.Core.Split('.')
	$rightPre = $Matches.Pre

	for ($i = 0; $i -lt 4; $i++) {
		$leftNumber = if ($i -lt $leftCore.Count) { [decimal]$leftCore[$i] } else { 0 }
		$rightNumber = if ($i -lt $rightCore.Count) { [decimal]$rightCore[$i] } else { 0 }
		if ($leftNumber -ne $rightNumber) { return $leftNumber.CompareTo([decimal]$rightNumber) }
	}
	if (-not $leftPre -and -not $rightPre) { return 0 }
	if (-not $leftPre) { return 1 }
	if (-not $rightPre) { return -1 }

	$leftParts = $leftPre.Split('.')
	$rightParts = $rightPre.Split('.')
	for ($i = 0; $i -lt [Math]::Min($leftParts.Count, $rightParts.Count); $i++) {
		$leftNumeric = $leftParts[$i] -match '\A[0-9]+\z'
		$rightNumeric = $rightParts[$i] -match '\A[0-9]+\z'
		if ($leftNumeric -and $rightNumeric) {
			$comparison = ([decimal]$leftParts[$i]).CompareTo([decimal]$rightParts[$i])
		}
		elseif ($leftNumeric -ne $rightNumeric) {
			$comparison = if ($leftNumeric) { -1 } else { 1 }
		}
		else {
			$comparison = [string]::CompareOrdinal($leftParts[$i], $rightParts[$i])
		}
		if ($comparison -ne 0) { return $comparison }
	}
	return $leftParts.Count.CompareTo($rightParts.Count)
}

function Test-ExactVersion {
	param([string]$Version)

	# case sensitive on purpose, ignoring case lets a few non-ASCII letters pass as [A-Za-z]
	return $Version -cmatch '\A[0-9]+(?:\.[0-9]+){1,3}(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z'
}

function Test-PrereleaseVersion {
	param([string]$Version)

	return $Version -match '\A[0-9]+(?:\.[0-9]+){1,3}-'
}

function Get-LatestTcpkgVersion {
	param(
		[string]$PackageName,
		[string]$ConfiguredVersion,
		[bool]$IncludePrereleases
	)

	# all active feeds count, dev feeds too
	$listArguments = @('list', $PackageName, '--exact', '--all', '--all-sources', '--as-json')
	if ($IncludePrereleases) {
		$listArguments += '--include-prereleases'
	}
	# Capture tcpkg's error output without allowing native stderr to abort the lookup.
	$previousErrorActionPreference = $ErrorActionPreference
	$ErrorActionPreference = 'Continue'
	$PSNativeCommandUseErrorActionPreference = $false
	try {
		$availablePackagesJson = & tcpkg @listArguments 2>&1
		$listExitCode = $LASTEXITCODE
	}
	finally {
		$ErrorActionPreference = $previousErrorActionPreference
	}
	if ($listExitCode -ne 0) {
		throw "tcpkg list failed for $PackageName (exit $listExitCode): $($availablePackagesJson -join ' ')"
	}

	$availablePackagesText = $availablePackagesJson -join "`n"
	if ([string]::IsNullOrWhiteSpace($availablePackagesText)) {
		return $null
	}

	$latestVersion = $null
	$configuredMajor = [decimal]($ConfiguredVersion.Split('.')[0])
	$newerMajorFound = $false
	foreach ($availablePackage in @(($availablePackagesText | ConvertFrom-Json -ErrorAction Stop) |
		Where-Object { $_.Id -eq $PackageName })) {
		$version = $availablePackage.Version
		# the version ends up in project files, so nothing but a plain version is accepted
		if (-not (Test-ExactVersion -Version $version)) {
			throw "tcpkg returned an invalid version for ${PackageName}: '$version'"
		}
		# stable only unless the configured version is a pre-release too
		if (-not $IncludePrereleases -and (Test-PrereleaseVersion -Version $version)) {
			continue
		}
		$major = [decimal]($version.Split('.')[0])
		if ($major -ne $configuredMajor) {
			if ($major -gt $configuredMajor) {
				$newerMajorFound = $true
			}
			continue
		}
		if ($null -eq $latestVersion -or (Compare-TcpkgVersion -Left $version -Right $latestVersion) -gt 0) {
			$latestVersion = $version
		}
	}
	if ($newerMajorFound) {
		Write-Warning "Major version change available for $PackageName; keeping major version $configuredMajor."
	}
	return $latestVersion
}

function Get-NuGetFeedDirectory {
	# local feed that tcpkg fills with the HMI packages
	if ($env:ProgramData) {
		return Join-Path $env:ProgramData 'Beckhoff\NuGetPackages'
	}
}

function Test-NuGetPackageAvailable {
	param(
		[string]$PackageId,
		[string]$PackageVersion
	)

	if ($PackageId -cnotmatch '\A[A-Za-z0-9_.-]+\z' -or -not (Test-ExactVersion -Version $PackageVersion)) {
		throw "Invalid NuGet package identity: ${PackageId}=$PackageVersion."
	}
	$feedDirectory = Get-NuGetFeedDirectory
	if ($feedDirectory -and (Test-Path -LiteralPath (Join-Path $feedDirectory "$PackageId.$PackageVersion.nupkg") -PathType Leaf)) {
		return $true
	}

	$cacheDirectory = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $env:USERPROFILE '.nuget\packages' }
	$packageDirectory = Join-Path (Join-Path $cacheDirectory $PackageId.ToLowerInvariant()) $PackageVersion.ToLowerInvariant()
	$packageFile = "$($PackageId.ToLowerInvariant()).$($PackageVersion.ToLowerInvariant()).nupkg"
	if (Test-Path -LiteralPath (Join-Path $packageDirectory $packageFile) -PathType Leaf) {
		return $true
	}

	# Public HMI and TypeScript NuGet packages can also be restored from nuget.org.
	$packageIdLower = $PackageId.ToLowerInvariant()
	$versionLower = $PackageVersion.ToLowerInvariant()
	$uri = "https://api.nuget.org/v3-flatcontainer/$packageIdLower/$versionLower/$packageIdLower.$versionLower.nupkg"
	try {
		$response = Invoke-WebRequest -Uri $uri -Method Head -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
		return $response.StatusCode -eq 200
	}
	catch {
		if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) {
			return $false
		}
		throw "Could not check NuGet availability for ${PackageId}=${PackageVersion}: $($_.Exception.Message)"
	}
}

# ISO-8859-1 maps every byte to one char, so files can be edited as text without touching other bytes (BOM, encoding, line endings)
$byteEncoding = [System.Text.Encoding]::GetEncoding(28591)

# project files besides packages.config that hard-code package folder versions
$projectVersionFiles = @(
	@{ Directory = ''; Filter = '*.hmiproj' }
	@{ Directory = ''; Filter = 'tsconfig.json' }
	@{ Directory = 'Properties'; Filter = 'tchmiconfig.json' }
	@{ Directory = 'Server\TcHmiSrv'; Filter = 'TcHmiSrv.Config*.json' }
	@{ Directory = 'Localization'; Filter = '*.localization' }
	@{ Directory = 'Themes'; Filter = '*.theme'; Recurse = $true }
)

function Get-PackagesConfigVersions {
	param([byte[]]$Content)

	# no DTD and no resolver, a project file must not make the script load other files or addresses
	$settings = New-Object System.Xml.XmlReaderSettings
	$settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
	$settings.XmlResolver = $null
	$stream = New-Object System.IO.MemoryStream -ArgumentList (, $Content)
	$reader = [System.Xml.XmlReader]::Create($stream, $settings)
	try {
		$document = New-Object System.Xml.XmlDocument
		$document.Load($reader)
	}
	finally {
		$reader.Dispose()
		$stream.Dispose()
	}

	$versions = @{}
	foreach ($package in $document.SelectNodes('/packages/package')) {
		$id = $package.GetAttribute('id')
		if ([string]::IsNullOrWhiteSpace($id) -or $versions.ContainsKey($id)) {
			throw "Invalid or duplicate package id in packages.config: '$id'"
		}
		$versions[$id] = $package.GetAttribute('version')
	}
	return $versions
}

function Save-InitialPackageVersions {
	param([string]$Path, [byte[]]$Content)

	$tempPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
	try {
		$stream = [System.IO.File]::Open($tempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
		try {
			$stream.Write($Content, 0, $Content.Length)
			$stream.Flush()
		}
		finally {
			$stream.Dispose()
		}
		[System.IO.File]::Move($tempPath, $Path)
	}
	finally {
		if ([System.IO.File]::Exists($tempPath)) {
			[System.IO.File]::Delete($tempPath)
		}
	}
}

function Get-ProjectVersionUpdatePlan {
	param(
		[string]$PackagesConfigPath,
		[object[]]$PackageUpgrades
	)

	# the versions get written into project files, so nothing but plain versions is accepted
	foreach ($upgrade in $PackageUpgrades) {
		if (-not (Test-ExactVersion -Version $upgrade.OldVersion) -or -not (Test-ExactVersion -Version $upgrade.NewVersion)) {
			throw "Unexpected version for $($upgrade.Id): '$($upgrade.OldVersion)' -> '$($upgrade.NewVersion)'"
		}
	}

	$ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
	$configPath = (Resolve-Path -LiteralPath $PackagesConfigPath).ProviderPath
	$projectDirectory = Split-Path -Parent $configPath
	$plan = [System.Collections.Generic.List[object]]::new()

	$originalConfig = [System.IO.File]::ReadAllBytes($configPath)
	$configText = $byteEncoding.GetString($originalConfig)
	foreach ($upgrade in $PackageUpgrades) {
		$packageElement = $null
		foreach ($element in [regex]::Matches($configText, '<package\b[^>]*>')) {
			if ($element.Value -match ('\bid\s*=\s*([''"])' + [regex]::Escape($upgrade.Id) + '\1')) {
				$packageElement = $element
				break
			}
		}
		if ($null -eq $packageElement) {
			throw "Package $($upgrade.Id) not found in $configPath"
		}

		$versionPattern = '(?<head>\bversion\s*=\s*(?<quote>[''"]))' + [regex]::Escape($upgrade.OldVersion) + '\k<quote>'
		$updatedElement = [regex]::Replace($packageElement.Value, $versionPattern, ('${head}' + $upgrade.NewVersion + '${quote}'))
		if ($updatedElement -ceq $packageElement.Value) {
			throw "Version $($upgrade.OldVersion) of $($upgrade.Id) not found in $configPath"
		}
		$configText = $configText.Substring(0, $packageElement.Index) + $updatedElement + $configText.Substring($packageElement.Index + $packageElement.Length)
	}

	# packages.config has to stay valid and only the requested versions may differ
	$updatedConfig = $byteEncoding.GetBytes($configText)
	$originalVersions = Get-PackagesConfigVersions -Content $originalConfig
	$updatedVersions = Get-PackagesConfigVersions -Content $updatedConfig
	if ($updatedVersions.Count -ne $originalVersions.Count) {
		throw "Unexpected result when updating $configPath"
	}
	foreach ($packageId in $originalVersions.Keys) {
		$expectedVersion = $originalVersions[$packageId]
		foreach ($upgrade in $PackageUpgrades) {
			if ($upgrade.Id -eq $packageId) {
				$expectedVersion = $upgrade.NewVersion
			}
		}
		if ($updatedVersions[$packageId] -cne $expectedVersion) {
			throw "Unexpected result when updating $packageId in $configPath"
		}
	}
	foreach ($selector in $projectVersionFiles) {
		$directory = Join-Path $projectDirectory $selector.Directory
		if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
			continue
		}

		foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter $selector.Filter -File -Recurse:([bool]$selector.Recurse))) {
			$originalContent = [System.IO.File]::ReadAllBytes($file.FullName)
			$text = $byteEncoding.GetString($originalContent)
			$referenceCount = 0
			foreach ($upgrade in $PackageUpgrades) {
				# only package folder paths like ..\Packages\<id>.<version>\ count as reference
				$referencePattern = '(?<=[\\/])(?<id>' + [regex]::Escape($upgrade.Id) + ')\.' + [regex]::Escape($upgrade.OldVersion) + '(?![0-9A-Za-z-]|\.[0-9])'
				$referenceCount += [regex]::Matches($text, $referencePattern, $ignoreCase).Count
				$text = [regex]::Replace($text, $referencePattern, ('${id}.' + $upgrade.NewVersion), $ignoreCase)
			}
			if ($referenceCount -gt 0) {
				$plan.Add([pscustomobject]@{
					Path = $file.FullName
					Name = $file.FullName.Substring($projectDirectory.Length).TrimStart('\', '/')
					OriginalBytes = $originalContent
					UpdatedBytes = $byteEncoding.GetBytes($text)
				})
			}
		}
	}

	# last, so a run that gets interrupted while writing can simply be repeated
	$plan.Add([pscustomobject]@{
		Path = $configPath
		Name = Split-Path -Leaf $configPath
		OriginalBytes = $originalConfig
		UpdatedBytes = $updatedConfig
	})
	return $plan
}

function Save-ProjectVersionUpdatePlan {
	param([object[]]$Plan)

	foreach ($file in $Plan) {
		if ($byteEncoding.GetString([System.IO.File]::ReadAllBytes($file.Path)) -cne $byteEncoding.GetString($file.OriginalBytes)) {
			throw "$($file.Name) changed while planning package operations; project files were not updated."
		}
	}

	$attemptedFiles = [System.Collections.Generic.List[object]]::new()
	$completed = $false
	try {
		foreach ($file in $Plan) {
			$attemptedFiles.Add($file)
			[System.IO.File]::WriteAllBytes($file.Path, $file.UpdatedBytes)
		}
		$completed = $true
	}
	finally {
		# runs on Ctrl+C too, put the files back so the project is not left half updated
		if (-not $completed) {
			$restoredFiles = 0
			$notRestoredFiles = [System.Collections.Generic.List[string]]::new()
			foreach ($file in $attemptedFiles) {
				try {
					if ($byteEncoding.GetString([System.IO.File]::ReadAllBytes($file.Path)) -cne $byteEncoding.GetString($file.OriginalBytes)) {
						[System.IO.File]::WriteAllBytes($file.Path, $file.OriginalBytes)
						$restoredFiles++
					}
				}
				catch {
					$notRestoredFiles.Add($file.Name)
				}
			}

			if ($notRestoredFiles.Count -gt 0) {
				Write-Warning "Could not restore $($notRestoredFiles -join ', '), check these files before using the project"
			}
			elseif ($restoredFiles -gt 0) {
				Write-Host "Restored $restoredFiles project file(s) to their previous state"
			}
			else {
				Write-Host 'No project file was changed'
			}
		}
	}
}

try {
$packageMapping = @{
	'Beckhoff.TwinCAT.HMI.Analytics.ControlsExtension' = 'TwinCAT.HMI.AnalyticsControls'
	'Beckhoff.TwinCAT.HMI.Analytics.Framework' = 'TwinCAT.HMI.AnalyticsControls'
	'Beckhoff.TwinCAT.HMI.Analytics.Interactive' = 'TwinCAT.HMI.AnalyticsControls'
	'Beckhoff.TwinCAT.HMI.BaseTemplate' = 'TwinCAT.HMI.BaseTemplate'
	'Beckhoff.TwinCAT.HMI.CNC.Base' = 'TwinCAT.HMI.CNC.Base'
	'Beckhoff.TwinCAT.HMI.CNC.Server' = 'TwinCAT.HMI.CNC.Server'
	'Beckhoff.TwinCAT.HMI.Controls' = 'TwinCAT.HMI.Controls'
	'Beckhoff.TwinCAT.HMI.EcDiagnostics' = 'TwinCAT.HMI.EcDiagnostics'
	'Beckhoff.TwinCAT.HMI.EcDiagnosticsControl' = 'TwinCAT.HMI.EcDiagnosticsControl'
	'Beckhoff.TwinCAT.HMI.EventLogger' = 'TwinCAT.HMI.EventLogger'
	'Beckhoff.TwinCAT.HMI.Framework' = 'TwinCAT.HMI.Framework'
	'Beckhoff.TwinCAT.HMI.Functions' = 'TwinCAT.HMI.Functions'
	'Beckhoff.TwinCAT.HMI.Mdp' = 'TwinCAT.HMI.Mdp'
	'Beckhoff.TwinCAT.HMI.PDFViewer' = 'TwinCAT.HMI.PDFViewer'
	'Beckhoff.TwinCAT.HMI.ResponsiveNavigation' = 'TwinCAT.HMI.ResponsiveNavigation'
	'Beckhoff.TwinCAT.HMI.Server.Engineering' = 'TwinCAT.HMI.Server.Engineering'
	'Microsoft.TypeScript.MSBuild' = 'TypeScript.Beckhoff'
}

[xml]$packagesConfig = Get-Content -LiteralPath $PackagesConfigPath -Raw
$packages = $packagesConfig.SelectNodes('/packages/package')
if ($packages.Count -eq 0) {
	throw "No packages found in $PackagesConfigPath"
}

$packageVersions = @{}
$installVersions = [ordered]@{}
foreach ($package in $packages) {
	$packageId = $package.GetAttribute('id')
	if ([string]::IsNullOrWhiteSpace($packageId)) {
		throw "Package without an id in $PackagesConfigPath"
	}
	if ($packageVersions.ContainsKey($packageId)) {
		throw "Duplicate package: $packageId"
	}
	if (-not $packageMapping.ContainsKey($packageId)) {
		throw "No tcpkg mapping defined for package: $packageId"
	}

	$packageVersion = $package.GetAttribute('version')
	$packageVersions[$packageId] = $packageVersion
	$tcpkgName = $packageMapping[$packageId]
	if ($installVersions.Contains($tcpkgName) -and $installVersions[$tcpkgName] -cne $packageVersion) {
		throw "Packages mapped to $tcpkgName request different versions: $($installVersions[$tcpkgName]) and $packageVersion"
	}
	$installVersions[$tcpkgName] = $packageVersion
}

foreach ($tcpkgName in $installVersions.Keys) {
	$packageVersion = $installVersions[$tcpkgName]
	if (-not (Test-ExactVersion -Version $packageVersion)) {
		throw "Expected an exact package version for ${tcpkgName}: '$packageVersion'"
	}
}

$configPath = (Resolve-Path -LiteralPath $PackagesConfigPath).ProviderPath
$initialConfigPath = "$configPath.initial"
$initialInstallVersions = [ordered]@{}
$initialSnapshotExists = [System.IO.File]::Exists($initialConfigPath)
$initialSnapshotError = $null
if ($initialSnapshotExists) {
	try {
		$initialVersions = Get-PackagesConfigVersions -Content ([System.IO.File]::ReadAllBytes($initialConfigPath))
		if ($initialVersions.Count -ne $packageVersions.Count) {
			throw 'The initial snapshot has a different package list.'
		}
		foreach ($packageId in $packageVersions.Keys) {
			if (-not $initialVersions.ContainsKey($packageId) -or -not (Test-ExactVersion -Version $initialVersions[$packageId])) {
				throw "The initial snapshot is missing a valid version for $packageId."
			}
			$tcpkgName = $packageMapping[$packageId]
			$initialVersion = $initialVersions[$packageId]
			if ($initialInstallVersions.Contains($tcpkgName) -and $initialInstallVersions[$tcpkgName] -cne $initialVersion) {
				throw "The initial snapshot has conflicting versions for $tcpkgName."
			}
			$initialInstallVersions[$tcpkgName] = $initialVersion
		}
	}
	catch {
		$initialSnapshotError = $_.Exception.Message
		Write-Warning "Cannot use the initial package snapshot: $initialSnapshotError"
	}
}

$workloadName = 'TE2000.HMIEngineering.XAE'
Write-Host "Checking $workloadName"
$installedWorkload = @(Get-InstalledTcpkgPackage -PackageName $workloadName)
if ($installedWorkload.Count -eq 0) {
	$null = Read-Choice "$workloadName is not installed. Install it? [y/Esc]" @('y')
	$workloadInstallArguments = @('install', '-y', $workloadName)
	$workloadPlan = @(Get-TcpkgInstallPlan -InstallArguments $workloadInstallArguments)
	if ($workloadPlan.Count -eq 0) {
		throw "The $workloadName installation preflight returned no operations."
	}
	foreach ($operation in $workloadPlan) {
		if ($operation.PackageType -eq 'Workload' -and $operation.Operation -ne 'Install') {
			throw "Installing $workloadName would $($operation.Operation) workload $($operation.Id); no changes were made."
		}
	}
	& tcpkg @workloadInstallArguments
	if ($LASTEXITCODE -ne 0) {
		throw "Could not install ${workloadName} (exit $LASTEXITCODE)."
	}
	$installedWorkload = @(Get-InstalledTcpkgPackage -PackageName $workloadName)
}
if ($installedWorkload.Count -ne 1) {
	throw "Expected exactly one installed $workloadName workload; found $($installedWorkload.Count)."
}

$workloadJson = & tcpkg show "$workloadName=$($installedWorkload[0].Version)" --installed --as-json
if ($LASTEXITCODE -ne 0) {
	throw "Could not read the installed $workloadName dependencies (exit $LASTEXITCODE)."
}
$workload = (($workloadJson -join "`n") | ConvertFrom-Json -ErrorAction Stop)
if ($workload.Id -ne $workloadName -or $workload.Version -ne $installedWorkload[0].Version) {
	throw "Unexpected installed $workloadName metadata."
}
$serverName = 'TwinCAT.HMI.Server.Engineering'
$serverDependencies = @($workload.PackageDependencies | ForEach-Object { $_.Packages } |
	Where-Object { $_.Id -eq $serverName })
if ($serverDependencies.Count -ne 1 -or -not (Test-ExactVersion -Version $serverDependencies[0].Version)) {
	throw "The installed $workloadName does not specify a single valid $serverName dependency version."
}
$serverVersion = $serverDependencies[0].Version
if ($installVersions.Contains($serverName)) {
	Write-Host "$workloadName references $serverName=$serverVersion."
	$installVersions[$serverName] = $serverVersion
}

$configuredChangesAvailable = $false
$feedVersions = [ordered]@{}
$feedChangesAvailable = $false
$updateCheckFailures = [System.Collections.Generic.List[string]]::new()
$initialChangesAvailable = $false
$initialCheckFailures = [System.Collections.Generic.List[string]]::new()
$runtimeName = 'net.10.0.DesktopRuntime.Beckhoff'
$runtimeMissing = @(Get-InstalledTcpkgPackage -PackageName $runtimeName).Count -eq 0
if ($initialSnapshotExists -and -not $initialSnapshotError) {
	foreach ($packageId in $packageVersions.Keys) {
		if ($packageVersions[$packageId] -cne $initialVersions[$packageId]) {
			$initialChangesAvailable = $true
		}
	}
}
Write-Host
Write-Host 'Checking installed and available package versions...'
foreach ($tcpkgName in $installVersions.Keys) {
	Write-Host "- Checking $tcpkgName"
	$configuredVersion = $installVersions[$tcpkgName]
	$installedPackages = @(Get-InstalledTcpkgPackage -PackageName $tcpkgName)
	if (@($installedPackages | Where-Object { $_.Version -eq $configuredVersion }).Count -eq 0) {
		$configuredChangesAvailable = $true
	}
	if ($initialSnapshotExists -and -not $initialSnapshotError) {
		$initialVersion = $initialInstallVersions[$tcpkgName]
		if (@($installedPackages | Where-Object { $_.Version -eq $initialVersion }).Count -eq 0) {
			$initialChangesAvailable = $true
			try {
				$initialMetadataArguments = @('show', "$tcpkgName=$initialVersion", '--as-json')
				if (Test-PrereleaseVersion -Version $initialVersion) {
					$initialMetadataArguments += '--include-prereleases'
				}
				$initialMetadataJson = & tcpkg @initialMetadataArguments
				if ($LASTEXITCODE -ne 0) {
					throw "tcpkg show failed (exit $LASTEXITCODE)."
				}
				$initialMetadata = (($initialMetadataJson -join "`n") | ConvertFrom-Json -ErrorAction Stop)
				if ($initialMetadata.Id -ne $tcpkgName -or $initialMetadata.Version -ne $initialVersion) {
					throw 'tcpkg returned unexpected package metadata.'
				}
			}
			catch {
				$initialCheckFailures.Add("${tcpkgName}=${initialVersion}: $($_.Exception.Message)")
			}
		}
	}
	if ($tcpkgName -eq $serverName) {
		if ($packageVersions['Beckhoff.TwinCAT.HMI.Server.Engineering'] -cne $configuredVersion -or
			@($installedPackages | Where-Object { $_.Version -eq $configuredVersion }).Count -eq 0) {
			$configuredChangesAvailable = $true
			$feedChangesAvailable = $true
		}
		continue
	}
	try {
		$latestVersion = Get-LatestTcpkgVersion -PackageName $tcpkgName -ConfiguredVersion $configuredVersion -IncludePrereleases (Test-PrereleaseVersion -Version $configuredVersion)
		if (-not $latestVersion) {
			throw "No available version was found in major version $($configuredVersion.Split('.')[0])."
		}
		$feedVersions[$tcpkgName] = $latestVersion
		if ($latestVersion -cne $configuredVersion -or
			@($installedPackages | Where-Object { $_.Version -eq $latestVersion }).Count -eq 0) {
			$feedChangesAvailable = $true
		}
	}
	catch {
		$updateCheckFailures.Add("${tcpkgName}: $($_.Exception.Message)")
	}
}

$updateCheckFailures | ForEach-Object { Write-Warning "Could not check for package updates: $_" }
$initialCheckFailures | ForEach-Object { Write-Warning "Could not check an initial package version: $_" }
$updatesAvailable = $feedChangesAvailable -and $updateCheckFailures.Count -eq 0
$revertAvailable = $initialSnapshotExists -and -not $initialSnapshotError -and
	$initialChangesAvailable -and $initialCheckFailures.Count -eq 0
$choices = [System.Collections.Generic.List[string]]::new()
Write-Host
Write-Host 'Choose package operation:'
if ($installVersions.Contains($serverName)) {
	Write-Host '  Options 1 and 2 follow the installed workload for Engineering Server; option 3 restores its initial version.'
}
if ($configuredChangesAvailable) {
	Write-Host '  1: Install the configured versions (Recommended)'
	$choices.Add('1')
}
else {
	Write-Host '  1: Install the configured versions (Recommended) (already matching)' -ForegroundColor DarkGray
}
if ($updatesAvailable) {
	Write-Host '  2: Use newest feed versions within the current major version'
	$choices.Add('2')
}
elseif ($updateCheckFailures.Count -gt 0) {
	Write-Host '  2: Use newest feed versions within the current major version (update check failed)' -ForegroundColor DarkGray
}
else {
	Write-Host '  2: Use newest feed versions within the current major version (already matching)' -ForegroundColor DarkGray
}
if ($revertAvailable) {
	Write-Host '  3: Revert to initial package versions'
	$choices.Add('3')
}
elseif (-not $initialSnapshotExists) {
	Write-Host '  3: Revert to initial package versions (no initial snapshot yet)' -ForegroundColor DarkGray
}
elseif ($initialSnapshotError -or $initialCheckFailures.Count -gt 0) {
	Write-Host '  3: Revert to initial package versions (initial versions unavailable)' -ForegroundColor DarkGray
}
else {
	Write-Host '  3: Revert to initial package versions (already matching)' -ForegroundColor DarkGray
}
$mode = $null
if ($choices.Count -eq 0) {
	if ($initialSnapshotError -or $initialCheckFailures.Count -gt 0) {
		throw 'No package action is available because a package check failed.'
	}
	if (-not $runtimeMissing) {
		if ($updateCheckFailures.Count -gt 0) {
			Write-Host 'Configured package versions are installed. Newer versions could not be checked; no changes were made.'
		}
		else {
			Write-Host 'All packages are already matching; no changes are needed.'
		}
		return
	}
	Write-Host "Project packages are already matching; installing $runtimeName."
}
else {
	$mode = Read-Choice "Select [$($choices -join '/')/Esc]:" @($choices)
}

Write-Host
Write-Host 'Preparing package changes...'
if ($mode -eq '2') {
	foreach ($tcpkgName in $feedVersions.Keys) {
		$installVersions[$tcpkgName] = $feedVersions[$tcpkgName]
	}
}
elseif ($mode -eq '3') {
	foreach ($tcpkgName in $initialInstallVersions.Keys) {
		$installVersions[$tcpkgName] = $initialInstallVersions[$tcpkgName]
	}
}

$packageUpgrades = @()
foreach ($packageId in $packageVersions.Keys) {
	$tcpkgName = $packageMapping[$packageId]
	if ($packageVersions[$packageId] -cne $installVersions[$tcpkgName]) {
		$packageUpgrades += [pscustomobject]@{
			Id = $packageId
			OldVersion = $packageVersions[$packageId]
			NewVersion = $installVersions[$tcpkgName]
		}
	}
}
$projectPlan = @()
if ($packageUpgrades.Count -gt 0) {
	$projectPlan = @(Get-ProjectVersionUpdatePlan -PackagesConfigPath $PackagesConfigPath -PackageUpgrades $packageUpgrades)
	if ($initialSnapshotError) {
		throw "Cannot change project versions without a valid initial package snapshot: $initialSnapshotError"
	}
	if (-not $initialSnapshotExists) {
		$configPlan = @($projectPlan | Where-Object { $_.Path -eq $configPath })
		if ($configPlan.Count -ne 1) {
			throw 'Could not identify the original packages.config for the initial snapshot.'
		}
		Save-InitialPackageVersions -Path $initialConfigPath -Content $configPlan[0].OriginalBytes
		$initialSnapshotExists = $true
		Write-Host "Saved initial package versions to $initialConfigPath"
	}
}

$packagesToInstall = [System.Collections.Generic.List[string]]::new()
$allowDowngrade = $false
if (@(Get-InstalledTcpkgPackage -PackageName $runtimeName).Count -eq 0) {
	$packagesToInstall.Add($runtimeName)
}
foreach ($tcpkgName in $installVersions.Keys) {
	Write-Host "- Checking installation requirements for $tcpkgName"
	$packageVersion = $installVersions[$tcpkgName]
	$installedPackages = @(Get-InstalledTcpkgPackage -PackageName $tcpkgName)
	if (@($installedPackages | Where-Object { $_.Version -eq $packageVersion }).Count -gt 0) {
		continue
	}
	$newerPackages = @($installedPackages | Where-Object {
		(Compare-TcpkgVersion -Left $_.Version -Right $packageVersion) -gt 0
	})
	if ($newerPackages.Count -gt 0) {
		$metadataJson = & tcpkg show "$tcpkgName=$packageVersion" --as-json
		if ($LASTEXITCODE -ne 0) {
			throw "tcpkg show failed for ${tcpkgName}=$packageVersion (exit $LASTEXITCODE)."
		}
		$metadata = (($metadataJson -join "`n") | ConvertFrom-Json -ErrorAction Stop)
		if ($metadata.Id -ne $tcpkgName -or $metadata.Version -ne $packageVersion) {
			throw "Unexpected metadata for ${tcpkgName}=$packageVersion."
		}
		if (@($metadata.Tags -split '[\s,;]+') -notcontains 'AllowMultipleVersions') {
			$allowDowngrade = $true
		}
	}
	$packagesToInstall.Add("$tcpkgName=$packageVersion")
}

if ($packagesToInstall.Count -gt 0) {
	$installArguments = @('install', '-y') + @($packagesToInstall)
	if ($allowDowngrade) {
		$installArguments += '--allow-downgrade'
	}
	Write-Host
	Write-Host 'Checking the planned package operations with tcpkg...'
	$operations = @(Get-TcpkgInstallPlan -InstallArguments $installArguments)
	if ($operations.Count -eq 0) {
		throw 'The package installation preflight returned no operations; recheck installed packages and try again.'
	}
	foreach ($operation in $operations) {
		if ($operation.Id -eq $workloadName -or $operation.PackageType -eq 'Workload' -or
			($installVersions.Contains($operation.Id) -and $operation.Version -ne $installVersions[$operation.Id])) {
			throw "Package preflight would change $($operation.Id) to $($operation.Version), contrary to the installed workload. No project packages were installed."
		}
		if ($operation.InstalledVersion -and $operation.Version -and
			(Test-ExactVersion -Version $operation.InstalledVersion) -and (Test-ExactVersion -Version $operation.Version) -and
			$operation.InstalledVersion.Split('.')[0] -ne $operation.Version.Split('.')[0]) {
			throw "Major version change for $($operation.Id): $($operation.InstalledVersion) -> $($operation.Version). No project packages were installed."
		}
	}
	Write-Host
	Write-Host 'Package operations:'
	$operations | ForEach-Object { Write-Host "- $($_.Operation) $($_.Id) $($_.Version)" }
	Write-Host
	Write-Host 'Installing planned packages...'
	& tcpkg @installArguments
	if ($LASTEXITCODE -ne 0) {
		throw "Package installation failed (exit $LASTEXITCODE). Some package operations may already have completed; review tcpkg output and retry."
	}
}

Write-Host
Write-Host 'Verifying package versions...'
if (@(Get-InstalledTcpkgPackage -PackageName $runtimeName).Count -eq 0) {
	throw "Required package $runtimeName is not installed; project files were not updated."
}
foreach ($tcpkgName in $installVersions.Keys) {
	Write-Host "- Verifying $tcpkgName"
	if (-not (Test-InstalledTcpkgPackage -PackageName $tcpkgName -PackageVersion $installVersions[$tcpkgName])) {
		throw "Requested package ${tcpkgName}=$($installVersions[$tcpkgName]) is not installed; project files were not updated."
	}
}
foreach ($upgrade in $packageUpgrades) {
	if (-not (Test-NuGetPackageAvailable -PackageId $upgrade.Id -PackageVersion $upgrade.NewVersion)) {
		throw "NuGet package $($upgrade.Id)=$($upgrade.NewVersion) was not found in the local feed, cache or nuget.org; project files were not updated."
	}
}
if ($projectPlan.Count -gt 0) {
	Write-Host
	Write-Host 'Updating project files...'
	Save-ProjectVersionUpdatePlan -Plan $projectPlan
	Write-Host 'Updated project files:'
	$projectPlan | ForEach-Object { Write-Host "- $($_.Name)" }
	Write-Host 'Reload the project in Visual Studio or TwinCAT XAE if it is open.'
}

Write-Host
Write-Host 'Package download completed.'
}
catch [System.OperationCanceledException] {
	Write-Host 'Package operation cancelled.'
}
catch {
	Write-Host
	Write-Host "Package download failed: $($_.Exception.Message)" -ForegroundColor Red
	throw
}
finally {
	Write-Host
	$null = Read-Host 'Press Enter to close'
}
