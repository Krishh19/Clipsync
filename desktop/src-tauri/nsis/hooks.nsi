; NSIS Installer Hooks for ClipSync
; Automatically manages Windows Firewall rules for seamless local network connectivity

!macro customInstall
  DetailPrint "Configuring Windows Firewall rules for ClipSync..."
  ExecWait 'netsh advfirewall firewall delete rule name="ClipSync"'
  ExecWait 'netsh advfirewall firewall delete rule name="ClipSync Discovery"'
  ExecWait 'netsh advfirewall firewall add rule name="ClipSync" dir=in action=allow protocol=TCP localport=47821 program="$INSTDIR\clipsync-desktop.exe"'
  ExecWait 'netsh advfirewall firewall add rule name="ClipSync Discovery" dir=in action=allow protocol=UDP localport=47822 program="$INSTDIR\clipsync-desktop.exe"'
!macroend

!macro customUnInstall
  DetailPrint "Removing Windows Firewall rules for ClipSync..."
  ExecWait 'netsh advfirewall firewall delete rule name="ClipSync"'
  ExecWait 'netsh advfirewall firewall delete rule name="ClipSync Discovery"'
!macroend
