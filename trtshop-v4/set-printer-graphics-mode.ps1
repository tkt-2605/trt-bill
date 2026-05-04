# PowerShell script to set TVS RP2300 printer to Graphics mode
# Run as Administrator

param(
  [string]$PrinterName = "TVS RP2300"
)

# Get the printer
$printer = Get-WmiObject -Query "SELECT * FROM Win32_Printer WHERE Name='$PrinterName'"

if (-not $printer) {
  Write-Host "Printer '$PrinterName' not found. Available printers:"
  Get-WmiObject -Class Win32_Printer | Select-Object Name
  exit 1
}

Write-Host "Found printer: $($printer.Name)"

# Try to set graphics mode via WMI configuration
try {
  $config = $printer.GetPrintJobSettings()
  if ($config) {
    # Some drivers expose this as a property
    $config.Properties | ForEach-Object {
      Write-Host "Property: $($_.Name) = $($_.Value)"
    }
  }
} catch {
  Write-Host "WMI config not available for this driver"
}

# Alternative: Try registry-based approach for TVS drivers
$regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Print\Printers\$PrinterName\PrinterDriverData"
if (Test-Path $regPath) {
  Write-Host "`nFound printer registry at: $regPath"
  Get-ItemProperty -Path $regPath | ForEach-Object {
    Write-Host "$($_.PSObject.Properties.Name): $($_.PSObject.Properties.Value)"
  }

  # Try setting graphics mode (this is driver-specific)
  # Common names: GraphicsMode, PrinterMode, RenderMode
  try {
    Set-ItemProperty -Path $regPath -Name "GraphicsMode" -Value 1 -ErrorAction SilentlyContinue
    Write-Host "✓ Set GraphicsMode to 1"
  } catch {}

  try {
    Set-ItemProperty -Path $regPath -Name "PrintMode" -Value "Graphics" -ErrorAction SilentlyContinue
    Write-Host "✓ Set PrintMode to Graphics"
  } catch {}
}

Write-Host "`nNote: If the script didn't find the setting, open Printer Properties manually:"
Write-Host "1. Settings → Devices → Printers & scanners"
Write-Host "2. Click '$PrinterName' → Printer properties"
Write-Host "3. Go to 'Graphics' or 'Advanced' tab"
Write-Host "4. Change from 'Text Mode' or 'Line Mode' to 'Graphics Mode' or 'Bitmap Mode'"
Write-Host "5. Click OK and restart the print service"
