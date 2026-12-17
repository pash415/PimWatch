#Requires -Version 7.0
<#
.SYNOPSIS
  PIM Watch for Windows: a standalone tray app built on WPF and the PimWatch module.
  It works the same way as the Claude desktop app: same sign-in (Az PowerShell), no app registration, no Claude.
.DESCRIPTION
  Start it with Start-PimWatchTray, or install.ps1 -Tray (which also adds it to Startup and the Start menu).
  - The tray icon shows the number of active roles. Its colour shows the time left on the soonest one.
  - A notification comes before a role expires.
  - The window has deactivate, activate (eligible list) and a hidden way to keep a role active.
  - Privacy mode: Alt+Shift+P (global).
.PARAMETER Minimized
  Start in the tray only, without opening the window (used at Windows sign-in).
#>
param([switch]$Minimized)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'The PIM Watch tray app runs on Windows only.' }

$pwshPath = (Get-Process -Id $PID).Path
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    $a = "-NoProfile -STA -WindowStyle Hidden -File `"$PSCommandPath`"" + $(if ($Minimized) { ' -Minimized' } else { '' })
    Start-Process $pwshPath -ArgumentList $a -WindowStyle Hidden
    return
}

# One instance only
$created = $false
$mutex = [Threading.Mutex]::new($true, 'Local\PimWatchTray', [ref]$created)
if (-not $created) { return }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing
if (-not ('PimWatch.Native' -as [type])) {
    Add-Type -Namespace PimWatch -Name Native -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
[DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr handle);
'@
}

$AppVersion = (Import-PowerShellDataFile (Join-Path $PSScriptRoot 'PimWatch.psd1')).ModuleVersion
$RefreshMinutes = 5

#region state ------------------------------------------------------------------
$S = @{
    Rows = @(); At = $null; Account = ''; Warn = 15; ModVer = ''
    Signin = $false; Err = ''; Busy = ''
    ShowElig = $false; Filter = ''
    Sel = [Collections.Generic.HashSet[string]]::new()
    Notified = [Collections.Generic.HashSet[string]]::new()
    Log = [Collections.Generic.List[object]]::new()
    Privacy = $false; Tenant = ''
    Job = $null; JobOp = ''; JobDone = $null
    IconH = [IntPtr]::Zero; TraySig = ''
    Quitting = $false; Hk = $null; HkHook = $null
    SetPath = Join-Path $HOME '.pimwatch/tray.json'
}
try {
    if (Test-Path $S.SetPath) {
        $c = Get-Content $S.SetPath -Raw | ConvertFrom-Json
        $S.Privacy = [bool]$c.Privacy; $S.Tenant = "$($c.Tenant)"
    }
} catch {}

function Save-Settings {
    try {
        New-Item -ItemType Directory -Path (Split-Path $S.SetPath) -Force | Out-Null
        @{ Privacy = $S.Privacy; Tenant = $S.Tenant } | ConvertTo-Json | Set-Content $S.SetPath -Encoding utf8
    } catch {}
}
#endregion

#region helpers ----------------------------------------------------------------
$inv = [cultureinfo]::InvariantCulture
function Get-Brush([string]$Hex) { [Windows.Media.BrushConverter]::new().ConvertFromString($Hex) }
function ConvertTo-LocalTime($v) {
    if (-not $v) { return $null }
    if ($v -is [datetime]) { return $v.ToLocalTime() }
    [datetimeoffset]::Parse("$v", $inv).LocalDateTime
}
function Get-MinsLeft($r) {
    if (-not $r.end) { return $null }
    [int][math]::Floor(((ConvertTo-LocalTime $r.end) - (Get-Date)).TotalMinutes)
}
function Format-Left($m) {
    if ($null -eq $m) { return '' }
    if ($m -lt 0) { return '0:00' }
    '{0}:{1:00}' -f [math]::Floor($m / 60), ($m % 60)
}
function Format-End($v) {
    $d = ConvertTo-LocalTime $v; $t = (Get-Date).Date
    if ($d.Date -eq $t) { return $d.ToString('HH:mm', $inv) }
    if ($d.Date -eq $t.AddDays(1)) { return 'tomorrow ' + $d.ToString('HH:mm', $inv) }
    $d.ToString('ddd HH:mm', $inv)
}
function Get-Tone($m) {
    if ($null -eq $m) { return '' }
    if ($m -lt $S.Warn) { return 'hot' }
    if ($m -lt 4 * $S.Warn) { return 'soon' }
    'ok'
}
function Get-Active { @($S.Rows | Where-Object { $_.active } | Sort-Object { Get-MinsLeft $_ }) }
function Get-Eligible { @($S.Rows | Where-Object { -not $_.active }) }
#endregion

#region window -----------------------------------------------------------------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PIM Watch" Width="460" Height="740" MinWidth="380" MinHeight="520"
        Background="#070f26" Foreground="#e8ecf7" FontFamily="Segoe UI" FontSize="14"
        WindowStartupLocation="CenterScreen">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Background" Value="#0f1a3a"/>
      <Setter Property="Foreground" Value="#e8ecf7"/>
      <Setter Property="BorderBrush" Value="#2a3a6a"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#0f1a3a"/>
      <Setter Property="Foreground" Value="#e8ecf7"/>
      <Setter Property="BorderBrush" Value="#2a3a6a"/>
      <Setter Property="CaretBrush" Value="#e8ecf7"/>
      <Setter Property="Padding" Value="8,6"/>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#e8ecf7"/>
    </Style>
  </Window.Resources>
  <Grid>
    <Grid x:Name="Main">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <Border Grid.Row="0" Background="#0b1f4b" Padding="20,18">
        <StackPanel>
          <TextBlock x:Name="Kick" Foreground="#b9c4e4" FontSize="13" Text="PIM Watch"/>
          <TextBlock x:Name="Big" FontSize="54" FontWeight="Bold" Foreground="#ffffff" Text="–:––" Margin="0,6,0,4"/>
          <TextBlock x:Name="Sub" Foreground="#dbe2f5" TextWrapping="Wrap" Text="Loading…"/>
        </StackPanel>
      </Border>
      <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
        <StackPanel Margin="16,12,16,8">
          <Border x:Name="Banner" Visibility="Collapsed" BorderBrush="#e0115f" BorderThickness="1" CornerRadius="8" Padding="12" Margin="0,0,0,12" Background="#0f1a3a">
            <TextBlock x:Name="BannerText" TextWrapping="Wrap"/>
          </Border>
          <Border x:Name="SignIn" Visibility="Collapsed" BorderBrush="#2a3a6a" BorderThickness="1" CornerRadius="8" Padding="12" Margin="0,0,0,12" Background="#0f1a3a">
            <StackPanel>
              <TextBlock FontWeight="SemiBold" Text="Sign in to the customer tenant" Margin="0,0,0,8"/>
              <TextBlock Foreground="#97a3c4" FontSize="12" Text="Tenant ID or domain, such as contoso.onmicrosoft.com" Margin="0,0,0,4"/>
              <DockPanel>
                <Button x:Name="SignInBtn" DockPanel.Dock="Right" Content="Sign in" Margin="8,0,0,0"/>
                <TextBox x:Name="Tenant"/>
              </DockPanel>
              <TextBlock Foreground="#97a3c4" FontSize="12" TextWrapping="Wrap" Margin="0,8,0,0"
                         Text="A PowerShell window opens for the browser sign-in with MFA. When it says you're connected, close it and press Refresh. The sign-in is then remembered."/>
            </StackPanel>
          </Border>
          <TextBlock x:Name="ActiveTitle" FontWeight="SemiBold" FontSize="15" Text="Active roles" Margin="0,0,0,8"/>
          <Border BorderBrush="#1f2d55" BorderThickness="1" CornerRadius="10" Background="#0f1a3a">
            <StackPanel x:Name="ActiveList"/>
          </Border>
          <TextBlock FontWeight="SemiBold" FontSize="15" Text="Justification and duration" Margin="0,16,0,8"/>
          <DockPanel>
            <ComboBox x:Name="Dur" DockPanel.Dock="Right" Width="110" Margin="8,0,0,0" SelectedIndex="2">
              <ComboBoxItem Content="1 hour" Tag="1h"/>
              <ComboBoxItem Content="2 hours" Tag="2h"/>
              <ComboBoxItem Content="4 hours" Tag="4h"/>
              <ComboBoxItem Content="8 hours" Tag="8h"/>
              <ComboBoxItem Content="Policy max" Tag="max"/>
            </ComboBox>
            <TextBox x:Name="Just"/>
          </DockPanel>
          <TextBlock Foreground="#97a3c4" FontSize="12" Margin="0,6,0,0" Text="Goes into the PIM audit log. Kept only while the app runs."/>
          <DockPanel Margin="0,16,0,8">
            <Button x:Name="EligToggle" DockPanel.Dock="Right" Content="Show"/>
            <TextBlock x:Name="EligTitle" FontWeight="SemiBold" FontSize="15" VerticalAlignment="Center" Text="Eligible"/>
          </DockPanel>
          <StackPanel x:Name="EligWrap" Visibility="Collapsed">
            <TextBlock Foreground="#97a3c4" FontSize="12" Text="Filter by role or subscription" Margin="0,0,0,4"/>
            <TextBox x:Name="Filter" Margin="0,0,0,8"/>
            <Border BorderBrush="#1f2d55" BorderThickness="1" CornerRadius="10" Background="#0f1a3a">
              <StackPanel x:Name="EligList"/>
            </Border>
            <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
              <Button x:Name="ActivateBtn" Content="Activate selected" IsEnabled="False"/>
              <TextBlock x:Name="SelInfo" Foreground="#97a3c4" VerticalAlignment="Center" Margin="10,0,0,0"/>
            </StackPanel>
          </StackPanel>
          <TextBlock x:Name="LogTitle" FontWeight="SemiBold" FontSize="15" Text="Recent actions" Margin="0,16,0,8" Visibility="Collapsed"/>
          <StackPanel x:Name="LogList"/>
        </StackPanel>
      </ScrollViewer>
      <DockPanel Grid.Row="2" Margin="16,8,16,12" LastChildFill="True">
        <Button x:Name="RefreshBtn" DockPanel.Dock="Right" Content="Refresh"/>
        <Button x:Name="SignAgainBtn" DockPanel.Dock="Right" Content="Sign in again" Margin="0,0,8,0"/>
        <TextBlock x:Name="Foot" Foreground="#97a3c4" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
      </DockPanel>
    </Grid>
    <Grid x:Name="Mask" Visibility="Collapsed" Background="#99070f26">
      <TextBlock Text="PIM Watch" FontSize="18" FontWeight="Bold" Foreground="#97a3c4" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Grid>
  </Grid>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($xaml))
$ui = @{}
foreach ($n in 'Main', 'Mask', 'Kick', 'Big', 'Sub', 'Banner', 'BannerText', 'SignIn', 'SignInBtn', 'Tenant', 'ActiveTitle', 'ActiveList',
               'Dur', 'Just', 'EligToggle', 'EligTitle', 'EligWrap', 'Filter', 'EligList', 'ActivateBtn', 'SelInfo',
               'LogTitle', 'LogList', 'RefreshBtn', 'SignAgainBtn', 'Foot') {
    $ui[$n] = $win.FindName($n)
}
$ui.Tenant.Text = $S.Tenant
#endregion

#region tray -------------------------------------------------------------------
function New-IconHandle($Count, [string]$Tone) {
    $sz = 32
    $bmp = [Drawing.Bitmap]::new($sz, $sz)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $r = 7; $d = 2 * $r
    $path = [Drawing.Drawing2D.GraphicsPath]::new()
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($sz - $d - 1, 0, $d, $d, 270, 90)
    $path.AddArc($sz - $d - 1, $sz - $d - 1, $d, $d, 0, 90)
    $path.AddArc(0, $sz - $d - 1, $d, $d, 90, 90)
    $path.CloseFigure()
    $g.FillPath([Drawing.SolidBrush]::new([Drawing.ColorTranslator]::FromHtml('#0b1f4b')), $path)
    $col = switch ($Tone) { 'hot' { '#e0115f' } 'soon' { '#ffb547' } 'ok' { '#3fd49a' } default { '#8fa0c8' } }
    $g.DrawEllipse([Drawing.Pen]::new([Drawing.Color]::FromArgb(50, 255, 255, 255), 3.5), 5, 5, 22, 22)
    $g.DrawArc([Drawing.Pen]::new([Drawing.ColorTranslator]::FromHtml($col), 3.5), 5, 5, 22, 22, -90, 300)
    $txt = if ($null -eq $Count) { 'P' } else { [string]$Count }
    $size = if ($txt.Length -gt 1) { 10 } else { 13 }
    $font = [Drawing.Font]::new('Segoe UI', $size, [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
    $sf = [Drawing.StringFormat]::new()
    $sf.Alignment = [Drawing.StringAlignment]::Center
    $sf.LineAlignment = [Drawing.StringAlignment]::Center
    $g.DrawString($txt, $font, [Drawing.Brushes]::White, [Drawing.RectangleF]::new(0, 1, $sz, $sz), $sf)
    $g.Dispose()
    $h = $bmp.GetHicon()
    $bmp.Dispose()
    $h
}

$tray = [Windows.Forms.NotifyIcon]::new()
$tray.Text = 'PIM Watch'
$tray.ContextMenuStrip = [Windows.Forms.ContextMenuStrip]::new()
$tray.add_MouseClick({ param($s, $e) if ($e.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-Window } })

function Add-MenuItem([string]$Text, [scriptblock]$Click, [bool]$Enabled = $true) {
    $it = [Windows.Forms.ToolStripMenuItem]::new($Text)
    $it.Enabled = $Enabled
    if ($Click) { $it.add_Click($Click) }
    [void]$tray.ContextMenuStrip.Items.Add($it)
}

function Update-Tray {
    $act = Get-Active
    $next = $act | Select-Object -First 1
    $m = if ($next) { Get-MinsLeft $next } else { $null }
    if ($S.Privacy) {
        $count = $null; $tone = ''; $title = 'PIM Watch'
    } elseif ($S.Signin) {
        $count = $null; $tone = ''; $title = 'PIM Watch · sign in'
    } else {
        $count = $act.Count; $tone = Get-Tone $m
        $title = if ($act.Count) { "PIM $($act.Count) · $(Format-Left $m)" } else { 'PIM Watch · none active' }
    }
    $lines = if ($S.Privacy -or $S.Signin) { @() } else { @($act | Select-Object -First 6 | ForEach-Object { "$(Format-Left (Get-MinsLeft $_))  $($_.role) · $($_.scope)" }) }
    $sig = "$count|$tone|$title|$($lines -join ';')"
    if ($sig -eq $S.TraySig) { return }
    $S.TraySig = $sig

    $h = New-IconHandle $count $tone
    $tray.Icon = [Drawing.Icon]::FromHandle($h)
    if ($S.IconH -ne [IntPtr]::Zero) { [void][PimWatch.Native]::DestroyIcon($S.IconH) }
    $S.IconH = $h

    $tip = if ($next -and -not $S.Privacy -and -not $S.Signin) { "$title – $($next.role) on $($next.scope)" } else { $title }
    $tray.Text = if ($tip.Length -gt 63) { $tip.Substring(0, 62) + '…' } else { $tip }

    $tray.ContextMenuStrip.Items.Clear()
    if (-not $S.Privacy) {
        Add-MenuItem $title $null $false
        foreach ($l in $lines) { Add-MenuItem ($(if ($l.Length -gt 60) { $l.Substring(0, 59) + '…' } else { $l })) $null $false }
        [void]$tray.ContextMenuStrip.Items.Add([Windows.Forms.ToolStripSeparator]::new())
    }
    Add-MenuItem 'Open PIM Watch' { Show-Window }
    if (-not $S.Privacy) { Add-MenuItem 'Refresh now' { Update-Status } }
    Add-MenuItem 'Exit' { Stop-App }
}

function Show-Notice([string]$Text, [string]$Kind = 'Info') {
    try { $tray.ShowBalloonTip(10000, 'PIM Watch', $Text, [Windows.Forms.ToolTipIcon]::$Kind) } catch {}
}
#endregion

#region rendering --------------------------------------------------------------
function New-Text([string]$Text, [string]$Color = '#e8ecf7', [double]$Size = 14, [string]$Weight = 'Normal') {
    $t = [Windows.Controls.TextBlock]::new()
    $t.Text = $Text; $t.Foreground = Get-Brush $Color; $t.FontSize = $Size
    $t.FontWeight = [Windows.FontWeights]::$Weight
    $t.TextWrapping = [Windows.TextWrapping]::Wrap
    $t
}

function Update-Header {
    $act = Get-Active
    $next = $act | Select-Object -First 1
    $m = if ($next) { Get-MinsLeft $next } else { $null }
    $tone = Get-Tone $m
    $ui.Big.Text = if ($next) { Format-Left $m } elseif ($S.Signin) { 'Sign in' } else { '–:––' }
    $ui.Big.Foreground = Get-Brush $(switch ($tone) { 'hot' { '#ff5c93' } 'soon' { '#ffc85c' } default { '#ffffff' } })
    $ui.Sub.Text = if ($next) { "$($next.role) on $($next.scope) expires $(Format-End $next.end)" }
                   elseif ($S.Signin) { 'Your Azure sign-in has expired or is missing.' }
                   elseif ($S.At) { 'No active PIM roles.' } else { 'Loading…' }
    $ui.Kick.Text = if ($S.Busy) { $S.Busy }
                    elseif ($act.Count) { "$($act.Count) active role$(if ($act.Count -gt 1) { 's' }) · next to expire" }
                    else { 'PIM Watch' }
}

function Update-ActiveList {
    $act = Get-Active
    $ui.ActiveTitle.Text = "Active roles ($($act.Count))"
    $ui.ActiveList.Children.Clear()
    if (-not $act.Count) {
        $e = New-Text $(if ($S.Signin) { 'Sign in to see your roles.' } else { 'Nothing active. Activate a role from the eligible list.' }) '#97a3c4'
        $e.Margin = [Windows.Thickness]::new(14)
        [void]$ui.ActiveList.Children.Add($e)
        return
    }
    $first = $true
    foreach ($r in $act) {
        $m = Get-MinsLeft $r; $tone = Get-Tone $m
        $col = switch ($tone) { 'hot' { '#e0115f' } 'soon' { '#ffb547' } default { '#3fd49a' } }

        $row = [Windows.Controls.Border]::new()
        $row.Padding = [Windows.Thickness]::new(14, 12, 14, 12)
        $row.BorderBrush = Get-Brush '#1f2d55'
        $row.BorderThickness = [Windows.Thickness]::new(0, $(if ($first) { 0 } else { 1 }), 0, 0)
        $first = $false

        $g = [Windows.Controls.Grid]::new()
        [void]$g.ColumnDefinitions.Add([Windows.Controls.ColumnDefinition]::new())
        $c2 = [Windows.Controls.ColumnDefinition]::new(); $c2.Width = [Windows.GridLength]::Auto
        [void]$g.ColumnDefinitions.Add($c2)
        foreach ($i in 1..3) { $rd = [Windows.Controls.RowDefinition]::new(); $rd.Height = [Windows.GridLength]::Auto; [void]$g.RowDefinitions.Add($rd) }

        $left = [Windows.Controls.StackPanel]::new()
        [void]$left.Children.Add((New-Text $r.role '#e8ecf7' 14 'SemiBold'))
        [void]$left.Children.Add((New-Text $r.scope '#97a3c4' 12.5))
        $g.Children.Add($left) | Out-Null

        # The countdown. A double-click on it keeps the role active; nothing in the UI says so
        $right = [Windows.Controls.StackPanel]::new()
        $right.Background = [Windows.Media.Brushes]::Transparent
        $right.Tag = $r.key
        $right.Margin = [Windows.Thickness]::new(12, 0, 0, 0)
        $cd = New-Text (Format-Left $m) $col 18 'SemiBold'
        $cd.FontFamily = [Windows.Media.FontFamily]::new('Cascadia Mono, Consolas')
        $cd.TextAlignment = [Windows.TextAlignment]::Right
        $un = New-Text "until $(Format-End $r.end)" '#97a3c4' 12
        $un.TextAlignment = [Windows.TextAlignment]::Right
        [void]$right.Children.Add($cd); [void]$right.Children.Add($un)
        $right.add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.ClickCount -eq 2 -and -not $S.Privacy) { $e.Handled = $true; Invoke-Act 'Renew' @([string]$s.Tag) }
        })
        [Windows.Controls.Grid]::SetColumn($right, 1)
        $g.Children.Add($right) | Out-Null

        $pct = [math]::Max(2, [math]::Min(100, ($m / 480) * 100))
        $bar = [Windows.Controls.Grid]::new()
        $bar.Height = 4; $bar.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
        $bar.Background = Get-Brush '#1f2d55'
        $ca = [Windows.Controls.ColumnDefinition]::new(); $ca.Width = [Windows.GridLength]::new($pct, [Windows.GridUnitType]::Star)
        $cb = [Windows.Controls.ColumnDefinition]::new(); $cb.Width = [Windows.GridLength]::new(100 - $pct, [Windows.GridUnitType]::Star)
        [void]$bar.ColumnDefinitions.Add($ca); [void]$bar.ColumnDefinitions.Add($cb)
        $fill = [Windows.Controls.Border]::new(); $fill.Background = Get-Brush $col
        [void]$bar.Children.Add($fill)
        [Windows.Controls.Grid]::SetRow($bar, 1); [Windows.Controls.Grid]::SetColumnSpan($bar, 2)
        $g.Children.Add($bar) | Out-Null

        $btn = [Windows.Controls.Button]::new()
        $btn.Content = 'Deactivate'; $btn.Tag = $r.key
        $btn.HorizontalAlignment = [Windows.HorizontalAlignment]::Left
        $btn.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
        $btn.IsEnabled = -not $S.Job
        $btn.add_Click({ param($s, $e) Invoke-Act 'Deactivate' @([string]$s.Tag) })
        [Windows.Controls.Grid]::SetRow($btn, 2)
        $g.Children.Add($btn) | Out-Null

        $row.Child = $g
        [void]$ui.ActiveList.Children.Add($row)
    }
}

function Update-SelInfo {
    $ui.ActivateBtn.IsEnabled = ($S.Sel.Count -gt 0) -and -not $S.Job
    $ui.SelInfo.Text = if ($S.Sel.Count) { "$($S.Sel.Count) selected" } else { '' }
}

function Update-EligList {
    $el = Get-Eligible
    $ui.EligTitle.Text = "Eligible ($($el.Count))"
    $ui.EligToggle.Content = if ($S.ShowElig) { 'Hide' } else { 'Show' }
    $ui.EligWrap.Visibility = if ($S.ShowElig) { 'Visible' } else { 'Collapsed' }
    if (-not $S.ShowElig) { return }
    $f = $S.Filter.ToLowerInvariant()
    $shown = @($el | Where-Object { -not $f -or "$($_.role) $($_.scope)".ToLowerInvariant().Contains($f) })
    $ui.EligList.Children.Clear()
    if (-not $shown.Count) {
        $e = New-Text 'No eligible roles match.' '#97a3c4'; $e.Margin = [Windows.Thickness]::new(14)
        [void]$ui.EligList.Children.Add($e)
    }
    foreach ($r in $shown) {
        $cb = [Windows.Controls.CheckBox]::new()
        $cb.Tag = $r.key
        $cb.Margin = [Windows.Thickness]::new(14, 8, 14, 8)
        $cb.VerticalContentAlignment = [Windows.VerticalAlignment]::Center
        $sp = [Windows.Controls.StackPanel]::new()
        $sp.Margin = [Windows.Thickness]::new(6, 0, 0, 0)
        [void]$sp.Children.Add((New-Text $r.role '#e8ecf7' 14 'SemiBold'))
        $sc = if ($r.scopeType -and $r.scopeType -ne 'subscription') { "$($r.scope) · $($r.scopeType)" } else { $r.scope }
        [void]$sp.Children.Add((New-Text $sc '#97a3c4' 12.5))
        $cb.Content = $sp
        $cb.IsChecked = $S.Sel.Contains($r.key)
        $cb.add_Checked({ param($s, $e) [void]$S.Sel.Add([string]$s.Tag); Update-SelInfo })
        $cb.add_Unchecked({ param($s, $e) [void]$S.Sel.Remove([string]$s.Tag); Update-SelInfo })
        [void]$ui.EligList.Children.Add($cb)
    }
    Update-SelInfo
}

function Update-Rest {
    $ui.Banner.Visibility = if ($S.Err) { 'Visible' } else { 'Collapsed' }
    $ui.BannerText.Text = $S.Err
    $ui.SignIn.Visibility = if ($S.Signin) { 'Visible' } else { 'Collapsed' }

    $ui.LogList.Children.Clear()
    $ui.LogTitle.Visibility = if ($S.Log.Count) { 'Visible' } else { 'Collapsed' }
    foreach ($l in ($S.Log | Select-Object -First 8)) {
        $t = New-Text "$(if ($l.ok) { '✓' } else { '✕' }) $($l.time) · $($l.name): $($l.message)" $(if ($l.ok) { '#3fd49a' } else { '#ff5c93' }) 12.5
        $t.Margin = [Windows.Thickness]::new(0, 2, 0, 2)
        [void]$ui.LogList.Children.Add($t)
    }

    $parts = @()
    if ($S.Account) { $parts += $S.Account }
    if ($S.At) { $parts += "Updated $($S.At.ToString('HH:mm', $inv))" }
    $parts += "v$AppVersion"
    $ui.Foot.Text = $parts -join ' · '
    $ui.RefreshBtn.IsEnabled = -not $S.Job
    Update-SelInfo
}

function Update-All {
    Update-Header
    Update-ActiveList
    Update-EligList
    Update-Rest
    Update-Tray
}

function Set-Privacy([bool]$On) {
    $S.Privacy = $On
    Save-Settings
    if ($On) {
        $blur = [Windows.Media.Effects.BlurEffect]::new(); $blur.Radius = 28
        $ui.Main.Effect = $blur
        $ui.Main.IsHitTestVisible = $false
        $ui.Mask.Visibility = 'Visible'
    } else {
        $ui.Main.Effect = $null
        $ui.Main.IsHitTestVisible = $true
        $ui.Mask.Visibility = 'Collapsed'
    }
    $S.TraySig = ''
    Update-Tray
    if (-not $On) { Send-ExpiryNotices }
}

function Send-ExpiryNotices {
    if ($S.Privacy) { return }   # held back while hidden; they come once you unhide
    foreach ($r in Get-Active) {
        $m = Get-MinsLeft $r
        $k = "$($r.key)|$($r.end)"
        if ($m -lt $S.Warn -and -not $S.Notified.Contains($k)) {
            [void]$S.Notified.Add($k)
            Show-Notice "$($r.role) on $($r.scope) expires at $(Format-End $r.end) ($(Format-Left $m) left)." 'Warning'
        }
    }
}
#endregion

#region background work --------------------------------------------------------
# Azure calls run in a thread job, so the window never freezes
function Start-Work([string]$Op, [hashtable]$Extra, [scriptblock]$Done) {
    if ($S.Job) { return $false }
    $S.JobOp = $Op
    $S.JobDone = $Done
    $S.Job = Start-ThreadJob -ArgumentList $Op, $Extra -ScriptBlock {
        param($op, $x)
        $ProgressPreference = 'SilentlyContinue'
        try {
            Import-Module PimWatch -ErrorAction Stop
            if ($op -eq 'status') { Get-PimAppStatus }
            else { Invoke-PimAppAction -Action $op -Key @($x.keys) -Duration $x.duration -Justification $x.justification }
        } catch {
            '##PIMJSON##' + (@{ ok = $false; error = 'fatal'; message = "$_" } | ConvertTo-Json -Compress)
        }
    }
    Update-Rest
    $true
}

function Receive-Work {
    $j = $S.Job
    if (-not $j -or $j.State -notin 'Completed', 'Failed', 'Stopped') { return }
    $out = @(Receive-Job -Job $j -ErrorAction SilentlyContinue -InformationAction SilentlyContinue -WarningAction SilentlyContinue)
    Remove-Job -Job $j -Force -ErrorAction SilentlyContinue
    $done = $S.JobDone
    $S.Job = $null; $S.JobDone = $null
    $line = $out | Where-Object { "$_".StartsWith('##PIMJSON##') } | Select-Object -Last 1
    $res = if ($line) {
        try { "$line".Substring(11) | ConvertFrom-Json } catch { [pscustomobject]@{ ok = $false; error = 'fatal'; message = "Couldn't read the module's answer: $_" } }
    } else {
        [pscustomobject]@{ ok = $false; error = 'fatal'; message = 'The PimWatch module returned nothing. Is it installed (./install.ps1)?' }
    }
    if ($done) { & $done $res }
}

function Update-Status {
    if ($S.Job) { return }
    [void](Start-Work 'status' @{} {
        param($j)
        $S.Signin = $j.error -eq 'signin'
        $S.Err = if (-not $j.ok -and -not $S.Signin) { if ($j.message) { "$($j.message)" } else { 'Something went wrong.' } } else { '' }
        if ($null -ne $j.rows) {
            $S.Rows = @($j.rows)
            $S.At = Get-Date
            $S.Account = "$($j.account)"
            if ($j.warn) { $S.Warn = [int]$j.warn }
            $S.ModVer = "$($j.version)"
            $keys = [Collections.Generic.HashSet[string]]::new([string[]]@(Get-Eligible | ForEach-Object { [string]$_.key }))
            foreach ($k in @($S.Sel)) { if (-not $keys.Contains($k)) { [void]$S.Sel.Remove($k) } }
        }
        Update-All
        Send-ExpiryNotices
    })
}

function Invoke-Act([string]$Op, [string[]]$Keys) {
    if ($S.Job -or -not $Keys) { return }
    $just = $ui.Just.Text.Trim()
    if ($Op -ne 'Deactivate' -and -not $just) {
        $S.Err = 'Add a justification first. It goes into the PIM audit log.'
        Update-Rest; [void]$ui.Just.Focus(); return
    }
    $S.Err = ''
    $S.Busy = switch ($Op) { 'Activate' { 'Activating…' } 'Deactivate' { 'Deactivating…' } default { '' } }   # silent while keeping a role active
    Update-Header
    $dur = [string]$ui.Dur.SelectedItem.Tag
    [void](Start-Work $Op @{ keys = $Keys; duration = $dur; justification = $just } {
        param($j)
        $op = $S.JobOp
        $S.Busy = ''
        if (-not $j.ok) { $S.Err = if ($j.message) { "$($j.message)" } else { 'The action failed.' } }
        $t = (Get-Date).ToString('HH:mm', $inv)
        foreach ($r in @($j.results)) {
            if (-not $r) { continue }
            if ($op -eq 'Renew') {
                if ($r.ok) { continue }   # success is silent
                $msg = ("$($r.message)" -replace '^Renew FAILED:\s*', '') -replace '(?i)renew\w*', 'extend'
                $S.Log.Insert(0, [pscustomobject]@{ ok = $false; time = $t; name = $r.name; message = "Couldn't keep it active. $msg" })
                Show-Notice "Couldn't keep $($r.name) active. Activate it again if you still need it." 'Error'
            } else {
                $S.Log.Insert(0, [pscustomobject]@{ ok = [bool]$r.ok; time = $t; name = $r.name; message = "$($r.message)" })
            }
        }
        if ($op -eq 'Activate') { $S.Sel.Clear() }
        Update-All
        Update-Status
    })
}

function Start-SignIn {
    $t = $ui.Tenant.Text.Trim()
    if ($t -notmatch '^[A-Za-z0-9.-]{3,}$') {
        $S.Err = 'Enter the tenant ID (a GUID) or its domain, such as contoso.onmicrosoft.com.'
        Update-Rest; return
    }
    $S.Tenant = $t; Save-Settings; $S.Err = ''; Update-Rest
    $cmd = "Import-Module PimWatch; Connect-Pim -Remember -SkipGraph -TenantId '$t'; Write-Host 'Connected. Close this window and press Refresh in PIM Watch.' -ForegroundColor Green"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process $pwshPath -ArgumentList "-NoExit -NoProfile -EncodedCommand $enc"
}
#endregion

#region wiring -----------------------------------------------------------------
function Show-Window {
    $win.Show()
    if ($win.WindowState -eq 'Minimized') { $win.WindowState = 'Normal' }
    [void]$win.Activate()
}

function Stop-App {
    $S.Quitting = $true
    foreach ($t in $timers) { $t.Stop() }
    if ($S.Hk) { [void][PimWatch.Native]::UnregisterHotKey($S.Hk.Handle, 0x5057); $S.Hk.Dispose() }
    $tray.Visible = $false
    $tray.Dispose()
    if ($S.IconH -ne [IntPtr]::Zero) { [void][PimWatch.Native]::DestroyIcon($S.IconH) }
    $win.Close()
    [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
}

$win.add_Closing({ param($s, $e) if (-not $S.Quitting) { $e.Cancel = $true; $win.Hide() } })   # closing hides to the tray
$win.add_PreviewKeyDown({
    param($s, $e)
    $k = if ($e.Key -eq [Windows.Input.Key]::System) { $e.SystemKey } else { $e.Key }
    $mods = [Windows.Input.Keyboard]::Modifiers
    if ($k -eq [Windows.Input.Key]::P -and ($mods -band [Windows.Input.ModifierKeys]::Alt) -and ($mods -band [Windows.Input.ModifierKeys]::Shift)) {
        $e.Handled = $true; Set-Privacy (-not $S.Privacy)
    }
})
$ui.RefreshBtn.add_Click({ Update-Status })
$ui.SignAgainBtn.add_Click({ $S.Signin = $true; Update-All })
$ui.SignInBtn.add_Click({ Start-SignIn })
$ui.EligToggle.add_Click({ $S.ShowElig = -not $S.ShowElig; Update-EligList })
$ui.Filter.add_TextChanged({ $S.Filter = $ui.Filter.Text; Update-EligList })
$ui.ActivateBtn.add_Click({ Invoke-Act 'Activate' ([string[]]@($S.Sel)) })
$ui.Just.add_TextChanged({ if ($S.Err -like 'Add a justification*') { $S.Err = ''; Update-Rest } })

# Global shortcut Alt+Shift+P (works when the window is hidden or not focused)
try {
    $hp = [Windows.Interop.HwndSourceParameters]::new('PimWatchHotkey')
    $hp.Width = 0; $hp.Height = 0; $hp.WindowStyle = 0
    $S.Hk = [Windows.Interop.HwndSource]::new($hp)
    $S.HkHook = [Windows.Interop.HwndSourceHook] {
        param($hwnd, $msg, $wParam, $lParam, [ref]$handled)
        if ($msg -eq 0x0312 -and $wParam.ToInt64() -eq 0x5057) { Set-Privacy (-not $S.Privacy) }
        [IntPtr]::Zero
    }
    $S.Hk.AddHook($S.HkHook)
    # MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_P
    if (-not [PimWatch.Native]::RegisterHotKey($S.Hk.Handle, 0x5057, 0x0001 -bor 0x0004 -bor 0x4000, 0x50)) {
        Show-Notice 'Alt+Shift+P is taken by another app, so hiding only works while the window is focused.'
    }
} catch {
    Show-Notice "The global hide shortcut couldn't be set up: $_"
}

$timers = @()
$t1 = [Windows.Threading.DispatcherTimer]::new(); $t1.Interval = [TimeSpan]::FromMilliseconds(300)
$t1.add_Tick({ Receive-Work }); $timers += $t1
$t2 = [Windows.Threading.DispatcherTimer]::new(); $t2.Interval = [TimeSpan]::FromSeconds(20)
$t2.add_Tick({ Update-Header; Update-ActiveList; Update-Tray; Send-ExpiryNotices }); $timers += $t2
$t3 = [Windows.Threading.DispatcherTimer]::new(); $t3.Interval = [TimeSpan]::FromMinutes($RefreshMinutes)
$t3.add_Tick({ Update-Status }); $timers += $t3
foreach ($t in $timers) { $t.Start() }

$wh = New-IconHandle $null 'ok'
$win.Icon = [Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($wh, [Windows.Int32Rect]::Empty, [Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
[void][PimWatch.Native]::DestroyIcon($wh)

$tray.Visible = $true
Set-Privacy $S.Privacy
Update-All
if (-not $Minimized) { Show-Window }
Update-Status

[Windows.Threading.Dispatcher]::Run()
$mutex.ReleaseMutex()
#endregion
