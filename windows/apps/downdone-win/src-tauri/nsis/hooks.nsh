!macro NSIS_HOOK_PREFINISHPAGE
  !define MUI_FINISHPAGE_LINK "README (Install & Setup Guide)"
  !define MUI_FINISHPAGE_LINK_LOCATION "$INSTDIR\README"
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Register downdone:// custom URL protocol (per-user HKCU)
  WriteRegStr HKCU "Software\Classes\downdone" "" "URL:DownDone Share Protocol"
  WriteRegStr HKCU "Software\Classes\downdone" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\downdone\DefaultIcon" "" '"$INSTDIR\downdone-win.exe",0'
  WriteRegStr HKCU "Software\Classes\downdone\shell\open\command" "" '"$INSTDIR\downdone-win.exe" "%1"'

  ; Register .torrent file association ProgID (per-user HKCU)
  WriteRegStr HKCU "Software\Classes\DownDone.torrent" "" "BitTorrent Document"
  WriteRegStr HKCU "Software\Classes\DownDone.torrent\DefaultIcon" "" '"$INSTDIR\downdone-win.exe",0'
  WriteRegStr HKCU "Software\Classes\DownDone.torrent\shell\open\command" "" '"$INSTDIR\downdone-win.exe" "%1"'
  WriteRegStr HKCU "Software\Classes\.torrent\OpenWithProgids" "DownDone.torrent" ""

  ; Register Windows Default Apps capabilities
  WriteRegStr HKCU "Software\DownDone\Capabilities" "ApplicationName" "DownDone"
  WriteRegStr HKCU "Software\DownDone\Capabilities" "ApplicationDescription" "DownDone download manager"
  WriteRegStr HKCU "Software\DownDone\Capabilities\FileAssociations" ".torrent" "DownDone.torrent"
  WriteRegStr HKCU "Software\DownDone\Capabilities\URLAssociations" "downdone" "downdone"
  WriteRegStr HKCU "Software\RegisteredApplications" "DownDone" "Software\DownDone\Capabilities"

  ; Notify Windows Shell so cached .exe / shortcut / file-association icons refresh after upgrades
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
  DeleteRegKey HKCU "Software\Classes\downdone"
  DeleteRegKey HKCU "Software\Classes\DownDone.torrent"
  DeleteRegValue HKCU "Software\Classes\.torrent\OpenWithProgids" "DownDone.torrent"
  DeleteRegKey HKCU "Software\DownDone"
  DeleteRegValue HKCU "Software\RegisteredApplications" "DownDone"
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
!macroend
