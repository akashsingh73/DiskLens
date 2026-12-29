# Optional integration test on a local NTFS volume with Windows Cloud Files.
# The temporary sync root has no provider connection, account or remote storage.
param(
    [Parameter(Mandatory = $true)][string]$Scanner,
    [string]$Smoke,
    [string]$Screenshot
)
$ErrorActionPreference = 'Stop'
$Scanner = (Resolve-Path -LiteralPath $Scanner).Path
if ($Smoke) { $Smoke = (Resolve-Path -LiteralPath $Smoke).Path }

if (-not ('DiskLensCloudFixture' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DiskLensCloudFixture {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Registration {
        public uint size;
        public string provider, version;
        public IntPtr rootId;
        public uint rootLen;
        public IntPtr fileId;
        public uint fileLen;
        public Guid providerId;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Policies {
        public uint size;
        public ushort hydration, hydrationOptions, population, populationOptions;
        public uint sync, link, management;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Placeholder {
        public string name;
        public long created, accessed, written, changed;
        public uint attributes;
        public long length;
        public IntPtr id;
        public uint idLen, flags;
        public int result;
        public long usn;
    }
    [DllImport("CldApi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int CfRegisterSyncRoot(string path, ref Registration registration, ref Policies policies, uint flags);
    [DllImport("CldApi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int CfCreatePlaceholders(string path, ref Placeholder item, uint count, uint flags, out uint processed);
    [DllImport("CldApi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int CfUnregisterSyncRoot(string path);

    public static void Register(string path) {
        Registration r = new Registration();
        r.size = (uint)Marshal.SizeOf(r);
        r.provider = "DiskLens test";
        r.version = "1.0";
        r.providerId = Guid.NewGuid();
        Policies p = new Policies();
        p.size = (uint)Marshal.SizeOf(p);
        p.hydration = 2;
        p.population = 2;
        Marshal.ThrowExceptionForHR(CfRegisterSyncRoot(path, ref r, ref p, 2));
    }
    public static void Create(string path, string name, bool folder, bool local) {
        Placeholder h = new Placeholder();
        h.name = name;
        h.created = h.accessed = h.written = h.changed = DateTime.UtcNow.ToFileTimeUtc();
        h.attributes = folder ? 16u : 128u;
        h.length = folder ? 0 : 8388608;
        h.id = Marshal.StringToHGlobalUni(name);
        h.idLen = (uint)name.Length * 2;
        h.flags = local ? 3u : 2u; // Mark in sync, disable on-demand population for the local folder.
        try {
            uint count;
            Marshal.ThrowExceptionForHR(CfCreatePlaceholders(path, ref h, 1, 0, out count));
            Marshal.ThrowExceptionForHR(h.result);
            if (count != 1) throw new Exception("Missing placeholder " + name);
        } finally { Marshal.FreeHGlobal(h.id); }
    }
    public static void Unregister(string path) {
        Marshal.ThrowExceptionForHR(CfUnregisterSyncRoot(path));
    }
}
'@
}

function Test-Scan([string]$Path, [int]$Folders, [switch]$ReadCloud) {
    $options = @('--json')
    if ($ReadCloud) { $options += '--cloud' }
    $data = & $Scanner @options '--' $Path
    if ($LASTEXITCODE -ne 0) { throw "Scanner failed with exit code $LASTEXITCODE" }
    $report = ConvertFrom-Json -InputObject ($data -join [Environment]::NewLine)
    $remote = @($report.topFiles | Where-Object { $_.path.EndsWith('/Remote.bin') })
    if ($report.root.files -ne 2 -or $report.root.size -ne (8MB + 4KB) -or
        $report.root.folders -ne $Folders -or $report.skipped -ne 0 -or $report.metadataErrors -ne 0 -or
        $remote.Count -ne 1 -or $remote[0].size -ne 8MB -or $remote[0].allocated -ge 64KB -or
        $report.includedCloud -ne $ReadCloud.IsPresent -or $report.cloudFolders -ne [int](!$ReadCloud) -or
        (!$ReadCloud -and $report.root.unreadable -ne 0)) {
        throw "Unexpected Cloud Files totals for $Path. $data"
    }
    Write-Output $report
}

$base = Join-Path ([IO.Path]::GetTempPath()) ('DiskLens cloud ' + [guid]::NewGuid())
$sync = Join-Path $base 'Container'
[void][IO.Directory]::CreateDirectory($sync)
try {
    [IO.File]::WriteAllBytes((Join-Path $sync 'Normal.txt'), [byte[]]::new(4096))
    [DiskLensCloudFixture]::Register($sync)
    try {
        [DiskLensCloudFixture]::Create($sync, 'Remote.bin', $false, $false)
        [DiskLensCloudFixture]::Create($sync, 'Deferred folder', $true, $false)
        [DiskLensCloudFixture]::Create($sync, 'Local folder', $true, $true)
        Test-Scan $sync 2
        Test-Scan $base 3
        # The provider is offline. Listing the deferred folder may report it unreadable.
        Test-Scan $sync 2 -ReadCloud
        if ($Smoke) {
            $options = @('--check-cloud', $sync)
            if ($Screenshot) { $options += $Screenshot }
            & $Smoke @options | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "Desktop Cloud Files check failed with exit code $LASTEXITCODE" }
        }
    } finally { [DiskLensCloudFixture]::Unregister($sync) }
} finally { Remove-Item -LiteralPath $base -Recurse -Force }
